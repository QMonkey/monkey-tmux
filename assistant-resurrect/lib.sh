#!/usr/bin/env bash
# Shared helpers for the vendored assistant-resurrect save/restore hooks.
#
# Sourced by save.sh and restore.sh; never run on its own.
#
# This replaces timvw/tmux-assistant-resurrect with what the assistants used
# here actually need (qwen, dsh-tui, opencode, openclaw). Upstream is ~4.5k
# lines because it supports ten assistants and installs SessionStart/SessionEnd
# hooks into each one; every assistant supported here already records its own
# session id in a file we can read, so nothing gets installed anywhere and no
# state has to be mirrored.

# Supported tools, in detection-priority order (shallowest pane process wins).
# shellcheck disable=SC2034  # AR_* below are out-parameters, read by the callers
# shellcheck disable=SC2086  # deliberate word splitting of the flag lists
AR_TOOLS="qwen dsh-tui opencode openclaw"

# State roots. Each assistant's own variable is honoured, read preferentially
# from the *pane process* environment (ar_proc_env) because a tmux hook inherits
# the server's environment, not the shell's — an override exported from a profile
# would otherwise be invisible here and the session would be silently skipped.
#
#   qwen      QWEN_HOME          (default ~/.qwen)
#   opencode  XDG_DATA_HOME      (default ~/.local/share)
#   dsh-tui   no override: it always writes ~/.dsh-tui
#   openclaw  nothing to read: sessions live gateway-side

# ---------------------------------- logging -----------------------------------

# Newest-run-only log: the hooks fire unattended (continuum saves every 5 min),
# so "why did this pane come back as a plain shell" must be answerable later.
# save.sh truncates (one record per save cycle); restore.sh passes "append" so the
# save that produced the entries is still readable beside the restore that consumed
# them — truncating in both once erased the only evidence of a bad save.
ar_log_init() {
	AR_LOG_FILE="${1:-$AR_DIR/assistant-resurrect.log}"
	if [ "${2:-}" = append ]; then
		printf -- '--- restore ---\n' >>"$AR_LOG_FILE" 2>/dev/null || AR_LOG_FILE=""
		return
	fi
	: >"$AR_LOG_FILE" 2>/dev/null || AR_LOG_FILE=""
}

ar_log() {
	[ -n "${AR_LOG_FILE:-}" ] || return 0
	printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >>"$AR_LOG_FILE" 2>/dev/null || true
}

# ------------------------------- resurrect dir --------------------------------

# Mirror tmux-resurrect's own resolution (@resurrect-dir, then ~/.tmux/resurrect,
# then the XDG location) so the sidecar sits next to the save files on either
# layout, and expand the $HOME/$HOSTNAME/~ placeholders resurrect allows there.
ar_resurrect_dir() {
	local dir host
	dir=$(tmux show-option -gqv @resurrect-dir 2>/dev/null)
	if [ -z "$dir" ]; then
		if [ -d "$HOME/.tmux/resurrect" ]; then
			dir="$HOME/.tmux/resurrect"
		else
			dir="${XDG_DATA_HOME:-$HOME/.local/share}/tmux/resurrect"
		fi
	fi
	host=$(hostname 2>/dev/null)
	printf '%s\n' "$dir" | sed "s,\$HOME,$HOME,g; s,\$HOSTNAME,$host,g; s,~,$HOME,g"
}

# ----------------------------------- timing -----------------------------------

# Bounded subprocess call. Both hooks run inline (save inside continuum's save,
# restore inside resurrect's spinner), so one wedged helper — a locked sqlite,
# a hung gateway RPC — would freeze the tmux server.
#
# The ladder follows scripts/lib/retry.sh's TIMEOUT_BIN, copied rather than imported:
# GNU timeout, then gtimeout (Homebrew coreutils on macOS), then run unguarded — a
# silent hang is recoverable by hand, whereas hard-requiring the binary would break the
# hook on a host with neither. Checking only `timeout` would let bounded execution lapse
# silently on macOS, which is exactly where the guard matters most (no continuum lock
# file there to notice it).
AR_TIMEOUT_BIN=$(command -v timeout 2>/dev/null || command -v gtimeout 2>/dev/null || true)

