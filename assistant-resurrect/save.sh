#!/usr/bin/env bash
# tmux-resurrect post-save hook — record the assistant session behind each pane.
#
# Writes <resurrect-dir>/assistant-resurrect.json, one entry per pane that hosts a
# supported assistant. Wired from .tmux.conf:
#
#   set -g @resurrect-hook-post-save-all 'bash /path/assistant-resurrect/save.sh'
#
# Read-only with respect to the assistants: every session id comes from a file
# the tool already maintains for its own restart logic, so no hook or plugin has
# to be installed into any of them.
#
#   qwen      $QWEN_HOME/sessions/<pid>.json   {sessionId, cwd, kind}
#   dsh-tui   ~/.dsh-tui/last-run.json         {sessionId, pid, cwd, backendId}
#   opencode  <XDG_DATA_HOME>/opencode/opencode.db, newest top-level session in cwd
#   openclaw  gateway-side store — replaying the launch command is sufficient

# pane_cmd is read only to consume the fifth tab field of ar_panes, and the pid
# lists are space-separated strings that must split.
# shellcheck disable=SC2034,SC2086
set -uo pipefail

umask 077 # the sidecar holds session ids; keep it owner-only regardless of umask

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)
AR_DIR="$SCRIPT_DIR"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

ar_require_home || exit 0

RESURRECT_DIR=$(ar_resurrect_dir)
OUTPUT_FILE="$RESURRECT_DIR/assistant-resurrect.json"
LOG_FILE="$RESURRECT_DIR/assistant-resurrect.log"
mkdir -p "$RESURRECT_DIR" 2>/dev/null || exit 0
ar_log_init "$LOG_FILE"

# Resume flag per tool (empty = the launch command alone reopens the session).
ar_resume_flag() {
	case "$1" in
	opencode) printf -- '--session\n' ;;
	openclaw) printf '\n' ;;
	*) printf -- '--resume\n' ;; # qwen, dsh-tui
	esac
}

# The bin typed at restore must be a command the user has on PATH, not the
# resolved script path (`cli.js` is not invocable). Anything unrecognised falls
# back to the canonical tool name.
ar_bin_name() {
	local program="$1" tool="$2" base
	base="${program##*/}"
	case "$base" in
	*.js | *.mjs | *.cjs | *.exe)
		printf '%s\n' "$tool"
		return
		;;
	esac
	local t
	# dst is dsh-tui's second bin name; replaying it keeps the user's own alias.
	for t in $AR_TOOLS dst; do
		[ "$base" = "$t" ] && {
			printf '%s\n' "$base"
			return
		}
	done
	printf '%s\n' "$tool"
}

# ------------------------- per-tool session resolvers -------------------------
# Each sets AR_SID / AR_NOTE / AR_MODE and returns 1 when nothing could be
# resolved. AR_MODE says how the selector is written:
#
#   id    "<flag> <AR_SID>"     qwen, dsh-tui with a recorded id, opencode
#   bare  "<flag>" only         dsh-tui whose record has no id yet: `--resume`
#                               without a value resumes the last session there
#   none  no flag at all        openclaw — the session lives gateway-side
#
# The pane's whole pid set is passed because the state file is keyed by whichever
# process *writes* it, which is not the process whose argv matched: qwen registers
# its cli.js child, dsh-tui stamps the app child of its launcher.
#
# Field reads go through mapfile on one-value-per-line output. Never `read` a
# @tsv record here: tab is IFS whitespace, so an empty field shifts every later
# field left — that is what turned an empty dsh-tui sessionId into `--resume dsh`.

resolve_qwen() {
	local pids="$1" raw_args="$2" root pid f
	local -a qf=()
	root=$(ar_pane_env QWEN_HOME $pids)
	[ -n "$root" ] || root="${QWEN_HOME:-$HOME/.qwen}"
	for pid in $pids; do
		f="$root/sessions/$pid.json"
		[ -f "$f" ] || continue
		mapfile -t qf < <(jq -r '.sessionId // "", .kind // ""' "$f" 2>/dev/null)
		# kind != tui is `qwen serve` / daemon / SDK headless work: there is no
		# conversation to resume in a pane, and reattaching is another command
		# entirely (`qwen attach --session <id>`).
		[ -n "${qf[0]:-}" ] && [ "${qf[1]:-}" = "tui" ] || continue
		AR_SID="${qf[0]}"
		AR_NOTE="pid=$pid"
		AR_MODE=id
		return 0
	done
	# Immediately after a restore the registry may not be written yet while the id
	# is already in argv. Reading it back keeps consecutive saves pointing at the
	# same session instead of dropping the entry until the next hook fires.
	local sid
	sid=$(printf '%s\n' "$raw_args" | sed -nE 's/(^| )--resume=([^ ]+).*/\2/p; s/(^| )--resume ([A-Za-z0-9-]{8,}).*/\2/p' | head -1)
	[ -n "$sid" ] || return 1
	AR_SID="$sid"
	AR_NOTE="argv"
	AR_MODE=id
}

