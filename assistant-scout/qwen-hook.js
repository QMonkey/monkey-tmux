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

  switch (event) {
    case 'SessionStart':
      // compact/clear restarts are jump-target metadata, not a new session; writing
      // session_start there would clear a pending approval that is still genuinely open.
      if (data.source === 'compact' || data.source === 'clear') return
      type = AGENT_EVENTS.SESSION_START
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
}

// A hook must never break the agent it instruments.
main().catch(() => process.exit(0))