ar_timeout() {
	local secs="$1"
	shift
	if [ -n "$AR_TIMEOUT_BIN" ]; then
		"$AR_TIMEOUT_BIN" "$secs" "$@"
	else
		"$@"
	fi
}

# Refuse to run without $HOME, mirroring scripts/lib/common.sh's require_home().
#
# Every state root resolves through it (~/.qwen, ~/.dsh-tui, the XDG fallback for the
# sidecar directory, the resurrect dir's default), and under `set -u` an unset $HOME
# aborts mid-script: in save.sh that can leave a half-written sidecar, and nothing lands
# in the log because the log path itself needs $HOME. So check before any path is
# computed, and exit 0 — a hook failing must never fail the save it was called from.
ar_require_home() {
	[ -n "${HOME:-}" ] && return 0
	printf 'assistant-resurrect: $HOME is not set — skipping\n' >&2
	return 1
}

# Read a tmux global option ("" when unset).
ar_opt() {
	local v
	v=$(tmux show-option -gqv "$1" 2>/dev/null)
	printf '%s\n' "${v:-$2}"
}

# ------------------------------ process snapshot ------------------------------

# One snapshot for the whole hook; a `ps` per pane would dominate the cost.
# Separate -o flags on purpose: procps-ng 3.3.x reads `-o pid=,ppid=,args=` as
# a single column headed ",ppid=,args=", so the walk below would find nothing.
ar_snapshot() {
	ps -eo pid= -o ppid= -o args= 2>/dev/null
}

# BFS over the pane shell's descendants, "pid<TAB>args" per line, shallowest
# first. The parent map is built before the traversal because POSIX does not
# promise `ps` row order: a child row printed before its parent would detach
# that child from the pane, and an assistant would be missed at save or
# launched twice at restore.
ar_descendants() {
	local root="$1" snapshot="$2"
	[ -n "$root" ] || return 1
	printf '%s\n' "$snapshot" | awk -v root="$root" '
		{
			pid = $1; ppid = $2; line = $0
			sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]*/, "", line)
			args[pid] = line
			children[ppid] = (ppid in children) ? children[ppid] SUBSEP pid : pid
		}
		END {
			seen[root] = 1
			queue[++tail] = root
			while (head < tail) {
				cur = queue[++head]
				if (!(cur in children)) continue
				n = split(children[cur], kids, SUBSEP)
				for (i = 1; i <= n; i++) {
					child = kids[i] + 0
					if (child <= 0 || child in seen) continue
					seen[child] = 1
					queue[++tail] = child
					printf "%s\t%s\n", child, args[child]
				}
			}
		}'
}

# One variable from a live process's environment.
#
# Needed because the tmux server's environment is not the pane's: a tool that relocates
# its state root (QWEN_HOME, XDG_DATA_HOME) must be read from the process that wrote the
# state, not from the hook.
#
# ps only, trying the two forms the platforms actually implement: procps' `-o environ=`,
# then BSD/macOS' `ps eww`, which appends the environment after the command line (on
# procps the same call also yields the environment, so either one succeeding is enough).
# Values therefore split on whitespace — fine here, because the only variables read are
# state roots, which are paths.
ar_proc_env() {
	local pid="$1" name="$2" tok envline
	[ -n "$pid" ] || return 1
	envline=$(ps -p "$pid" -o environ= 2>/dev/null)
	[ -n "$envline" ] || envline=$(ps eww -p "$pid" 2>/dev/null)
	[ -n "$envline" ] || return 1
	local IFS=' '
	for tok in $envline; do
		case "$tok" in
		# ?* , not ?: a bare ? matches exactly one character, so every multi-char value
		# silently missed and each resolver fell back to the hook's own environment —
		# which is the server's, and usually wrong.
		"$name"=?*)
			printf '%s' "${tok#"$name"=}"
			return 0
			;;
		esac
	done
	return 1
}

