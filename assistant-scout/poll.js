#!/usr/bin/env node
// DSH TUI → tmux-scout bridge by polling (extension; the plugin is never modified).
//
//   node poll.js --once              one pass (what a wrapper loop or a timer calls)
//   node poll.js start [intervalSec] resident loop, scout's own lifecycle rules
//   node poll.js ensure [maxAgeSec]   revive entry point, throttled, exits fast
//   node poll.js status | stop | --doctor
//
// Why polling is the only option here: DSH TUI has no hook mechanism at all —
// ~/.dsh-tui/settings.json carries only `imported, values, version` and the package has
// no hooks concept — so nothing can push lifecycle events. What it DOES expose is
// per-process state on disk, measured 2026-12-09 with two live instances:
//
//   identity   the app's deepest child (… → dsh-adapter/host-entry.js) keeps
//              ~/.dsh/sessions/<cwd-slug>/<uuid>/session.lock open → lsof gives the id
//   activity   the directory holds exactly two files, `session.lock` and
//              `session.v4.jsonl.zstd`; only the transcript's mtime advances when a turn
//              is written. The LOCK's mtime is the acquisition time (both live instances
//              showed the same second, 78 min stale) and is NOT a heartbeat.
//
// That is why this bridge never claims a wait: an approval prompt leaves no trace on
// disk, so emitting WAITING_* would be invention. Phases come from scout's own mapping
// table (pane-classifier.js EVENT_FOR_PHASE, exported), which is what its pane model
// uses, including its deliberate choice of assistant_message_update over prompt_submit
// for RUNNING ("prompt_submit … resets currentTurnId/turnStartedAt and clears the error
// residue — claims a screen reading cannot support"). A polling read claims even less
// than a screen reading, so it uses the same events.
//
// The record says where it came from: `stateSource: 'assistant-scout-poll'` plus
// `stateEvidence`/`stateConfidence`, so the picker can tell a polled row from an
// event-driven one instead of pretending to knowledge it does not have.
//
// Dependencies on tmux-scout, all public exports (audit: node poll.js --doctor):
//   scripts/lib/hook-adapter.js  → defaultPaths, updateSessionDirect
//   scripts/lib/agent-events.js  → AGENT_EVENTS, createAgentEvent
//   scripts/lib/pane-classifier.js → EVENT_FOR_PHASE
//   scripts/lib/agents.js        → AGENTS, to yield when scout covers an agent natively
// Nothing in the plugin is patched, and no registry entry is needed: agents.js
// agentConfig() synthesizes a config for unknown ids (label = id, color 37), and the
// views only require `tmuxPane` (picker/render.js drops records without it).

'use strict'

const { spawnSync } = require('child_process')
const fs = require('fs')
const path = require('path')

// --------------------------------- discovery ---------------------------------

function scoutDir() {
  const candidates = [
    process.env.SCOUT_DIR,
    // The repo's config publishes this; a pane inherits it, so the loop follows a
    // plugin move without being reinstalled.
    readTmuxEnv('SCOUT_DIR'),
    path.join(process.env.HOME || '', '.tmux/plugins/tmux-scout')
  ].filter(Boolean)
  for (const dir of candidates) {
    if (fs.existsSync(path.join(dir, 'scripts/lib/hook-adapter.js'))) return dir
  }
  return null
}

function readTmuxEnv(name) {
  const r = spawnSync('tmux', ['show-environment', '-g', name], { encoding: 'utf8' })
  if (r.status !== 0) return null
  const line = (r.stdout || '').trim()
  const i = line.indexOf('=')
  return i < 0 ? null : line.slice(i + 1)
}

function tmuxOption(name, fallback) {
  const r = spawnSync('tmux', ['show-option', '-gqv', name], { encoding: 'utf8' })
  const value = ((r.stdout || '').trim())
  return value || fallback
}

let SCOUT = scoutDir()
if (!SCOUT) {
  console.error('assistant-scout: tmux-scout not found (set SCOUT_DIR)')
  process.exit(1)
}

let adapter, eventsMod, classifier, agentsMod
try {
  adapter = require(path.join(SCOUT, 'scripts/lib/hook-adapter'))
  eventsMod = require(path.join(SCOUT, 'scripts/lib/agent-events'))
  classifier = require(path.join(SCOUT, 'scripts/lib/pane-classifier'))
  agentsMod = require(path.join(SCOUT, 'scripts/lib/agents'))
} catch (err) {
  console.error(`assistant-scout: cannot load tmux-scout APIs (${err.message})`)
  process.exit(1)
}

const { AGENT_EVENTS } = eventsMod
const { EVENT_FOR_PHASE } = classifier
const { updateSessionDirect, defaultPaths, createHookContext } = adapter
const paths = defaultPaths(process.env.HOME || require('os').homedir())

// ---------------------------------- config -----------------------------------

