#!/usr/bin/env node
// Qwen Code → tmux-scout bridge (extension, no plugin modification).
//
// tmux-scout upstream registers eleven agents and none of them is Qwen, so instead of
// patching the plugin this file lives in monkey-tmux and uses the plugin's own public
// building blocks:
//
//   scripts/lib/hook-adapter.js  → defaultPaths, readStdin, updateSessionDirect, createHookContext
//   scripts/lib/agent-events.js  → AGENT_EVENTS, createAgentEvent
//
// Two facts make this enough, both measured on the pristine checkout (a5a438c):
//
//   * `agentConfig()` synthesizes a config for any unknown id (label = the id,
//     color = '37'), so an unregistered `agentType` still renders in the picker and
//     counts in the status bar — no registry entry required.
//   * picker/status only require a pane link (`render.js: if (!session.tmuxPane) return false`),
//     which is why `tmuxPane` below is mandatory; a record without it validates fine and
//     then simply never shows up (that is how `debug.js inject` behaves without --pane).
//
// Qwen's hook payload is Claude's contract, so the event set mirrors what upstream's
// hooks/claude.js maps. Written records carry `agentType: 'qwen'`, which is the whole
// point of doing this here rather than reusing that hook: reusing it would label qwen
// sessions as `claude` (it hardcodes agentType), and `generic.js` cannot be reused
// either — it dispatches per known id and ACK-only for the rest.
//
// Never write to stdout: a Claude-shaped CLI may treat hook stdout as an answer.

'use strict'

const path = require('path')
const { execFileSync } = require('child_process')

const SCOUT_DIR = process.env.SCOUT_DIR || process.argv[2] || ''
if (!SCOUT_DIR) process.exit(0)

let adapter, events
try {
  adapter = require(path.join(SCOUT_DIR, 'scripts/lib/hook-adapter'))
  events = require(path.join(SCOUT_DIR, 'scripts/lib/agent-events'))
} catch (err) {
  // Plugin moved or was re-cloned to another path: stay silent and let the picker
  // ignore us rather than printing into the agent's stream.
  process.exit(0)
}

const AGENT_TYPE = 'qwen'
const { AGENT_EVENTS } = events
const { readStdin, updateSessionDirect, defaultPaths, createHookContext } = adapter

const paths = defaultPaths(process.env.HOME || require('os').homedir())
const scoutState = createHookContext({ agentType: AGENT_TYPE, defaultStateSource: `${AGENT_TYPE}-hooks`, paths })
const HOOK_CFG = { agentType: AGENT_TYPE, defaultStateSource: `${AGENT_TYPE}-hooks`, lifecycleForce: true }

// Tools that ask the user something rather than do work: scout treats these as an
// answer wait, not an approval wait.
const QUESTION_TOOLS = /^(askuserquestion|ask_user_question|question|prompt_user)$/i
const EDIT_TOOLS = /^(edit|write|writefile|write_file|multiedit|replace|searchreplace|notebookedit)$/i

function text(value, max) {
  const s = String(value == null ? '' : value).replace(/\s+/g, ' ').trim()
  return s ? s.slice(0, max || 120) : null
}

function toolDetails(data) {
  const name = text(data.tool_name, 40) || 'tool'
  const input = data.tool_input || {}
  return text(`${name} ${input.command || input.file_path || input.path || input.pattern || ''}`, 70) || name
}

// This hook's owning CLI process, or null.
//
// scout cannot resolve it for us: its pid finder looks for a *registered* agent, and `qwen` is not
// in AGENTS — measured, `baseUpdates` returned a transient wrapper pid (2950455) while the live CLI
// was 2940183, and scout's liveness check then marked the row stale ("pid … exited while pane …
// remained"). A plain process.ppid is no better: qwen runs the hook through a shell, so the parent
// is that wrapper. Walk the ancestors for the same argv signature this repo's detection uses
// (assistant-resurrect: `@qwen-code/qwen-code/`), bounded so a weird tree cannot hang a hook.
function agentPid() {
  let pid = process.pid
  for (let hop = 0; hop < 8 && pid > 1; hop++) {
    let out
    try {
      out = execFileSync('ps', ['-o', 'ppid=,args=', '-p', String(pid)], { encoding: 'utf8' }).trim()
    } catch (err) {
      return null
    }
    if (!out) return null
    const args = out.replace(/^\s*\d+\s+/, '')
    if (args.includes('@qwen-code/qwen-code/')) return pid
    const ppid = Number(out.match(/^\s*(\d+)/)?.[1])
    if (!ppid || ppid === pid) return null
    pid = ppid
  }
  return null
}

function lifecycleEvent(type, data, details, attention) {
  return {
    type,
    source: AGENT_TYPE,
    stateSource: `${AGENT_TYPE}-hooks`,
    rawEventName: `${data.hook_event_name || type}:${type}`,
    timestamp: Date.now(),
    details: details || null,
    attentionReason: attention ? text(attention, 80) : null,
    // `force` mirrors what the hook adapters pass: the reducer must not drop a
    // lifecycle transition because it looks like a duplicate tick.
    force: true
  }
}