resolve_dsh_tui() {
	local pids="$1" pane_path="$2" f want
	local -a lk=() rf=()

	# 1. Per-process truth first: the session.lock this pane's tree holds open. Exact
	#    per pane, follows a switch made inside the TUI, and still works for the pane
	#    whose last-run.json record a later launch overwrote.
	mapfile -t lk < <(ar_dsh_lock_session "$pids")
	if [ -n "${lk[0]:-}" ]; then
		AR_SID="${lk[0]}"
		AR_MODE=id
		AR_NOTE="lock${lk[1]:+ ${lk[1]}}"
		return 0
	fi

	# 2. Fallback: the single global record, honoured only for the pane that owns its
	#    pid — dsh-tui has no state-root variable of its own, so unlike QWEN_HOME there
	#    is nothing to read from the pane environment here.
	f="$HOME/.dsh-tui/last-run.json"
	[ -f "$f" ] || return 1
	mapfile -t rf < <(jq -r '.pid // "", .sessionId // "", .backendId // "", .cwd // ""' "$f" 2>/dev/null)
	local pid="${rf[0]:-}" sid="${rf[1]:-}" backend="${rf[2]:-}" cwd="${rf[3]:-}"
	[ -n "$pid" ] || return 1
	for want in $pids; do
		[ "$want" = "$pid" ] || continue
		# The record is global (one file, last writer wins), so a recycled pid
		# could name a session that belongs to another pane. A cwd mismatch does
		# not invalidate anything — resurrect restores the pane path — but it is
		# worth seeing in the log.
		local drift=""
		[ -n "$cwd" ] && [ "$cwd" != "$pane_path" ] && drift=" cwd-drift=$cwd"
		if [ -z "$sid" ]; then
			# Written at launch, filled once the session exists: an empty id means
			# this TUI has no conversation yet, so resume the most recent one in
			# that workspace rather than inventing a selector value.
			AR_NOTE="pid=$pid no-id$drift"
			AR_MODE=bare
		else
			AR_SID="$sid"
			AR_NOTE="pid=$pid backend=${backend:-dsh}$drift"
			AR_MODE=id
		fi
		return 0
	done
	return 1
}

# $4 is the pid whose argv matched: the log pairing below needs *that* process's start time,
# not the pane shell's.
resolve_opencode() {
	local pids="$1" raw_args="$2" pane_path="$3" pid="$4" root sid pair run log start db
	# Explicit argv first: it is what the user asked for.
	sid=$(printf '%s\n' "$raw_args" | sed -nE 's/(^| )--session=([^ ]+).*/\2/p; s/(^| )(--session|-s) ([A-Za-z0-9_]{6,}).*/\3/p' | head -1)
	if [ -n "$sid" ]; then
		AR_SID="$sid"
		AR_NOTE="argv"
		AR_MODE=id
		return 0
	fi
	[ -n "$pane_path" ] && [ "$pane_path" != "unknown" ] || return 1
	root=$(ar_pane_env XDG_DATA_HOME $pids)
	[ -n "$root" ] || root="${XDG_DATA_HOME:-$HOME/.local/share}"
	command -v python3 >/dev/null 2>&1 || return 1

	# Per-process pairing out of OpenCode's own log: whichever instance booted when this
	# pid did is the one whose `session.id` lines belong to this pane. Exact even for two
	# panes in one directory, and it tracks a switch made inside the TUI.
	start=$(ar_proc_start_epoch "$pid")
	log="$root/opencode/log/opencode.log"
	if [ -n "$start" ] && [ -r "$log" ]; then
		# "session:run" on one line — ':' appears in neither id
		pair=$(ar_timeout 5 python3 "$SCRIPT_DIR/opencode_session.py" runs "$log" "$pane_path" "$start" 2>/dev/null)
		if [ -n "$pair" ]; then
			AR_SID="${pair%%:*}"
			AR_NOTE="run=${pair#*:}"
			AR_MODE=id
			return 0
		fi
	fi

	# Fallback: the newest top-level row for that directory, which cannot tell two sessions
	# started there apart — precisely what the pairing above exists to avoid.
	db="$root/opencode/opencode.db"
	[ -f "$db" ] || return 1
	sid=$(ar_timeout 5 python3 "$SCRIPT_DIR/opencode_session.py" session "$db" "$pane_path" 2>/dev/null)
	[ -n "$sid" ] || return 1
	AR_SID="$sid"
	AR_NOTE="cwd"
	AR_MODE=id
}