const AGENT_TYPE = 'dsh-tui'
const STATE_SOURCE = 'assistant-scout-poll'
const PID_FILE = path.join(paths.statusDir, 'assistant-scout.pid')
const CLAIM_FILE = path.join(paths.statusDir, 'assistant-scout.ensure')
const MEMORY_FILE = path.join(paths.statusDir, 'assistant-scout.poll.json')
// How long after the last transcript write a session stays BUSY. Nothing on disk
// distinguishes "finished answering" from "thinking slowly", so this is a floor on
// accuracy, not a measured constant; the value is exposed as an option.
const SETTLE_SECONDS = Number(process.env.SCOUT_DSH_SETTLE || 45)
const ENSURE_THROTTLE_MS = 60_000
// The provider has to act on what a row currently *is*, not on what this script last
// decided it should be (`reconcile`). scout's own reader is used so the id → filename
// mapping stays theirs: `safeSessionId` (session-registry.js:22) is unexported, and a
// hand-rolled `replace()` would drift from it silently. Only `paths` matters here.
const scoutState = createHookContext({ agentType: AGENT_TYPE, defaultStateSource: STATE_SOURCE, paths })

const SIGNATURES = [
  '@deepseek-harness-tui/',
  '/profiles/dsh-tui/',
  /(^|\/)dsh-tui(\.[cm]?js)?(\s|$)/
]
// Same anchoring logic as assistant-resurrect's ar_tool_of_program, including the
// exclusions: the openclaw package also ships a long-lived gateway and dist workers, which are
// not pane agents. tmux-scout's own scorer has no deny mechanism (it matches the id inside the
// basename), so the filtering has to live here.
const OPENCLAW_SIGNATURES = [/\/openclaw\/(openclaw\.mjs|dist|bin)\//, /(^|\/)openclaw(\.[cm]?js)?(\s|$)/]
const OPENCLAW_EXCLUDES = [/openclaw-gateway/, /\.worker\.js/, /\bgateway\s+(run|start|status)\b/, /\bdaemon\b/]

function openclawSignatureHit (argv) {
  if (OPENCLAW_EXCLUDES.some((re) => re.test(argv))) return false
  return OPENCLAW_SIGNATURES.some((re) => re.test(argv))
}

const INTERPRETERS = /^(node|node\d+(\.\d+)*|nodejs|bun|deno|tsx|ts-node|python3?|sh|bash|zsh|dash|fish|env|timeout|nice|setsid|npx)$/

function dshSignatureHit(argv) {
  return SIGNATURES.some((needle) =>
    typeof needle === 'string' ? argv.includes(needle) : needle.test(argv))
}

// ----------------------------------- shell -----------------------------------

function run(cmd, args) {
  const r = spawnSync(cmd, args, { encoding: 'utf8' })
  return r.status === 0 ? (r.stdout || '') : ''
}

// Deliberately one `-o` per column: procps merges a comma-joined list into a single
// column headed ",ppid=,args=", which silently yields an empty tree.
function processTable() {
  const out = run('ps', ['-eo', 'pid=', '-o', 'ppid=', '-o', 'args='])
  const children = new Map()
  const argv = new Map()
  for (const line of out.split('\n')) {
    const m = line.match(/^\s*(\d+)\s+(\d+)\s+(.*)$/)
    if (!m) continue
    const pid = Number(m[1])
    const parent = Number(m[2])
    argv.set(pid, m[3])
    if (!children.has(parent)) children.set(parent, [])
    children.get(parent).push(pid)
  }
  return { children, argv }
}

// Descendants of the pane shell, shallowest first, capped: a dsh pane is four deep and
// a runaway child chain must not turn one poll into a full tree walk.
function descendants(root, table, maxDepth = 6) {
  const seen = new Set([root])
  const queue = [[root, 0]]
  const out = []
  while (queue.length) {
    const [pid, depth] = queue.shift()
    if (depth >= maxDepth) continue
    for (const child of table.children.get(pid) || []) {
      if (seen.has(child)) continue
      seen.add(child)
      out.push(child)
      queue.push([child, depth + 1])
    }
  }
  return out
}

// One `lsof` per pane for all its candidate pids (44 ms measured). `ps` has no
// descriptor column, and /proc does not exist on macOS, so this is the portable ask.
function lockSessionId(pids) {
  if (!pids.length) return null
  const out = run('lsof', ['-p', pids.join(','), '-Fn'])
  const found = new Set()
  for (const line of out.split('\n')) {
    if (!line.startsWith('n')) continue
    const m = line.slice(1).match(/\/\.dsh\/sessions\/[^/]+\/([0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})\/session\.lock$/)
    if (m) found.add(m[1])
  }
  if (!found.size) return null
  return { uuid: [...found][0], count: found.size }
}

// The transcript is three levels below the sessions root
// (~/.dsh/sessions/<cwd-slug>/<uuid>/session.v4.jsonl.zstd), so a `find -maxdepth 3`
// would look one directory too shallow and always miss it. Listing the two known levels
// instead keeps this a fixed two-readdir cost with no depth guessing.
function transcriptStat(uuid) {
  const root = path.join(process.env.HOME || '', '.dsh/sessions')
  let slugs
  try {
    slugs = fs.readdirSync(root, { withFileTypes: true })
  } catch (err) {
    return null
  }
  for (const slug of slugs) {
    if (!slug.isDirectory()) continue
    const file = path.join(root, slug.name, uuid, 'session.v4.jsonl.zstd')
    try {
      const st = fs.statSync(file)
      return { file, mtime: st.mtimeMs, size: st.size }
    } catch (err) {
      continue
    }
  }
  return null
}

// The transcript is a real event log, so phase comes from records rather than from
// mtime guessing. Measured shapes (2026-12-09):
//
//   {"type":"turn/start","seq":34,"time":…,"data":{"turn":3}}
//   {"type":"turn/end",  "seq":41,"time":…,"data":{"turn":3,"reason":{"kind":"completed"}}}
//   {"type":"user/message", "data":{"source":{"kind":"user"},"role":"user","content":[{"type":"text","text":"…"}]}}
//   {"type":"session/title","data":{"title":"介绍你自己","messageSeqs":[9],"source":{…}}}
//   {"type":"session/end-seed", …}
//
// Two details matter. `user/message` also appears with `source.kind == "runtime-context"`
// (injected context, not something the human typed), so a real prompt is only
// `source.kind == "user"` — and scout's picker rule hinges on exactly that field
// (session-contract.js:393 hides a hook-shaped snapshot without `lastUserPrompt`).
// A turn that was never closed is genuinely still open, so it stays `running` no matter
// how long the file has been quiet: a long tool run writes nothing while it works.
function readTranscript(file) {
  const out = run('zstd', ['-dc', file])
  if (!out) return null
  let lastUser = null
  let title = null
  let openTurn = false
  let lastTime = 0
  let records = 0
  for (const line of out.split('\n')) {
    if (!line.trim()) continue
    let record
    try {
      record = JSON.parse(line)
    } catch (err) {
      continue
    }
    records += 1
    if (Number.isFinite(record.time)) lastTime = record.time
    const data = record.data || {}
    if (record.type === 'user/message' && data.source && data.source.kind === 'user') {
      lastUser = contentText(data.content) || lastUser
    } else if (record.type === 'session/title' && data.title) {
      title = String(data.title).slice(0, 120)
    } else if (record.type === 'turn/start') {
      openTurn = true
    } else if (record.type === 'turn/end' || record.type === 'session/end-seed') {
      openTurn = false
    }
  }
  if (!records) return null
  return { lastUser, title, openTurn, lastTime, records }
}

function contentText(content) {
  if (!content) return null
  if (typeof content === 'string') return content.slice(0, 200)
  if (!Array.isArray(content)) return null
  const part = content.find(c => c && (c.type === 'text' || typeof c.text === 'string'))
  return part && part.text ? String(part.text).replace(/\s+/g, ' ').trim().slice(0, 200) : null
}

// OpenClaw — the TUI prints its own state line, so the pane screen is the source.
//
// Measured on a live bare-launched pane (no flags, which is how the user starts it):
//
//    gateway connected | idle
//    agent main | session main | zhipu/glm-5.3-flash | deliver:off | tokens 22k/1.0m (2%)
//
// That is per-pane by construction, which is what the event route cannot give: `openclaw tui`
// has no pane-identity flag, so every bare launch shares the session key `agent:main:main` and
// the gateway only distinguishes clients by an internal conn id.
//
// The word set is deliberately a table, not an inference. From the TUI bundle only two literals
// are provable (`idle`, `starting up`, dist/tui-*.mjs setActivityStatus calls); the rest come from
// resolveGatewayDisconnectState in minified code, so the table below is *candidates* and anything
// unmatched yields NO phase — the record is refreshed and left at whatever phase it had, rather
// than guessed. Each entry's origin is marked: [code] verified in the bundle, [screen] observed on
// a live pane, [candidate] plausible wording not yet seen, so a future calibration can promote or
// delete rows deliberately.
const OPENCLAW_PHASE_WORDS = [
  { phase: 'waitingForApproval', words: ['device approval', 'awaiting approval', 'waiting for approval', 'permission required'], origin: 'candidate (pairing-required branch sets a device-approval string)' },
  { phase: 'waitingForAnswer', words: ['needs input', 'waiting for input'], origin: 'candidate' },
  { phase: 'running', words: ['starting up', 'thinking', 'working', 'running', 'generating', 'responding', 'streaming', 'busy'], origin: '[code] starting up · [candidate] the rest' },
  { phase: 'completed', words: ['idle'], origin: '[code] + [screen]' },
  { phase: 'interrupted', words: ['interrupted', 'cancelled'], origin: 'candidate' },
  { phase: null, words: ['disconnected', 'offline', 'reconnecting', 'connecting'], origin: '[code] disconnect states — no phase, the agent is not reachable' }
]

// `tokens 22k/1.0m` — only the magnitude matters, and only ever as a comparison against
// the previous reading, so unit parsing this coarse is enough.
function tokenCount(value) {
  const m = String(value).match(/^(\d+(?:\.\d+)?)([kmg]?)$/i)
  if (!m) return null
  const scale = { k: 1e3, m: 1e6, g: 1e9 }[(m[2] || '').toLowerCase()] || 1
  return Math.round(Number(m[1]) * scale)
}

// The footer is drawn as two bar-separated lines, and either can be split further by the
// pane's width (measured live: the status arrives as ` connected | idle` with `gateway` on
// the preceding line), so the parser works on line *shape* rather than on one regex:
//
//   gateway connected | idle
//   agent main | session main | zhipu/glm-5.3-flash | deliver:off | tokens 23k/1.0m (2%)
//
// A status candidate is a line whose last segment is short and word-like. That excludes the
// identity line (`tokens 23k/1.0m (2%)` carries a slash and parentheses) and ordinary prose,
// which is what matters: an invented WAIT is the expensive error, because while a wait is
// open the reducer discards turn_complete (session-state.js:285) and the row sticks.
function footerSegment(line) {
  if (!line.includes('|')) return null
  const seg = line.split('|').pop().trim().toLowerCase()
  if (!seg || seg.length > 24 || /[()/]/.test(seg)) return null
  if (seg.split(/\s+/).length > 3) return null
  return /^[a-z][a-z0-9 .-]*$/.test(seg) ? seg : null
}

// Trailing rule lines (`────`) and blanks are decoration, not the footer.
function stripDecorations(lines) {
  const out = lines.slice()
  while (out.length && /^[\s─━═╌┄-]*$/.test(out[out.length - 1])) out.pop()
  return out
}

function parseOpenclawScreen(text) {
  if (!text) return null
  const lines = stripDecorations(text.split('\n').map(l => l.replace(/\s+$/, '')).filter(l => l.trim()))
  if (!lines.length) return null
  // Only the footer block is readable: the conversation above it is the agent's prose.
  const block = lines.slice(-4)
  const joined = block.join(' ')
  if (!/\bsession\s+\S|\btokens\s|\bdeliver:/.test(joined)) return null

  let status = null
  let link = null
  for (let i = block.length - 1; i >= 0 && !status; i--) {
    const seg = footerSegment(block[i])
    if (!seg) continue
    status = seg
    const l = block[i].match(/\b(gateway|local)\s+(connected|disconnected|connecting|reconnecting|offline)/)
    if (l) link = l[2]
  }
  const sessionKey = (joined.match(/\bsession\s+([^\s|]+)/) || [])[1] || null
  const agent = (joined.match(/\bagents?\s+([^\s|]+)/) || [])[1] || null
  const model = (joined.match(/([a-z0-9-]+\/[a-z0-9._-]+)\s*\|/) || [])[1] || null
  const tokens = tokenCount((joined.match(/\btokens\s+(\d+(?:\.\d+)?[kmg]?)\s*\//i) || [])[1] || '')

  if (!status && !sessionKey) return null
  let phase
  if (link && link !== 'connected') {
    // The agent is unreachable: no phase can be claimed from a stale footer.
    phase = null
  } else {
    for (const entry of OPENCLAW_PHASE_WORDS) {
      if (status && entry.words.some(w => status.includes(w))) {
        phase = entry.phase
        break
      }
    }
  }
  return { status, phase, sessionKey, agent, model, tokens, link }
}

// ----------------------------------- state -----------------------------------

function readMemory() {
  try {
    return JSON.parse(fs.readFileSync(MEMORY_FILE, 'utf8'))
  } catch (err) {
    return {}
  }
}

function writeMemory(memory) {
  try {
    fs.mkdirSync(path.dirname(MEMORY_FILE), { recursive: true, mode: 0o700 })
    const tmp = `${MEMORY_FILE}.tmp.${process.pid}`
    fs.writeFileSync(tmp, JSON.stringify(memory))
    fs.renameSync(tmp, MEMORY_FILE)
  } catch (err) {
    // Losing the previous mtimes only means the next pass reports no change; it must
    // not stop the loop.
  }
}

// scout yields rule: if tmux-scout ever registers this agent natively (upstream or the
// user's own patch), stop writing it — two producers on one field would fight, and the
// plugin's own hook path is strictly better informed than a poll.
function scoutCoversIt(agent) {
  const ids = new Set((agentsMod.AGENTS || []).map(a => a && a.id))
  return ids.has(agent || AGENT_TYPE)
}

function scoutOwnsPaneModel(agent) {
  const source = tmuxOption('@scout-state-source', '')
  const model = tmuxOption('@scout-pane-model', '')
  const listed = tmuxOption('@scout-state-agents', '') || tmuxOption('@scout-pane-model-agents', '')
  const agents = listed.split(/[,\s]+/).filter(Boolean)
  const active = source === 'jev' || model === 'jev'
  return active && agents.includes(agent || AGENT_TYPE)
}

// ----------------------------------- poll ------------------------------------

function panes() {
  // A literal tab, not "\t": tmux does not expand \t inside -F (verified on 3.6/3.7a),
  // it passes the two characters through and every field but the first ends up empty.
  const out = run('tmux', ['list-panes', '-a', '-F',
    '#{session_name}:#{window_index}.#{pane_index}\t#{pane_id}\t#{pane_pid}\t#{pane_current_path}'])
  const rows = []
  for (const line of out.split('\n')) {
    if (!line.trim()) continue
    const [target, paneId, panePid, pathValue] = line.split('\t')
    if (!paneId) continue
    rows.push({ target, paneId, panePid: Number(panePid), path: pathValue || '' })
  }
  return rows
}

function event(type, details, extra, agent) {
  return Object.assign({
    type,
    source: agent || AGENT_TYPE,
    stateSource: STATE_SOURCE,
    rawEventName: `poll:${type}`,
    timestamp: Date.now(),
    details: details || null,
    force: true
  }, extra || {})
}

function pollOnce(log) {
  const say = log || (() => {})
  const covered = (agent) => scoutCoversIt(agent) || scoutOwnsPaneModel(agent)

  const table = processTable()
  const memory = readMemory()
  const seen = new Set()
  const now = Date.now()
  let written = 0
  const paneList = panes()

  const dshEnabled = !covered(AGENT_TYPE)
  if (!dshEnabled) say(`${AGENT_TYPE}: tmux-scout covers it, skipping`)

  for (const pane of (dshEnabled ? paneList : [])) {
    const tree = [pane.panePid, ...descendants(pane.panePid, table)]
    const holder = tree.filter(pid => table.argv.has(pid) && dshSignatureHit(table.argv.get(pid).toLowerCase()))
    if (!holder.length) continue
    // lsof the WHOLE tree, not just the process whose argv matched: a descriptor opened
    // by a parent and inherited survives into children and vice versa, so the holder of
    // session.lock need not be the one carrying the package path in argv (a fixture built
    // with `exec 9>lock; sleep` in the pane shell reproduced exactly that). The real
    // instance does hold it (host-entry.js), so this only widens what we can see.
    const lock = lockSessionId(tree)
    if (!lock) continue
    seen.add(lock.uuid)

    const stat = transcriptStat(lock.uuid)
    const previous = memory[lock.uuid]
    const changed = Boolean(stat && previous && (stat.mtime > previous.mtime || stat.size > previous.size))

    // Read the log only when it moved; cache the conclusion in the memory file so a
    // quiet session costs one stat() per tick instead of one decompression.
    let read = null
    if (stat) {
      if (changed || !previous || !previous.inferred) read = readTranscript(stat.file)
      else read = previous.inferred
    }

    let phase
    let evidence
    let lastUser = null
    let title = null
    if (read && read.records) {
      phase = read.openTurn ? 'running' : 'completed'
      lastUser = read.lastUser || null
      title = read.title || (read.lastUser ? read.lastUser.split('\n')[0].slice(0, 100) : null)
      evidence = `transcript: ${read.openTurn ? 'turn/open' : 'turn/closed'} (${read.records} records)`
    } else if (stat) {
      // zstd missing or the log unreadable: degrade to the previous mtime heuristic and
      // say so in the evidence, because a row built this way cannot carry lastUserPrompt
      // and will therefore stay out of the picker (scout's own rule), which is the
      // honest outcome for a guess.
      const ageSeconds = (now - stat.mtime) / 1000
      phase = (changed || ageSeconds < SETTLE_SECONDS) ? 'running' : 'completed'
      evidence = `poll:mtime-only age=${Math.round(ageSeconds)}s`
    } else {
      // Lock held but no transcript (a session that has not written anything yet).
      phase = 'running'
      evidence = 'poll:lsof-lock-only'
    }

    const targetEvent = EVENT_FOR_PHASE[phase]
    if (!targetEvent) continue

    const ok = updateSessionDirect(
      { agentType: AGENT_TYPE, defaultStateSource: STATE_SOURCE, lifecycleForce: true },
      paths,
      lock.uuid,
      {
        agentType: AGENT_TYPE,
        stateSource: STATE_SOURCE,
        tmuxPane: pane.paneId,
        // The deepest matching pid owns the descriptor, so that is the process whose
        // death should retire the record — not the pane shell.
        pid: holder[holder.length - 1],
        workingDirectory: pane.path,
        lastHookAt: now,
        lastHookEventName: 'poll',
        // These two are what turn a hidden row into a listed session: scout hides a
        // hook-shaped snapshot until a real user prompt is known (session-contract.js:
        // 393). They are filled from the transcript's own records — `user/message` with
        // `source.kind == "user"`, and dsh's own `session/title` — never invented.
        lastUserPrompt: lastUser || undefined,
        sessionTitle: title || undefined,
        // confidence/reason/details belong on the EVENT: session-state.js derives
        // session.stateEvidence / stateConfidence / stateReason from them (lines 529-530,
        // appendStateEvidence), and setting the snapshot fields here would be overwritten
        // anyway — an earlier draft did exactly that and the reducer replaced my 0.6 with
        // its own source-priority scale. Below 0.55 (the pane model's accept threshold)
        // on purpose: this is a weaker claim than a screen reading, and the number says so.
        lifecycleEvent: event(targetEvent, evidence, {
          // Record-derived readings are stronger than the mtime fallback: one says "the
          // log shows an unclosed turn", the other only "something was written recently".
          confidence: read && read.records ? 0.6 : 0.4,
          reason: 'polled: dsh-tui exposes no hook events; wait states are not inferable from disk'
        }),
        pollCount: ((previous && previous.pollCount) || 0) + 1
      }
    )
    if (ok) {
      written += 1
      memory[lock.uuid] = {
        agent: AGENT_TYPE,
        mtime: stat ? stat.mtime : 0,
        size: stat ? stat.size : 0,
        pane: pane.paneId,
        // Cached so a quiet session is not decompressed every tick. Small and bounded:
        // openTurn + counts + a 200-char prompt.
        inferred: read ? { openTurn: read.openTurn, records: read.records, lastUser: read.lastUser, title: read.title } : (previous && previous.inferred) || null,
        pollCount: ((previous && previous.pollCount) || 0) + 1,
        seenAt: now
      }
      say(`${lock.uuid.slice(0, 8)} ${phase} → ${pane.paneId} (${evidence})`)
    }
  }

  const OC_TYPE = 'openclaw'
  const ocEnabled = !covered(OC_TYPE)
  if (!ocEnabled) say(`${OC_TYPE}: tmux-scout covers it, skipping`)

  for (const pane of (ocEnabled ? paneList : [])) {
    const tree = [pane.panePid, ...descendants(pane.panePid, table)]
    const hit = tree.find((pid) => openclawSignatureHit((table.argv.get(pid) || '').toLowerCase()))
    if (!hit) continue

    const screen = run('tmux', ['capture-pane', '-p', '-t', pane.paneId])
    const parsed = parseOpenclawScreen(screen)
    // Identity: an explicit `--session <key>` is stable across restarts, so it names the
    // record; a bare launch shares `main` with every other pane, and only the pane can tell
    // them apart. Mixing the two would make two panes fight over one file.
    const argvKey = ((table.argv.get(hit) || '').match(/--session[= ]([^\s]+)/) || [])[1] || null
    const key = argvKey || (parsed && parsed.sessionKey) || null
    const sessionId = key && key !== 'main' ? `openclaw:${key}` : `openclaw:pane:${pane.paneId}`
    seen.add(sessionId)
    const previous = memory[sessionId]
    const ocCfg = { agentType: OC_TYPE, defaultStateSource: STATE_SOURCE, lifecycleForce: true }

    // A WAIT only exits on its matching resolver — every other event is discarded while
    // it is open (session-state.js:285), and the reducer maps a resolver to RUNNING
    // (session-contract.js:289-290), so leaving a wait costs two writes: resolve, then
    // state the truth. Without this a single false wait word freezes the row.
    let stored = scoutState.readSession(sessionId)
    const pending = stored && stored.pendingInteraction
    if (pending && parsed && parsed.phase &&
        parsed.phase !== 'waitingForApproval' && parsed.phase !== 'waitingForAnswer') {
      updateSessionDirect(ocCfg, paths, sessionId, {
        agentType: OC_TYPE,
        stateSource: STATE_SOURCE,
        tmuxPane: pane.paneId,
        pid: hit,
        status: 'working',
        needsAttention: null,
        pendingToolUse: null,
        lastHookAt: now,
        lifecycleEvent: event(
          pending.type === 'question' ? AGENT_EVENTS.QUESTION_ANSWERED : AGENT_EVENTS.PERMISSION_RESOLVED,
          `footer: ${parsed.status}`, { confidence: 0.5, reason: 'polled footer replaced the wait' }, OC_TYPE)
      })
      stored = scoutState.readSession(sessionId)
    }

    // The gate compares the reading against the ROW, not against this script's cache.
    // Three reducer facts make the difference (all measured): updateSessionDirect creates
    // a missing row with phase 'running' (hook-adapter.js:188), PANE_STATE never changes a
    // phase (session-state.js:293), and turn_complete lands from running
    // (session-contract.js:295). So a cache-based "no change" test is permanently stuck the
    // moment the two disagree — which is the bug this replaces: 20 straight pane_state
    // ticks on a row still holding `running` while the footer read `idle`.
    const storedPhase = stored && stored.phase ? stored.phase : null
    let type
    let details
    if (!parsed) {
      type = AGENT_EVENTS.PANE_STATE
      details = 'footer not visible'
    } else if (!stored) {
      type = AGENT_EVENTS.DISCOVERED
      details = `footer: ${parsed.status || '?'}`
    } else if (parsed.phase === null) {
      // Gateway unreachable: the agent cannot be said to be running or done.
      type = AGENT_EVENTS.PANE_STATE
      details = `gateway ${parsed.status} — no phase claim`
    } else if (!parsed.phase) {
      // Footer word unmatched. The one progress signal in the footer that prose cannot
      // fake is its own token counter: `tokens 22k/1.0m` only moves while the model
      // streams. Honest provenance in the details, and it never invents a wait.
      const grew = parsed.tokens != null && previous && previous.tokens != null &&
        parsed.tokens > previous.tokens
      if (grew && storedPhase !== 'running') {
        type = EVENT_FOR_PHASE.running
        details = `footer "${parsed.status}" unmatched; tokens ${previous.tokens} -> ${parsed.tokens}`
      } else {
        type = AGENT_EVENTS.PANE_STATE
        details = `footer: ${parsed.status} (word unmatched)`
      }
    } else if (parsed.phase !== storedPhase) {
      type = EVENT_FOR_PHASE[parsed.phase]
      details = `footer: ${parsed.status} (${storedPhase || 'none'} -> ${parsed.phase})`
    } else {
      // Already what the row says; this tick only refreshes lastUpdated so the row does
      // not age out (the same neutral-event choice tmux-scout's own observer makes).
      type = AGENT_EVENTS.PANE_STATE
      details = `footer: ${parsed.status}${parsed.sessionKey ? ' session ' + parsed.sessionKey : ''}`
    }
    if (!type) continue

    const ok = updateSessionDirect(
      ocCfg,
      paths,
      sessionId,
      {
        agentType: OC_TYPE,
        stateSource: STATE_SOURCE,
        tmuxPane: pane.paneId,
        pid: hit,
        workingDirectory: pane.path,
        sessionTitle: key ? `openclaw ${key}` : 'openclaw',
        lastHookAt: now,
        // Deliberately NOT setting lastHookEventName: scout treats a snapshot with it as
        // hook-managed and hides it until a real user prompt is known
        // (session-contract.js:393), and a screen reading has no trustworthy prompt line to
        // offer — the TUI echoes user and assistant text identically in plain capture-pane.
        lifecycleEvent: event(type, details, {
          confidence: parsed && parsed.status ? 0.5 : 0.3,
          reason: 'polled openclaw TUI footer; word set partially uncalibrated'
        }, OC_TYPE),
        phase: parsed && parsed.phase ? parsed.phase : (previous && previous.phase) || null
      }
    )
    if (ok) {
      written += 1
      memory[sessionId] = {
        agent: OC_TYPE,
        pane: pane.paneId,
        key,
        status: parsed ? parsed.status : null,
        // Informational only since the gate moved to the row itself (see above) — the
        // phase the footer reported, not a claim about what scout stored.
        phase: parsed && parsed.phase ? parsed.phase : (previous && previous.phase) || null,
        // Held across a footer that momentarily lacks the segment, so the next reading is
        // not compared against nothing and looks like growth.
        tokens: parsed && parsed.tokens != null ? parsed.tokens : (previous && previous.tokens) || null,
        seenAt: now
      }
      say(`${sessionId} ${type} -> ${pane.paneId} (${details})`)
    }
  }

  // A pane whose process is gone should not keep counting. scout's own watchdog does this
  // for agents it knows; for a polled id we are the only writer, so we say so here.
  for (const [uuid, record] of Object.entries(memory)) {
    if (seen.has(uuid)) continue
    if (!record || Date.now() - (record.seenAt || 0) < 3 * 60_000) continue
    const agent = record.agent || AGENT_TYPE
    updateSessionDirect(
      { agentType: agent, defaultStateSource: STATE_SOURCE, lifecycleForce: true },
      paths, uuid,
      { lastHookAt: now, lastHookEventName: 'poll', lifecycleEvent: event(AGENT_EVENTS.PROCESS_EXIT_DETECTED, 'poll:process gone', null, agent) }
    )
    delete memory[uuid]
    say(`${uuid.slice(0, 8)} retired (no pane holds its lock)`)
  }

  writeMemory(memory)
  return { written }
}

// --------------------------------- lifecycle ---------------------------------

function readPid() {
  try {
    const raw = JSON.parse(fs.readFileSync(PID_FILE, 'utf8'))
    const pid = Number.parseInt(raw.pid, 10)
    if (!Number.isInteger(pid) || pid <= 0) return null
    try {
      process.kill(pid, 0)
    } catch (err) {
      return null
    }
    return pid === process.pid ? null : pid
  } catch (err) {
    return null
  }
}

function writePid() {
  fs.mkdirSync(path.dirname(PID_FILE), { recursive: true, mode: 0o700 })
  // Same non-atomic lock tmux-scout's watcher uses, and the same reason it tolerates
  // that (two starts racing both proceed, one record wins) — plus its settle delay so a
  // concurrent start is detected rather than silently doubled.
  fs.writeFileSync(PID_FILE, JSON.stringify({ pid: process.pid, startedAt: new Date().toISOString() }))
}

function serverAlive() {
  return spawnSync('tmux', ['has-session'], { status: 0 }).status === 0
}

function truthy(value) {
  return ['1', 'on', 'true', 'yes'].includes(String(value || '').trim().toLowerCase())
}

async function loop(log) {
  writePid()
  const stop = () => {
    try { fs.unlinkSync(PID_FILE) } catch (err) {}
    process.exit(0)
  }
  process.on('SIGTERM', stop)
  process.on('SIGINT', stop)
  for (;;) {
    // One switch governs both services: scout's own loop exits the same way, so
    // `set -g @scout-watchdog off` stops the poller too instead of leaving a stray.
    if (!truthy(tmuxOption('@scout-watchdog', 'on'))) {
      log && log('@scout-watchdog off; exiting')
      break
    }
    if (!serverAlive()) {
      log && log('tmux server gone; exiting')
      break
    }
    try {
      pollOnce(log)
    } catch (err) {
      log && log(`poll error: ${err.message}`)
    }
    // 5s, not 10s: the tick costs ~40 ms total, and the status bar redraws on tmux's own
    // `status-interval` (5s here), so polling faster than that buys nothing visible while
    // halving the worst-case delay a user sees between a footer change and the widget.
    const seconds = Math.max(3, Number(tmuxOption('@assistant-scout-poll-interval', '5')) || 5)
    await new Promise(resolve => setTimeout(resolve, seconds * 1000))
  }
  stop()
}

function ensure() {
  let age = Infinity
  try {
    age = Date.now() - fs.statSync(CLAIM_FILE).mtimeMs
  } catch (err) {}
  if (age < ENSURE_THROTTLE_MS) return 0
  if (readPid()) return 0
  try {
    fs.mkdirSync(path.dirname(CLAIM_FILE), { recursive: true, mode: 0o700 })
    fs.writeFileSync(CLAIM_FILE, String(Date.now()))
  } catch (err) {
    return 0
  }
  if (truthy(tmuxOption('@scout-watchdog', 'on'))) {
    spawnSync('tmux', ['run-shell', '-b', `node ${JSON.stringify(__filename)} start`])
  }
  return 0
}

function doctor() {
  const checks = [
    ['tmux-scout dir', SCOUT],
    ['hook-adapter exports', ['defaultPaths', 'updateSessionDirect', 'createHookContext'].every(k => k in adapter) ? 'ok' : 'MISSING'],
    ['agent-events AGENT_EVENTS', AGENT_EVENTS ? 'ok' : 'MISSING'],
    ['pane-classifier EVENT_FOR_PHASE', EVENT_FOR_PHASE ? Object.keys(EVENT_FOR_PHASE).length + ' phases' : 'MISSING'],
    ['status dir writable', fs.existsSync(paths.statusDir) ? 'exists' : 'created on demand'],
    ['lsof', process.env.PATH ? (run('sh', ['-c', 'command -v lsof']).trim() || 'MISSING') : 'unknown'],
    ['scout covers dsh-tui natively', scoutCoversIt() ? 'yes → poller stands down' : 'no'],
    ['pane model covers dsh-tui', scoutOwnsPaneModel() ? 'yes → poller stands down' : 'no'],
    ['running pid', readPid() || 'not running']
  ]
  for (const [name, value] of checks) console.log(`${name.padEnd(28)} ${value}`)
  return 0
}

// Exported for diagnosis (`node -e 'const p=require("./poll.js"); …'`) and so a future
// test can drive one stage without spawning the CLI. The dispatch below only runs when
// this file is the entry point.
module.exports = { panes, processTable, descendants, lockSessionId, transcriptStat, readTranscript, parseOpenclawScreen, openclawSignatureHit, tokenCount, pollOnce, doctor, readPid, AGENT_TYPE, STATE_SOURCE }

const command = process.argv[2] || '--once'
if (require.main !== module) {
  // Loaded as a module: no side effects.
} else if (command === '--once') pollOnce(console.error)
else if (command === 'start') {
  const existing = readPid()
  if (existing) {
    console.log(`assistant-scout poll already running (pid ${existing})`)
    process.exit(0)
  }
  loop(console.log)
} else if (command === 'ensure') ensure()
else if (command === 'status') console.log(readPid() ? `running (pid ${readPid()})` : 'not running')
else if (command === 'stop') {
  const pid = readPid()
  if (pid) process.kill(pid, 'SIGTERM')
  try { fs.unlinkSync(PID_FILE) } catch (err) {}
  console.log(pid ? `stopped pid ${pid}` : 'not running')
} else if (command === '--doctor') process.exit(doctor())
else {
  console.error('usage: poll.js [--once|start|ensure|status|stop|--doctor]')
  process.exit(2)
}
