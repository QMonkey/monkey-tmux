#!/usr/bin/env bash
# tmux-resurrect post-restore hook — relaunch each assistant on its saved session.
#
# Reads <resurrect-dir>/assistant-resurrect.json (written by save.sh) and types the
# recorded command into the pane it came from. Wired from .tmux.conf:
#
#   set -g @resurrect-hook-post-restore-all 'bash /path/assistant-resurrect/restore.sh'
#
# tmux-resurrect re-creates panes on restore, so pane_id (%) from the save is
# meaningless afterwards: entries are matched by session:window.pane, which is
# stable because resurrect restores the same layout. When that pane no longer
# exists (layout changed, session killed) the entry falls back to the single live
# shell pane whose working directory matches — an ambiguous fallback is refused
# rather than guessed, and a pane claimed by one entry is never offered to another.
#
# Nothing is typed into a pane that is not sitting at a shell prompt, so a pane
# resurrect restored another process into, or one this hook already launched, is
# left alone.
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)
# shellcheck disable=SC2034  # read by lib.sh's ar_log_init as the log fallback
AR_DIR="$SCRIPT_DIR"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

# Before any path is computed, and exit 0: aborting the hook would take resurrect's
# restore down with it.
ar_require_home || exit 0

RESURRECT_DIR=$(ar_resurrect_dir)
INPUT_FILE="$RESURRECT_DIR/assistant-resurrect.json"
LOG_FILE="$RESURRECT_DIR/assistant-resurrect.log"

# Pane tables, filled by main() and read by find_pane(). Declared at file level
# rather than `local` inside main() so find_pane keeps working whichever way it is
# reached; one value per index, five parallel arrays because a record with an empty
# field must not shift (see lib.sh).
P_TGT=()
P_ID=()
P_PID=()
P_PATH=()
P_CMD=()
P_KCWD=()
USED_PANES=()

# ar_opt plus a numeric guard: `sleep abc` would abort the hook with an error printed
# inside resurrect's restore spinner.
ar_delay() {
	local v
	v=$(ar_opt "$1" "$2")
	case "$v" in
	'' | *[!0-9.]* | *.*.*) printf '%s\n' "$2" ;;
	*) printf '%s\n' "$v" ;;
	esac
}