// scout's reducer lets a WAIT leave only through its matching resolver: while one is open
// every other event is discarded, turn_complete included (session-state.js:285), and a
// resolver itself lands on RUNNING (session-contract.js:289-290) so the completion has to
// follow it. An adapter that reports requests but never resolutions therefore strands the
// row on "waiting" for the rest of the session — measured, and the first cause of the
// "stays busy after the task" report. Upstream does the same at its transition sites
// (hooks/claude.js:396/456/481/504/520/578).
const RESOLVES_WAIT_ON = new Set([
  'UserPromptSubmit', 'PostToolUse', 'PostToolUseFailure', 'Stop', 'StopFailure', 'SessionEnd'
])

function resolvePendingInteraction(sessionId, data, tmuxPane) {
  if (!RESOLVES_WAIT_ON.has(data.hook_event_name)) return
  const session = scoutState.readSession(sessionId)
  const pending = session && session.pendingInteraction
  if (!pending) return
  updateSessionDirect(
    HOOK_CFG,
    paths,
    sessionId,
    {
      agentType: AGENT_TYPE,
      stateSource: `${AGENT_TYPE}-hooks`,
      tmuxPane,
      status: 'working',
      needsAttention: null,
      pendingToolUse: null,
      lastHookAt: Date.now(),
      lifecycleEvent: lifecycleEvent(
        pending.type === 'question' ? AGENT_EVENTS.QUESTION_ANSWERED : AGENT_EVENTS.PERMISSION_RESOLVED,
        data,
        text(pending.details || pending.reason, 70) || toolDetails(data),
        null
      )
    }
  )
}

