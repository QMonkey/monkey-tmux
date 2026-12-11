#!/usr/bin/env bash
# Install / check / remove the Qwen bridge hooks in $QWEN_HOME/settings.json.
#
#   assistant-scout/install.sh [install|status|uninstall]
#
# This is the extension half of assistant-scout/: qwen's hook payload is Claude's
# contract, so qwen can drive tmux-scout without patching the plugin — the hooks point
# at qwen-hook.js here, which writes scout's documented session contract using scout's
# own exported helpers. tmux-scout's checkout therefore stays pristine (a5a438c), and
# `prefix + U` / a re-clone cannot lose our work.
#
# Same contract tmux-scout's own managers follow: idempotent, unrelated settings keys
# preserved, and writes that go *through* the symlink rather than over it (this dotfiles
# layout keeps real files under ~/.config/agent and links the tool-native path at them;
# rename(2) would replace the link with a regular file and detach it from git).
set -uo pipefail

command -v jq >/dev/null 2>&1 || {
	echo "assistant-scout: jq is required" >&2
	exit 1
}

HERE=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)
HOOK="$HERE/qwen-hook.js"
QWEN_DIR="${QWEN_HOME:-$HOME/.qwen}"
SETTINGS="$QWEN_DIR/settings.json"

# Runtime resolution order inside the hook is $SCOUT_DIR first (a pane inherits it from
# tmux's global environment, so a plugin path change follows automatically), this baked
# value second as the fallback when tmux was not the caller.
SCOUT_DIR="${SCOUT_DIR:-$HOME/.tmux/plugins/tmux-scout}"
if [ ! -d "$SCOUT_DIR/scripts/lib" ]; then
	for candidate in "$HOME/.tmux/plugins/tmux-scout" \
		"$(dirname "$(dirname "$(readlink -f "$HOME/.tmux.conf" 2>/dev/null)" 2>/dev/null)")/tmux-scout"; do
		[ -d "$candidate/scripts/lib" ] && {
			SCOUT_DIR="$candidate"
			break
		}
	done
fi
[ -d "$SCOUT_DIR/scripts/lib" ] || {
	echo "assistant-scout: tmux-scout not found at $SCOUT_DIR — install it first (prefix + I)" >&2
	exit 1
}

# Events mapped by qwen-hook.js. Anything else qwen emits (PreCompact, TodoCreated,
# FileChanged, MessageDisplay, UserPromptExpansion, PostToolBatch, PermissionDenied,
# SessionDelete) is deliberately not subscribed: the hook would ignore it, and an unused
# subscription is a per-event node spawn for nothing.
EVENTS=(SessionStart UserPromptSubmit PreToolUse PermissionRequest PostToolUse
	PostToolUseFailure Notification Stop StopFailure SubagentStart SubagentStop SessionEnd)

# Tool-scoped events need the catch-all matcher; PreToolUse/PermissionRequest can outlive
# a slow human, so they get the long timeout like upstream's claude manager.
matcher_for() {
	case "$1" in
	PreToolUse | PermissionRequest | PostToolUse | PostToolUseFailure) printf '*\n' ;;
	*) printf '\n' ;;
	esac
}

timeout_for() {
	case "$1" in
	PreToolUse | PermissionRequest) printf '600\n' ;;
	*) printf '5\n' ;;
	esac
}

# Resolve the config through its symlink, if it has one.
#
# Two failure modes matter here, and both come from *silently* using the link path:
# rename(2) onto a symlink replaces the LINK (the versioned file under ~/.config/agent
# stops being the one qwen reads), and creating a file where a dangling link pointed
# does the same thing. So: a missing/dangling path returns the link untouched and the
# callers refuse to create it, and if neither resolver exists the function fails loudly
# rather than handing back the link.
real_target() {
	if [ ! -e "$SETTINGS" ]; then
		printf '%s\n' "$SETTINGS"
		return 0
	fi
	local resolved
	resolved=$(realpath -- "$SETTINGS" 2>/dev/null) ||
		resolved=$(readlink -f -- "$SETTINGS" 2>/dev/null)
	if [ -z "${resolved:-}" ]; then
		printf 'assistant-scout: cannot resolve %s (no realpath, no readlink -f) — refusing to write, mv would replace the symlink\n' "$SETTINGS" >&2
		return 1
	fi
	printf '%s\n' "$resolved"
}

command_string() {
	# Mirrors tmux-scout's own wrapper: if the plugin is gone, exit 0 rather than let the
	# CLI report a failing hook in the middle of a turn.
	printf '[ -e %s ] || exit 0; SCOUT_DIR=%s node %s %s\n' \
		"'$HOOK'" "'$SCOUT_DIR'" "'$HOOK'" "'$SCOUT_DIR'"
}