# Every path a set of processes has open, one per line ($1 = space-separated pids).
#
# `lsof -p <list> -Fn`, whose `n…` records are the target paths: the one portable way to
# ask this question, since `ps` has no descriptor output and /proc does not exist on macOS.
# Measured against a live dsh-tui holder — 44 ms for a whole pane's pid list, and the same
# session.lock path a /proc listing returned. lsof wants a comma-separated list, so
# normalise through word splitting first (the caller's string may carry a leading space).
ar_open_paths() {
	local pids="$1" list
	# shellcheck disable=SC2086  # numeric pids, split on purpose
	list=$(echo $pids | tr ' ' ',')
	[ -n "$list" ] || return 1
	command -v lsof >/dev/null 2>&1 || return 1
	lsof -p "$list" -Fn 2>/dev/null | sed -n 's/^n//p'
}

# Kernel cwd per pid, as "pid<TAB>path" lines, one lsof call for the whole list.
#
# This is what a pane's shell would `pwd`, which tmux does not always report:
# `pane_current_path` is a reading, and it answers with the pane's *foreground* process
# directory — measured: a shell in /etc running a child started in /usr reports /usr — and
# falls back to the pane's start directory when it cannot resolve one at all. restore.sh needs
# the shell's own directory, because that is where the cd it types will run.
#
# `-a -d cwd` limits records to the cwd descriptor, and with `-Fn` lsof emits no `f` field
# at all, so each `p<pid>` is followed by exactly one `n<path>`. Same dependency and the
# same macOS-portable route as ar_open_paths.
ar_kernel_cwd() {
	local pids="$1" list
	# shellcheck disable=SC2086  # numeric pids, split on purpose
	list=$(echo $pids | tr ' ' ',')
	[ -n "$list" ] || return 1
	command -v lsof >/dev/null 2>&1 || return 1
	lsof -a -d cwd -p "$list" -Fn 2>/dev/null |
		awk '/^p/{pid=substr($0,2); next} /^n/{if (pid != "") {printf "%s\t%s\n", pid, substr($0,2); pid = ""}}'
}

# When a process started, as an epoch.
#
# Only used to pair an OpenCode pid with the `run=` id it wrote into its own log, and
# whole-second resolution is enough there: the measured lag between exec and that log line
# is 2.7 s and stable across instances. `ps -o lstart=` exists on both procps and BSD; the
# date parse differs, so try GNU then BSD.
ar_proc_start_epoch() {
	local pid="$1" ls
	[ -n "$pid" ] || return 1
	command -v ps >/dev/null 2>&1 || return 1
	ls=$(ps -p "$pid" -o lstart= 2>/dev/null)
	[ -n "$ls" ] || return 1
	date -d "$ls" +%s 2>/dev/null ||
		date -j -f "%a %b %e %T %Y" "$ls" +%s 2>/dev/null
}