async function main() {
  const payload = await readStdin()
  if (!payload || !payload.trim()) return
  let data
  try {
    data = JSON.parse(payload)
  } catch (err) {
    return
  }

  const sessionId = data.session_id || data.sessionId
  const event = data.hook_event_name
  if (!sessionId || !event) return

  // Pane link is what makes the record visible; TMUX_PANE is set for hooks that the
  // CLI runs inside a tmux pane, and the payload may carry it explicitly.
  const tmuxPane = process.env.TMUX_PANE || data.tmux_pane || null
  if (!tmuxPane) return

  // Before this event writes anything: if it is the event that answers an open wait, the
  // resolver has to be the one that lands first, or the reducer discards it as neutral.
  const sid = String(sessionId)
  resolvePendingInteraction(sid, data, tmuxPane)

  let type = null
  let details = null
  let attention = null
  let activeTool = null
  let title = undefined
  let endedAt = undefined
  let userPrompt = undefined
  let followUp = null

  switch (event) {
    case 'SessionStart':
      // compact/clear restarts are jump-target metadata, not a new session; writing
      // session_start there would clear a pending approval that is still genuinely open.
      if (data.source === 'compact' || data.source === 'clear') return
      // Two events, in this order, for one start.
      //
      // session_start alone is wrong: the contract maps it to `running`
      // (session-contract.js:275; upstream hooks/claude.js likewise sends status 'working'), a
      // claim that a turn is in flight. A session this repo's restore hook resumes then sits at
      // its prompt for hours and reads busy the whole time (measured: phase=running,
      // lastEvent=session_start, turnStartedAt=0 — no turn was ever opened).
      //
      // discovered alone is also wrong, and subtler: `discovered` maps to IDLE
      // (session-contract.js:298), which is the right phase and has its own {I} bucket
      // (status-bar.js:78), but DISCOVERED is not in SESSION_END_RESET_EVENTS
      // (session-state.js:52-58) and an explicit `endedAt: null` in the updates is ignored — so a
      // session that had fired SessionEnd keeps its end marker, and the visibility rule
      // `if (session.endedAt || CRASHED || STALE) return 'hidden'` hides the row: idle existed in
      // the store yet the bar never showed it.
      //
      // session_start resets the end marker (that is what the reset list is for), discovered then
      // lands the phase on idle. Verified end to end: idle, endedAt cleared, isVisibleInPicker
      // 'pane'. PROMPT_SUBMIT also resets, but it would open a turn that never happened.
      type = AGENT_EVENTS.SESSION_START
      followUp = AGENT_EVENTS.DISCOVERED
      break
    case 'UserPromptSubmit': {
      type = AGENT_EVENTS.PROMPT_SUBMIT
      const prompt = text(data.prompt, 400)
      if (prompt) {
        title = prompt.split('\n')[0].slice(0, 100)
        userPrompt = prompt.slice(0, 200)
      }
      break
    }
    case 'PreToolUse': {
      const tool = text(data.tool_name, 40) || 'tool'
      if (QUESTION_TOOLS.test(tool)) {
        type = AGENT_EVENTS.QUESTION_ASKED
        attention = 'waiting for an answer'
        details = toolDetails(data)
      } else {
        type = AGENT_EVENTS.TOOL_USE
        activeTool = tool
        details = toolDetails(data)
      }
      break
    }
    case 'PermissionRequest': {
      type = AGENT_EVENTS.PERMISSION_REQUEST
      attention = 'waiting for approval'
      details = toolDetails(data)
      break
    }
    case 'PostToolUse':
      type = AGENT_EVENTS.POST_TOOL_USE
      details = toolDetails(data)
      break
    case 'PostToolUseFailure':
      type = AGENT_EVENTS.POST_TOOL_USE_FAILURE
      details = text(data.error || data.message || toolDetails(data), 90)
      break
    case 'Notification':
      // NOTIFICATION is a RUNNING event in scout's contract (session-contract.js:287), and
      // qwen's dominant one is the idle ping fired *after* Stop — "waiting for your input".
      // Forwarding it rewrote a finished turn back to busy, and with nothing left to clear
      // it the row stayed busy until the next prompt: the second cause of the report. Real
      // waits are already covered by PermissionRequest and by ask_user_question's
      // PreToolUse, so an idle ping carries no phase information worth writing.
      return
    case 'Stop':
      type = AGENT_EVENTS.TURN_COMPLETE
      break
    case 'StopFailure':
      type = AGENT_EVENTS.STOP_FAILURE
      details = text(data.error || data.message, 90)
      break
    case 'SubagentStart':
      type = AGENT_EVENTS.SUBAGENT_START
      details = text(data.agent_name || data.agent_id || data.subagent_type || 'subagent', 60)
      break
    case 'SubagentStop':
      type = AGENT_EVENTS.SUBAGENT_STOP
      details = text(data.agent_name || data.agent_id || 'subagent', 60)
      break
    case 'SessionEnd':
      type = AGENT_EVENTS.SESSION_END
      endedAt = Date.now()
      break
    default:
      // PreCompact/PostCompact and qwen's extras (TodoCreated, FileChanged,
      // MessageDisplay, UserPromptExpansion, PermissionDenied, PostToolBatch) are
      // phase-neutral here: forwarding them would let the reducer rewrite a phase that
      // the events above already established.
      return
  }

  // Assembled by hand instead of with scout's `baseUpdates`, for two measured reasons. Cost: it
  // resolves terminal context through tmux/ps, ~103 ms per call, and this runs on every tool call
  // (the hook is ~40 ms without it, ~155 ms with it). Correctness: its pid finder looks for a
  // process scout *knows*, and qwen is not in AGENTS, so it returned a transient wrapper pid
  // (2950455) while the live CLI was 2940183 — and scout's liveness check then marked the row
  // stale, hiding it whatever the phase said. agentPid() below does it correctly for ~3 ms.
  const cliPid = agentPid()
  const updates = {
    agentType: AGENT_TYPE,
    stateSource: `${AGENT_TYPE}-hooks`,
    tmuxPane,
    workingDirectory: text(data.cwd, 300) || process.cwd(),
    sessionTitle: title,
    lastHookAt: Date.now(),
    lastHookEventName: event,
    lifecycleEvent: lifecycleEvent(type, data, details, attention)
  }
  // Free from the payload and worth carrying: scout's transcript readers key off them.
  if (data.transcript_path) updates.transcriptPath = data.transcript_path
  const callId = data.tool_use_id || data.tool_call_id || data.request_id
  if (callId) updates.toolUseId = String(callId).slice(0, 60)
  if (cliPid) {
    updates.pid = cliPid
    updates.pidSource = 'argv-chain'
  }
  if (activeTool) updates.activeTool = activeTool
  if (endedAt) updates.endedAt = endedAt
  // Required, not cosmetic: scout hides any hook-shaped row that has no user prompt
  // (session-contract.js:393), and a row whose stateSource ends in `-hooks` is hook-shaped by
  // definition — so without this every qwen session stays invisible in the picker and the
  // status bar. Only scout's transcript reader used to supply it (pane-classifier.js:410), and
  // that reader is agent-specific: qwen rows never get one, so the bridge has to carry the
  // prompt itself, from the event qwen already hands us.
  if (userPrompt) updates.lastUserPrompt = userPrompt

  updateSessionDirect(
    HOOK_CFG,
    paths,
    sid,
    updates
  )

  // The second half of a session start (see the SessionStart case): session_start cleared the
  // end marker, this puts the phase where a CLI at its prompt belongs.
  if (followUp) {
    updateSessionDirect(
      HOOK_CFG,
      paths,
      sid,
      Object.assign({}, updates, {
        lifecycleEvent: lifecycleEvent(followUp, data, null, null)
      })
    )
  }
}

// A hook must never break the agent it instruments.
main().catch(() => process.exit(0))