hook_entry() { # <event> -> json object
	local event="$1"
	jq -n --arg matcher "$(matcher_for "$event")" --argjson timeout "$(timeout_for "$event")" \
		--arg command "$(command_string)" \
		'{matcher:$matcher, hooks:[{type:"command", command:$command, timeout:$timeout}]}'
}

is_ours() { grep -qF "assistant-scout/qwen-hook.js"; }

status() {
	[ -r "$SETTINGS" ] || {
		printf 'Qwen bridge: %s not found\n' "$SETTINGS"
		return 1
	}
	local present total=0 have=0 event
	for event in "${EVENTS[@]}"; do
		total=$((total + 1))
		present=$(jq -r --arg e "$event" \
			'[.hooks[$e][]?.hooks[]? | select(.command | test("assistant-scout/qwen-hook\\.js"))] | length' \
			"$SETTINGS" 2>/dev/null)
		[ "${present:-0}" -gt 0 ] && have=$((have + 1))
	done
	printf 'Qwen bridge: %s/%s events wired (%s → %s)\n' "$have" "$total" "${SETTINGS##*/}" "$SCOUT_DIR"
	[ "$have" -eq "$total" ]
}

install() {
	[ -f "$(real_target)" ] || {
		printf 'Qwen bridge: refusing to create %s\n' "$SETTINGS" >&2
		return 1
	}
	local target tmp event groups count changed=0 command matcher timeout
	target=$(real_target) || return 1
	tmp="$target.tmp.$$"
	cp -p "$target" "$tmp" || return 1

	for event in "${EVENTS[@]}"; do
		matcher=$(matcher_for "$event")
		timeout=$(timeout_for "$event")
		command=$(command_string)
		# Byte-stable idempotence, not just semantic idempotence: this file lives in a
		# versioned dotfiles repo, so a re-install that rewrites it for nothing shows up
		# as phantom drift in `git status`. Only mutate when the entry is missing or
		# stale (an older command string) or duplicated.
		count=$(jq -r --arg e "$event" --arg m "$matcher" --arg c "$command" --argjson t "$timeout" '
			[ (.hooks[$e] // [])[]? | .hooks[]?
			  | select(.command | test("assistant-scout/qwen-hook\\.js"))
			  | select(.command == $c and .timeout == $t) ] | length' "$tmp" 2>/dev/null)
		if [ "${count:-0}" -eq 1 ]; then continue; fi

		groups=$(hook_entry "$event")
		jq --arg e "$event" --argjson new "$groups" '
			(.hooks[$e] // []) as $existing
			| ($existing | map(.hooks = ((.hooks // []) | map(select((.command // "")
					| test("assistant-scout/qwen-hook\\.js") | not)))
				| select((.hooks | length) > 0))) as $foreign
			| .hooks[$e] = ([$new] + $foreign)
		' "$tmp" >"$tmp.new" && mv -f "$tmp.new" "$tmp" || {
			rm -f "$tmp"
			return 1
		}
		changed=1
	done

	if [ "$changed" = 0 ]; then
		rm -f "$tmp"
		status
		return
	fi

	mv -f "$tmp" "$target" || {
		rm -f "$tmp"
		return 1
	}
	status
}

uninstall() {
	[ -r "$(real_target)" ] || return 0
	local target tmp event
	target=$(real_target) || return 1
	tmp="$target.tmp.$$"
	cp -p "$target" "$tmp" || return 1

	for event in "${EVENTS[@]}"; do
		jq --arg e "$event" '
			if .hooks and .hooks[$e] then
				(.hooks[$e] | map(.hooks = ((.hooks // []) | map(select((.command // "")
					| test("assistant-scout/qwen-hook\\.js") | not))))
				 | map(select((.hooks | length) > 0))) as $kept
				| (if ($kept | length) > 0 then .hooks[$e] = $kept else del(.hooks[$e]) end)
			else . end
		' "$tmp" >"$tmp.new" && mv -f "$tmp.new" "$tmp" || {
			rm -f "$tmp"
			return 1
		}
	done

	jq 'if .hooks and ((.hooks | length) == 0) then del(.hooks) else . end' "$tmp" >"$tmp.new" &&
		mv -f "$tmp.new" "$tmp"
	mv -f "$tmp" "$target" || {
		rm -f "$tmp"
		return 1
	}
	printf 'Qwen bridge: hooks removed from %s\n' "$target"
}

case "${1:-status}" in
install) install ;;
status) status ;;
uninstall) uninstall ;;
*)
	printf 'usage: %s [install|status|uninstall]\n' "$0" >&2
	exit 2
	;;
esac