# First non-empty value of an environment variable across a pane's processes.
# The pane shell is checked last: an assistant started with an inline override
# (`QWEN_HOME=/x qwen`) carries the value itself while its parent shell does not.
ar_pane_env() {
	local name="$1"
	shift
	local pid v
	# Deliberately a split of a space-separated pid list; the name avoids `pids` so
	# the local -a below cannot be confused with the string of the same name that
	# save.sh passes across the source boundary.
	# shellcheck disable=SC2206
	local -a procs=($*)
	# Deepest process first: the assistant sits below its wrapper and its pane
	# shell, so an inline override is visible on the longest path.
	for ((pid = ${#procs[@]} - 1; pid >= 1; pid--)); do
		v=$(ar_proc_env "${procs[pid]}" "$name") || continue
		[ -n "$v" ] || continue
		printf '%s\n' "$v"
		return 0
	done
	[ "${#procs[@]}" -gt 0 ] && ar_proc_env "${procs[0]}" "$name"
}

# ---------------------------------- pane io -----------------------------------

# Pane -> session uuid for a live dsh-tui, read from the file descriptors it holds.
#
# dsh stamps the session id of the *most recent launch* into ~/.dsh-tui/last-run.json,
# which is one global record: with two dsh-tui panes the earlier one becomes
# unresolvable through it. Each instance instead keeps its own
# ~/.dsh/sessions/<cwd-slug>/<uuid>/session.lock open for as long as it runs (measured
# 2026-12-03 with two live instances in the same workspace: the deepest child of each
# pane tree — zsh → node bin/dsh-tui → dsh-tui.js → dsh-adapter/host-entry.js — held a
# distinct uuid, and the kernel lock table corroborated it with one FLOCK WRITE row per
# pid). The directory name *is* the `--resume` value, and it follows a session switch
# inside the TUI, because the lock moves with it.
#
# Only the holder has the descriptor, so every pid in the pane tree is passed (that is what
# ar_detect collects), not just the one whose argv matched — and one lsof call covers the
# whole list.
ar_dsh_lock_session() {
	local pids="$1" match m mt
	local -a found=()
	while IFS= read -r match; do
		found+=("$match")
	done < <(ar_open_paths "$pids" |
		sed -n 's#.*/\.dsh/sessions/[^/]*/\([0-9a-f][0-9a-f-]*[0-9a-f]\)/session\.lock$#\1#p' | sort -u)
	case "${#found[@]}" in
	0) return 1 ;;
	1)
		printf '%s\n' "${found[0]}"
		return 0
		;;
	esac
	# More than one: a delegated child session (delegationDepth > 0) can hold a second
	# lock inside the same pane. Prefer the one being written to most recently, which is
	# the conversation the user is actually in. The alternates go on a second output
	# line — a global would not survive the caller's command substitution — and the
	# caller puts it in the log so the guess is visible.
	local best="${found[0]}" bt=0
	for m in "${found[@]}"; do
		mt=$(stat -c %Y "$HOME/.dsh/sessions"/*"/$m/session.lock" 2>/dev/null) ||
			mt=$(stat -f %m "$HOME/.dsh/sessions"/*"/$m/session.lock" 2>/dev/null) || continue
		[ "${mt:-0}" -gt "$bt" ] && {
			bt="$mt"
			best="$m"
		}
	done
	printf '%s\n' "$best"
	printf 'alternates=%s\n' "${found[*]}"
}

# Live panes as "target<TAB>pane_id<TAB>pane_pid<TAB>path<TAB>command".
# The separator must be a real tab byte: tmux does not expand \t inside -F, it
# passes it through as two characters (verified on 3.6/3.7a), which would leave
# every field but the first empty.
#
# CONSUMERS MUST NOT `read` THIS FORMAT. Tab counts as whitespace for IFS, so
# bash collapses a run of tabs into one delimiter and an empty field shifts every
# later field left — a pane whose path is empty (deleted directory) puts the
# command in the path slot, and a dsh-tui record with an empty sessionId put the
# backend id in the session slot, which is how `dsh-tui --resume dsh` got typed.
# Turn a record stream into one value per line instead (tr '\t' '\n' + mapfile,
# or jq's comma-separated field list, which already emits one line per value);
# mapfile preserves empty lines, so positions stay aligned.
ar_panes() {
	tmux list-panes -a -F \
		$'#{session_name}:#{window_index}.#{pane_index}\t#{pane_id}\t#{pane_pid}\t#{pane_current_path}\t#{pane_current_command}' \
		2>/dev/null
}

# Is the pane's foreground process a plain shell? That is the only state where
# typing a command is safe: it interrupts nothing and the prompt is ready.
# Login shells show as the bare name (tmux reports comm, not argv[0]).
ar_is_shell() {
	local cmd="${1#-}" dshell
	dshell=$(tmux show-options -gv default-shell 2>/dev/null)
	dshell="${dshell##*/}"
	dshell="${dshell#-}"
	case "$cmd" in
	zsh | bash | fish | sh | dash | ksh | csh | tcsh | ash | nu | elvish | xonsh) return 0 ;;
	esac
	[ -n "$dshell" ] && [ "$cmd" = "$dshell" ]
}