# $1 target, $2 cwd, $3 tool.
# Echoes a pane_id on success; 1 = no pane, 2 = the tool is already running there.
find_pane() {
	local want="$1" cwd="$2" tool="$3"
	local n match="" ambiguous=0
	for ((n = 0; n < ${#P_ID[@]}; n++)); do
		[ "${#USED_PANES[@]}" -gt 0 ] && _in_list "${P_ID[$n]}" "${USED_PANES[@]}" && continue
		ar_is_shell "${P_CMD[$n]}" || continue
		if [ "${P_TGT[$n]}" = "$want" ]; then
			if ar_detect "${P_PID[$n]}" "$SNAPSHOT" && [ "$AR_TOOL" = "$tool" ]; then
				return 2
			fi
			printf '%s\n' "${P_ID[$n]}"
			return 0
		fi
		if [ -n "$cwd" ] && [ "${P_PATH[$n]}" = "$cwd" ]; then
			[ -n "$match" ] && ambiguous=1
			match="${P_ID[$n]}"
		fi
	done
	[ "$ambiguous" = 1 ] && return 1
	[ -n "$match" ] && {
		printf '%s\n' "$match"
		return 0
	}
	return 1
}

# Live panes into the parallel arrays. `tr` + mapfile rather than splitting each
# record with `read`/`set --`: tab is IFS whitespace, so an empty pane_current_path
# (deleted directory) would shift the command into the path slot and the entry would
# be matched against the wrong pane.
read_panes() {
	local -a pl=()
	local n
	mapfile -t pl < <(ar_panes | tr '\t' '\n')
	for ((n = 0; n + 4 < ${#pl[@]}; n += 5)); do
		[ -n "${pl[n]}" ] || continue
		P_TGT+=("${pl[n]}")
		P_ID+=("${pl[n + 1]}")
		P_PID+=("${pl[n + 2]}")
		P_PATH+=("${pl[n + 3]}")
		P_CMD+=("${pl[n + 4]}")
	done
}

# $1 = entry index; sets TARGET CWD CMD TOOL SID MODE, leaving TOOL empty on failure.
read_entry() {
	local -a ef=()
	mapfile -t ef < <(
		jq -r "[.entries[$1] | .target, .cwd, .command, .tool, .session_id, .mode] | map(. // \"\") | .[]" \
			"$INPUT_FILE" 2>/dev/null
	)
	TARGET=${ef[0]:-}
	CWD=${ef[1]:-}
	CMD=${ef[2]:-}
	TOOL=${ef[3]:-}
	SID=${ef[4]:-}
	MODE=${ef[5]:-}
}

# Array index of a pane id, so an entry's pane can be read back out of the P_* arrays.
# Always succeeds: -1 means the id is not one of them.
pane_index_of() {
	local want="$1" n
	for ((n = 0; n < ${#P_ID[@]}; n++)); do
		[ "${P_ID[n]}" = "$want" ] && {
			printf '%s\n' "$n"
			return 0
		}
	done
	printf '%s\n' "-1"
}

# Where each pane shell actually is, in P_KCWD, from one lsof call for the whole server.
#
# `P_PATH` is tmux's `pane_current_path`, which answers with the *foreground* process's
# directory — measured: a shell in /etc running a child started in /usr reports /usr. The cd
# below is executed by the pane shell, so the comparison has to use the shell's own cwd.
# A pane lsof cannot see keeps an empty entry, and the tmux value is used instead.
read_kernel_cwds() {
	local pids n m
	local -a kc=()
	[ "${#P_PID[@]}" -gt 0 ] || return 0
	pids=$(printf '%s\n' "${P_PID[@]}" | paste -sd, -)
	[ -n "$pids" ] || return 0
	mapfile -t kc < <(ar_kernel_cwd "$pids" | tr '\t' '\n')
	for ((n = 0; n < ${#P_PID[@]}; n++)); do
		P_KCWD[n]=""
		for ((m = 0; m + 1 < ${#kc[@]}; m += 2)); do
			[ "${kc[m]}" = "${P_PID[n]}" ] && P_KCWD[n]="${kc[m + 1]}"
		done
	done
}

main() {
	local dry_run=0
	[ "${1:-}" = "--dry-run" ] && dry_run=1

	ar_log_init "$LOG_FILE" append

	command -v jq >/dev/null 2>&1 || {
		ar_log "jq missing: nothing restored"
		exit 0
	}
	[ -r "$INPUT_FILE" ] || {
		ar_log "no sidecar at $INPUT_FILE"
		exit 0
	}
	# A truncated or unexpected sidecar must not abort the restore resurrect is in the
	# middle of: report and exit quietly.
	jq -e '.entries | type == "array"' "$INPUT_FILE" >/dev/null 2>&1 || {
		ar_log "sidecar $INPUT_FILE unreadable or wrong shape"
		exit 0
	}
	local count
	count=$(jq '.entries | length' "$INPUT_FILE" 2>/dev/null)
	[ "${count:-0}" -gt 0 ] || {
		ar_log "sidecar holds no entries"
		exit 0
	}

	# Shells take a moment to come back (rc files, prompt hooks), so pane state is read
	# *after* this pause and every decision above and below works from that snapshot.
	local launch_delay stagger sent=0 skipped=0 i=0 pane status key dup j pane_cwd pi cd_cmd
	local -a CLAIMED=() CLAIMED_PANE=()
	launch_delay=$(ar_delay @ar-launch-delay 1.5)
	# Space out consecutive launches: several panes starting in the same instant
	# contend for the same auth/token cache and come up slower than one at a time.
	stagger=$(ar_delay @ar-stagger 0.5)
	[ "$dry_run" = 1 ] || sleep "$launch_delay"

	read_panes
	read_kernel_cwds
	SNAPSHOT=$(ar_snapshot)

	ar_log "restore: $count entry(ies)"
	while [ "$i" -lt "$count" ]; do
		# One value per line: session_id is legitimately empty for a bare resume, and
		# `read` on a tab-separated record would collapse that field and shift the
		# command into the tool slot.
		read_entry "$i"
		i=$((i + 1))
		[ -n "$TOOL" ] || continue

		if [ -z "$CMD" ] || ar_has_control "$CMD"; then
			skipped=$((skipped + 1))
			ar_log "$TARGET $TOOL: empty or control-character command — skipped"
			continue
		fi

		# Resume identity, and the dedup that goes with it. Two panes must not end up on
		# one conversation: they would both write to the same session, and the second is
		# never what the user wanted. This catches the case the save side cannot — a
		# selector-less lookup (OpenCode by cwd, a dsh-tui bare --resume) handing the same
		# newest session to every pane in that directory. Entries with no selector at all
		# (mode none, i.e. openclaw) are exempt: several panes attaching one gateway
		# session is that tool's intended behaviour.
		case "$MODE" in
		none) key="" ;;
		id) key="$TOOL|$SID" ;;
		*) key="$TOOL|bare|$CMD" ;;
		esac
		dup=""
		if [ -n "$key" ]; then
			for ((j = 0; j < ${#CLAIMED[@]}; j++)); do
				if [ "${CLAIMED[j]}" = "$key" ]; then
					dup="${CLAIMED_PANE[j]}"
					break
				fi
			done
			if [ -n "$dup" ]; then
				skipped=$((skipped + 1))
				ar_log "$TARGET $TOOL: same session as $dup ($SID) — left as a shell"
				continue
			fi
		fi

		# find_pane answers on stdout and signals the "already running" case through
		# its status, so both are needed: a plain assignment keeps the command
		# substitution's exit code in $?, which is why pane is not declared `local`
		# on the same line (`local pane=$(…)` reports the status of local instead).
		pane=$(find_pane "$TARGET" "$CWD" "$TOOL")
		status=$?
		case "$status" in
		2)
			ar_log "$TARGET $TOOL: already running in the pane — left alone"
			continue
			;;
		0) ;;
		*)
			skipped=$((skipped + 1))
			ar_log "$TARGET $TOOL: no free shell pane — skipped"
			continue
			;;
		esac

		# Resurrect's reuse branch (its restore.sh:185, taken unless the server holds exactly
		# one pane when continuum's delayed restore lands) never applies the saved
		# directory, so a pane can come back in the wrong project — and the next save records
		# that directory as the pane's own, which is how one bad boot keeps producing wrong
		# restores for days. Type the cd first: --resume belongs in the directory the
		# conversation was recorded in, not in whatever directory happened to open the pane.
		pi=$(pane_index_of "$pane")
		pane_cwd=""
		[ "$pi" -ge 0 ] && pane_cwd="${P_KCWD[pi]:-${P_PATH[pi]:-}}"
		if [ -n "$CWD" ] && [ "$pane_cwd" != "$CWD" ]; then
			if [ ! -d "$CWD" ]; then
				# Nothing to cd to: creating the directory would invent a project.
				ar_log "$TARGET $TOOL: recorded dir is gone — $CWD, pane sits in ${pane_cwd:-undetermined}"
			elif ar_has_control "$CWD"; then
				ar_log "$TARGET $TOOL: recorded dir has control characters — no cd"
			else
				# Single-quoted with any embedded quote closed around it: the text is typed
				# into whichever shell the pane runs, and this is the one form they all read
				# identically.
				cd_cmd="cd '$(printf '%s' "$CWD" | sed "s/'/'\\\\''/g")'"
				if [ "$dry_run" = 1 ]; then
					printf '%s -> %s : %s\n' "$TARGET" "$pane" "$cd_cmd"
				elif ! tmux send-keys -t "$pane" "$cd_cmd" Enter; then
					ar_log "$TARGET $TOOL: cd failed — resuming in ${pane_cwd:-undetermined}"
				else
					ar_log "$TARGET $TOOL: cd $CWD (pane was in ${pane_cwd:-undetermined})"
				fi
			fi
		fi

		if [ "$dry_run" = 1 ]; then
			printf '%s -> %s : %s\n' "$TARGET" "$pane" "$CMD"
		elif tmux send-keys -t "$pane" "$CMD" Enter; then
			ar_log "$TARGET $TOOL: resumed $SID in $pane"
			[ "$stagger" != 0 ] && sleep "$stagger"
		else
			skipped=$((skipped + 1))
			ar_log "$TARGET $TOOL: send-keys failed"
			continue
		fi

		# Claimed whether or not anything was typed: a dry run has to report the same
		# allocation the real run would make, otherwise it shows two panes taking one
		# slot and the dedup above can never be observed.
		sent=$((sent + 1))
		USED_PANES+=("$pane")
		if [ -n "$key" ]; then
			CLAIMED+=("$key")
			CLAIMED_PANE+=("$pane")
		fi
	done

	ar_log "restore: sent $sent, skipped $skipped"
	if [ "$dry_run" = 0 ] && [ "$sent" -gt 0 ]; then
		tmux display-message "assistant-resurrect: resumed $sent session(s)" 2>/dev/null
	fi
}

main "$@"