resolve_openclaw() {
	# No lookup: OpenClaw keeps sessions gateway-side (sqlite, keyed by session
	# key), so the conversation already outlives tmux and relaunching the command
	# reconnects to it. The recorded "session" is whatever key the launch named —
	# a switch made inside the TUI is not written anywhere local, so the pane
	# reconnects to the default key.
	local raw_args="$1" key
	key=$(printf '%s\n' "$raw_args" | sed -nE 's/(^| )--session=([^ ]+).*/\2/p; s/(^| )--session ([^ ]+).*/\2/p' | head -1)
	AR_SID="$key"
	AR_NOTE="gateway${key:+ key=$key}"
	AR_MODE=none
}

# ------------------------------------ main ------------------------------------

main() {
	command -v jq >/dev/null 2>&1 || {
		ar_log "jq missing: nothing recorded"
		exit 0
	}
	tmux list-sessions >/dev/null 2>&1 || exit 0
	SNAPSHOT=$(ar_snapshot)
	[ -n "$SNAPSHOT" ] || exit 0

	local tmp
	tmp=$(mktemp "${TMPDIR:-/tmp}/ar-save.XXXXXX") || exit 0
	# Global for the EXIT trap: a `local` would be out of scope when the trap runs
	# at script exit, and under `set -u` the trap would die on an unset name.
	AR_TMP="$tmp"
	trap 'rm -f "${AR_TMP:-}"' EXIT

	local entries=0 unresolved=0
	# One value per line, five per pane: an empty pane_current_path (deleted
	# directory) must stay a field, not swallow the command into it.
	local -a PL=()
	mapfile -t PL < <(ar_panes | tr '\t' '\n')

	local k target pane_id pane_pid pane_path pane_cmd
	for ((k = 0; k + 4 < ${#PL[@]}; k += 5)); do
		target=${PL[k]}
		pane_id=${PL[k + 1]}
		pane_pid=${PL[k + 2]}
		pane_path=${PL[k + 3]}
		pane_cmd=${PL[k + 4]}
		[ -n "$target" ] || continue

		# Detection is shared with restore.sh: it yields the assistant's tool, the
		# program token it was launched as, that process's argv tail, and every pid
		# belonging to the pane.
		ar_detect "$pane_pid" "$SNAPSHOT" || continue
		local tool="$AR_TOOL" raw_args="$AR_RAW_ARGS" pids="$AR_PIDS"
		local pid_of_tool="$AR_PID" program_of_tool="$AR_PROGRAM"

		local AR_SID="" AR_NOTE="" AR_MODE=""
		case "$tool" in
		qwen) resolve_qwen "$pids" "$raw_args" || AR_MODE="" ;;
		dsh-tui) resolve_dsh_tui "$pids" "$pane_path" || AR_MODE="" ;;
		opencode) resolve_opencode "$pids" "$raw_args" "$pane_path" "$pid_of_tool" || AR_MODE="" ;;
		openclaw) resolve_openclaw "$raw_args" || AR_MODE="" ;;
		esac

		if [ -z "$AR_MODE" ]; then
			unresolved=$((unresolved + 1))
			ar_log "$target $tool ($pane_path): no session id — left as a plain shell"
			continue
		fi

		local args bin flag command_str
		# shellcheck disable=SC2086  # argv arrives flattened by ps; split it deliberately
		args=$(ar_filter_args "$tool" $raw_args)
		bin=$(ar_bin_name "$program_of_tool" "$tool")
		flag=$(ar_resume_flag "$tool")
		command_str="$bin${args:+ $args}"
		case "$AR_MODE" in
		id) command_str="$command_str $flag $AR_SID" ;;
		bare) command_str="$command_str $flag" ;;
		esac

		if ar_has_control "$command_str" || ar_has_control "$pane_path"; then
			unresolved=$((unresolved + 1))
			ar_log "$target $tool: control character in argv — skipped"
			continue
		fi

		jq -nc \
			--arg target "$target" \
			--arg pane_id "$pane_id" \
			--arg tool "$tool" \
			--arg sid "$AR_SID" \
			--arg cwd "$pane_path" \
			--arg command "$command_str" \
			--arg note "$AR_NOTE" \
			--arg mode "$AR_MODE" \
			--argjson pid "${pid_of_tool:-0}" \
			'{target:$target, pane_id:$pane_id, tool:$tool, session_id:$sid, cwd:$cwd, command:$command, pid:$pid, note:$note, mode:$mode}' \
			>>"$tmp" 2>/dev/null || continue
		entries=$((entries + 1))
		ar_log "$target $tool: ${AR_SID:-<${AR_MODE}>} [$AR_NOTE] -> $command_str"
	done

	if jq -s --arg saved_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		'{version:1, saved_at:$saved_at, entries:.}' \
		"$tmp" >"$OUTPUT_FILE.tmp" 2>/dev/null; then
		mv -f "$OUTPUT_FILE.tmp" "$OUTPUT_FILE"
	else
		rm -f "$OUTPUT_FILE.tmp"
		ar_log "failed to write $OUTPUT_FILE"
	fi
	ar_log "saved $entries assistant pane(s), $unresolved unresolved"
}

main "$@"