# --------------------------------- argv model ---------------------------------

# `ps` output arrives with quoting already flattened, so an argv is a
# whitespace-separated token list. The helpers below accept that: a path
# containing a space fails to match rather than mis-matches, and a flag value
# containing a space comes back split in two (documented limitation).

# Echo "<program>\t<args after program>" for the command a pane process was
# actually started with, nothing for a non-assistant.
#
# The program token is the first token that is neither an interpreter/launcher
# nor a flag, i.e. `node ~/.npm-global/bin/qwen` -> `~/.npm-global/bin/qwen`,
# `/usr/bin/node26 --expose-gc .../cli.js -y` -> `.../cli.js`. Testing only
# that token (instead of "does any token contain the name") is what keeps
# `rg opencode` or `vim qwen.md` from being read as an assistant session.
ar_program_of() {
	local argv="$1" tok base program="" args="" skipped=0
	local IFS=' '
	for tok in $argv; do
		[ "$skipped" = 1 ] && {
			args="${args:+$args }$tok"
			continue
		}
		base="${tok##*/}"
		case "$base" in
		node | node[0-9]* | nodejs | bun | deno | tsx | ts-node | python3 | python | bash | sh | dash | zsh | env | timeout | nice | setsid | npx | tsc) continue ;;
		esac
		case "$tok" in -*) continue ;; esac
		program="$tok"
		skipped=1
	done
	[ -n "$program" ] || return 1
	printf '%s\t%s\n' "$program" "$args"
}

# Which assistant is this program token? Echoes a tool name.
#
# Path-based matching because every one of these is a node CLI installed under
# its package directory; the bare names cover a user invoking the bin directly.
#
# openclaw needs one extra test because the same package also runs its long-lived
# gateway and RPC subcommands, and replaying one of those into a pane is not a
# conversation (some of them would be destructive: reset, uninstall, cron add).
# The subcommand is *positional*, so the test has to find the first positional
# token of the argument tail — and note that **no subcommand at all is the TUI**:
# `openclaw` with no arguments opens the terminal UI (verified: it answers "OpenClaw
# TUI needs an interactive TTY" when stdin is not a tty), which is how the pane is
# normally started.
#
# $2 is the tail that ar_program_of already split out; passing the whole argv and
# stripping the program token here instead would depend on `local` assignment
# ordering, which bash does not guarantee — all the words of one `local` are
# expanded before any of them is assigned.
ar_tool_of_program() {
	local program="$1" tail="$2" base sub ctok
	base="${program##*/}"
	case "$base" in
	*.worker.js | worker.js | openclaw-gateway) return 1 ;;
	esac
	case "$program" in
	*/@qwen-code/qwen-code/* | */bin/qwen | qwen)
		printf 'qwen\n'
		return 0
		;;
	*/@deepseek-harness-tui/* | */dsh-tui/bin/* | */bin/dsh-tui | */profiles/dsh-tui/* | dsh-tui | dst)
		printf 'dsh-tui\n'
		return 0
		;;
	*/opencode-ai/* | */bin/opencode | opencode | opencode.exe)
		printf 'opencode\n'
		return 0
		;;
	*/openclaw/openclaw.mjs | */openclaw/dist/* | */openclaw/bin/* | */bin/openclaw | openclaw)
		# Exact token comparison, not a substring test: a "*-h*" pattern would also
		# fire on an install path containing "-h".
		local IFS=' '
		for ctok in $tail; do
			case "$ctok" in
			-h | --help | -V | --version) return 1 ;;
			esac
		done
		sub=$(ar_first_positional "$tail")
		case "$sub" in
		tui | terminal | chat | resume | setup | onboard | configure | "")
			printf 'openclaw\n'
			return 0
			;;
		esac
		;;
	esac
	return 1
}

# First positional token of an argument tail — openclaw's subcommand, or empty when
# it was started bare. Global flags that take a value are skipped together with
# their argument, or `openclaw --profile work` would read as subcommand "work".
# Arity from `openclaw --help`: --container, --log-level and --profile take a value;
# --dev, --no-color and -h do not.
ar_first_positional() {
	local tok expect=0
	local IFS=' '
	for tok in $1; do
		if [ "$expect" = 1 ]; then
			expect=0
			continue
		fi
		case "$tok" in
		--container | --log-level | --profile)
			expect=1
			continue
			;;
		-*) continue ;;
		esac
		printf '%s\n' "$tok"
		return 0
	done
	return 0
}

# --------------------------------- arg replay ---------------------------------

# Which arguments of a launch command may be replayed.
#
# Whitelist, not blacklist. `ps` hands over argv with its quoting already
# stripped, so the arity of any flag we do not recognise is a guess: `--foo bar`
# is either a flag with a value or a boolean followed by a positional. Guessing
# wrong has two failure modes, one of them bad — re-reading a dropped flag's value
# as a positional re-submits it to the model, and replaying an unknown flag can
# point the session somewhere else (--proxy, --url carry credentials) or re-fire a
# one-shot (-p/--prompt, --message). Keeping only flags whose arity was read off
# each tool's own --help means an unlisted flag is silently lost rather than
# silently harmful.
#
#   AR_KEEP     flags to replay (both `--flag v` and `--flag=v` forms)
#   AR_VALUE    subset of AR_KEEP that takes a separate value token
#   AR_KEEP_POS keep positional tokens (workspace target, subcommand) or drop
#               them (for these CLIs a bare positional is prompt text)
ar_flag_policy() {
	AR_KEEP=""
	AR_VALUE=""
	AR_KEEP_POS=0
	case "$1" in
	qwen)
		# -s is --sandbox here, not a session selector; --resume/--continue/
		# --session-id/--fork-session are absent on purpose — save.sh appends the
		# id it resolved, and a second selector would conflict.
		AR_KEEP="-y --yolo -d --debug --bare --safe-mode --restore-ask-user-question --experimental-lsp -m --model --fallback-model --approval-mode --advisor --workflow-mode --output-style --max-session-turns -s --sandbox --channel --allowed-mcp-server-names --disable-mcp-server --mcp-config"
		AR_VALUE="-m --model --fallback-model --approval-mode --advisor --workflow-mode --output-style --max-session-turns -s --sandbox --channel --allowed-mcp-server-names --disable-mcp-server --mcp-config"
		;;
	dsh-tui)
		# The positional is the workspace target (path or URL), which decides which
		# repo the session opens in; a prompt can only follow `--`, which ends the
		# loop above it.
		AR_KEEP="--backend"
		AR_VALUE="--backend"
		AR_KEEP_POS=1
		;;
	opencode)
		AR_KEEP="-m --model --agent --pure --mini --no-replay --replay-limit --print-logs --log-level --port --hostname"
		AR_VALUE="-m --model --agent --replay-limit --log-level --port --hostname"
		;;
	openclaw)
		# --token, --password and --tls-fingerprint stay out (secrets and a cert
		# pin that goes stale), --message would be sent again, and --url is dropped
		# because it can embed a token — the gateway address comes from
		# openclaw.json instead. Positionals carry the subcommand and, for
		# `openclaw resume <query>`, the session key.
		AR_KEEP="--local --deliver --dev --session --thinking --history-limit --profile --container"
		AR_VALUE="--session --thinking --history-limit --profile --container"
		AR_KEEP_POS=1
		;;
	*) return 1 ;;
	esac
}

_in_list() { # <needle> <list...>
	local n="$1"
	shift
	local x
	for x in "$@"; do
		[ "$x" = "$n" ] && return 0
	done
	return 1
}

# Rebuild the replayable argument string from the tokens after the program token.
ar_filter_args() {
	local tool="$1"
	shift
	ar_flag_policy "$tool" || return 1
	local -a kept=()
	local tok bare hadval

	while [ "$#" -gt 0 ]; do
		tok="$1"
		shift
		[ "$tok" = "--" ] && break # everything after is literal prompt text
		hadval=0
		[[ "$tok" == *=* ]] && hadval=1
		bare="${tok%%=*}"
		if _in_list "$bare" $AR_KEEP; then
			kept+=("$tok")
			if [ "$hadval" = 0 ] && _in_list "$bare" $AR_VALUE && [ "$#" -gt 0 ]; then
				kept+=("$1")
				shift
			fi
			continue
		fi
		if [[ "$tok" == -* ]]; then
			# Unlisted flag: drop it, and drop a following non-flag token so an
			# unknown value cannot be re-read as a positional prompt.
			if [ "$hadval" = 0 ] && [ "$#" -gt 0 ] && [[ "$1" != -* ]]; then
				shift
			fi
			continue
		fi
		[ "$AR_KEEP_POS" = 1 ] && kept+=("$tok")
	done
	[ "${#kept[@]}" -gt 0 ] && printf '%s\n' "${kept[*]}"
}

# ----------------------------------- safety -----------------------------------

# Refuse to type anything containing a control character: send-keys delivers
# those bytes as keystrokes, where no quoting stops a CR or ^C from acting on the
# pane's line editor. Tab is included — ps has already flattened argv, so a tab
# that survived into a flag value means the value was split in two anyway, and it
# would also break the tab-separated sidecar fields restore reads.
#
# No NUL check: bash cannot store a NUL in a variable — $'\0' expands to an empty
# string, so a pattern built from it matches every value — and read(2)/command
# substitution truncate at the byte anyway.
ar_has_control() {
	case "$1" in
	*$'\n'* | *$'\r'* | *$'\t'* | *$'\a'* | *$'\b'* | *$'\e'* | *$'\v'*) return 0 ;;
	esac
	return 1
}

# --------------------------------- detection ----------------------------------

# Inspect one pane: sets AR_TOOL / AR_PROGRAM / AR_RAW_ARGS / AR_PID to its
# shallowest assistant process and AR_PIDS to every pid in the pane (including
# the shell, which covers `exec qwen`). Shared by both hooks: save needs the
# resolution inputs, restore needs the "already running, do not relaunch" test.
# Returns 1 when the pane hosts no supported assistant.
ar_detect() {
	local pane_pid="$1" snapshot="$2"
	AR_TOOL=""
	AR_PROGRAM=""
	AR_RAW_ARGS=""
	AR_PID=""
	AR_PIDS="$pane_pid"

	local pid argv line prog_tok program tool
	local -a pane_argv=()
	while IFS=$'\t' read -r pid argv; do
		[ -n "$pid" ] || continue
		AR_PIDS="$AR_PIDS $pid"
		pane_argv+=("$pid"$'\t'"$argv")
	done < <(ar_descendants "$pane_pid" "$snapshot")

	for line in "${pane_argv[@]}"; do
		pid="${line%%$'\t'*}"
		argv="${line#*$'\t'}"
		prog_tok=$(ar_program_of "$argv") || continue
		program="${prog_tok%%$'\t'*}"
		AR_RAW_ARGS="${prog_tok#*$'\t'}"
		tool=$(ar_tool_of_program "$program" "$AR_RAW_ARGS") || continue
		AR_PID="$pid"
		AR_PROGRAM="$program"
		AR_TOOL="$tool"
		return 0
	done
	return 1
}
