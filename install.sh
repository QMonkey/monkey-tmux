#!/usr/bin/env bash
set -euo pipefail

# ──────────────────────────────────────────────────────────────
# monkey-tmux one-shot installer
# Usage: curl -fsSL https://raw.githubusercontent.com/QMonkey/monkey-tmux/master/install.sh | bash 2>&1 | tee monkey-tmux-install.log
#
# The shared installer (sudo, packages, clone, checkhealth, symlinks,
# completion) lives in scripts/ — a `git subtree` of
# github.com/QMonkey/monkey-scripts. On the curl|bash path there is no
# checkout at all, so install.sh clones THIS repo and runs the copy of
# install.sh inside it — that copy carries its own scripts/, so the
# installer and the framework it loads are always the same revision.
# ──────────────────────────────────────────────────────────────

# ──────────────────────── repository identity ────────────────────────
# Declared before the framework is sourced: the bootstrap below needs both
# values, and clones into the very directory clone_project would have used —
# one clone per run, not two.
PROJECT=monkey-tmux
PROJECT_REPO=https://github.com/QMonkey/monkey-tmux.git
INSTALL_DIR="${INSTALL_DIR:-$HOME/Documents/monkey-tmux}"

# No scripts/ next to this file: either a checkout predating the subtree
# commit (pull it in and carry on), a .git-less directory (zip/tarball),
# or `curl | bash`, which has no checkout at all. The latter two bootstrap
# through INSTALL_DIR and run the install.sh from that checkout, so
# installer and scripts/ always come from the same revision.
_monkey_scripts="$(dirname "${BASH_SOURCE[0]:-$0}")/scripts"
if [ ! -f "$_monkey_scripts/install.sh" ]; then
	_monkey_self="${BASH_SOURCE[0]:-$0}"
	_monkey_dir="$(dirname "$_monkey_self")"
	if [ -f "$_monkey_self" ] && [ -d "$_monkey_dir/.git" ]; then
		# Outdated checkout: update it in place and keep running from it.
		git -C "$_monkey_dir" pull --ff-only || true
		if [ ! -f "$_monkey_dir/scripts/install.sh" ]; then
			printf '%s\n' "monkey-scripts missing from $_monkey_dir (no scripts/ subtree)." >&2
			printf '%s\n' "  git -C $_monkey_dir pull    # outdated checkout — or the repo never added the subtree" >&2
			exit 1
		fi
		_monkey_scripts="$_monkey_dir/scripts"
	else
		# curl|bash or a .git-less directory: the only path to a
		# same-revision scripts/ is the INSTALL_DIR checkout.
		# clone_project cannot do this job — it lives in the very
		# scripts/ being fetched. INSTALL_DIR is where the framework's clone
		# step would have put the checkout too, so that step only confirms it.
		if [ -d "$INSTALL_DIR/.git" ]; then
			# An install already lives here: update it, then run that one.
			git -C "$INSTALL_DIR" pull --ff-only || true
		elif [ -d "$INSTALL_DIR" ] && [ -n "$(ls -A "$INSTALL_DIR")" ]; then
			# git clone would refuse too, so say why in our own words.
			printf '%s\n' "$INSTALL_DIR is not empty and is not a git clone." >&2
			printf '%s\n' "  move it aside, delete it, or set INSTALL_DIR elsewhere." >&2
			exit 1
		else
			# Fresh clone — the ONLY sub-branch where git is hard-required:
			# the pull sub-branch above degrades gracefully without it, and
			# a zip/tarball must not fail here just for a missing git.
			if ! command -v git >/dev/null 2>&1; then
				printf '%s\n' "git is required to clone $PROJECT — install it first (e.g. sudo apt-get install git), then re-run." >&2
				exit 1
			fi
			# No retry() available yet — the framework loads only after this
			# clone succeeds — so inline the standard 3 attempts. A failed
			# clone leaves a partial directory behind; remove it so the next
			# attempt cannot trip over "already exists". This branch only
			# runs on a fresh install (INSTALL_DIR did not exist or was
			# empty), so the rm can never delete pre-existing data.
			_monkey_rc=1
			for _monkey_attempt in 1 2 3; do
				if git clone "$PROJECT_REPO" "$INSTALL_DIR"; then
					_monkey_rc=0
					break
				fi
				rm -rf "$INSTALL_DIR"
				if [ "$_monkey_attempt" -lt 3 ]; then
					sleep 2
				fi
			done
			[ "$_monkey_rc" -eq 0 ] || exit 1
		fi
		# </dev/null: on the curl|bash path stdin is the script pipe, and the
		# inner installer must not read what is left of the outer one.
		exec bash "$INSTALL_DIR/install.sh" "$@" </dev/null
	fi
fi
# shellcheck source=/dev/null
. "$_monkey_scripts/install.sh"

# ──────────────────────── layout & data ────────────────────────
TMUX_SRC_DIR="${TMUX_SRC_DIR:-$HOME/Documents/tmux}" # only for the fallback build
ACQUIRE_TIOCSTI="${ACQUIRE_TIOCSTI:-monkey-tmux}"
INSTALL_INFO=(
	"tmux source: ${CYAN}${TMUX_SRC_DIR}${NC} (used only for the fallback build)"
)

SYMLINKS=(
	"$INSTALL_DIR/.tmux.conf|$HOME/.tmux.conf"
)

SUMMARY_LINES=(
	"  Config:   ${CYAN}$INSTALL_DIR/.tmux.conf${NC} → ${CYAN}~/.tmux.conf${NC}"
	"  Plugins:  ${CYAN}~/.tmux/plugins/${NC} (TPM)"
	""
	"  Run ${CYAN}tmux${NC} to start."
	"  Update tmux: ${CYAN}cd $TMUX_SRC_DIR && git pull && ./configure && make && sudo make install${NC} (only if the distro build is broken/outdated)"
	"  Update monkey-tmux: ${CYAN}cd $INSTALL_DIR && git pull${NC}"
)

# ──────────────────────── project steps ────────────────────────
tmux_version() {
	# "tmux 3.7b" -> "3.7b"; also handles "tmux next-3.4" (shared
	# extract_version, lib/common.sh — the regex keeps suffix letters).
	extract_version tmux '[0-9]+\.[0-9]+[a-z]*'
}

# tmux 3.7 — 3.7b: exiting a session crashes tmux instead of switching to the
# next one. Regression introduced in 3.7 (commit 3c3d9ce3, sorting refactor),
# fixed in 3.7c (commit c515d8ca — e.g. Arch ships 3.7c unaffected). Remove
# these entries once no distro ships 3.7 — 3.7b anymore.
# https://github.com/tmux/tmux/issues/5344
tmux_is_known_bad() {
	case "$1" in
	3.7 | 3.7a | 3.7b) return 0 ;;
	*) return 1 ;;
	esac
}

tmux_ok() {
	have_native_cmd tmux || return 1
	local ver
	ver=$(tmux_version)
	[[ -z "$ver" ]] && return 1
	tmux_is_known_bad "$ver" && return 1
	# 3.5, not 3.4: .tmux.conf uses `destroy-unattached keep-last`, and
	# DISTRO-PACKAGED 3.4 can reject it — CentOS Stream's 3.4 fails with
	# "bad value: keep-last" even though upstream 3.4 added the value.
	# Version-guard the INSTALL, not the config — so every distro whose
	# tmux is below 3.5 gets the source build once and the config stays
	# single-pathed.
	version_ge "$ver" "3.5"
}

build_tmux_from_source() {
	info "Building tmux from source (master)..."
	# autotools: the master branch has no generated ./configure — autogen.sh
	# (which needs autoconf/automake) must run before configure.
	install_build_deps toolchain vcs autotools libevent ncurses bison
	clone_repo https://github.com/tmux/tmux.git "$TMUX_SRC_DIR" ||
		fail "tmux source clone failed."

	pushd "$TMUX_SRC_DIR" >/dev/null
	info "Compiling tmux (master) with ${JOBS} jobs..."
	if [ ! -f ./configure ]; then
		sh ./autogen.sh 2>&1 | tee /tmp/tmux-autogen.log || {
			fail "tmux autogen.sh failed. Check /tmp/tmux-autogen.log"
		}
	fi
	./configure 2>&1 | tee /tmp/tmux-configure.log || {
		fail "tmux configure failed. Check /tmp/tmux-configure.log"
	}
	make -j"$JOBS" 2>&1 | tee /tmp/tmux-build.log || {
		fail "tmux build failed. Check /tmp/tmux-build.log"
	}
	info "Installing tmux..."
	sudo_cmd make install 2>&1 | tee /tmp/tmux-install.log || {
		fail "tmux install failed. Check /tmp/tmux-install.log"
	}
	popd >/dev/null

	export PATH="/usr/local/bin:$PATH"
	hash -r
}

install_tmux() {
	# openSUSE splits the terminfo database: terminfo-base is minimal and
	# terminfo-screen carries only screen.* aliases — NO tmux entries in
	# either. Without the full terminfo package, every shell inside tmux
	# hits "tset: unknown terminal type tmux-256color".
	if [ "$OS" = opensuse ]; then
		install_pkg terminfo ||
			warn "could not install terminfo — tmux may report an unknown terminal type (tmux-256color)."
	fi
	if tmux_ok; then
		ok "tmux $(tmux_version) already installed and meets requirement (>= 3.5, no known-bad release)."
		return 0
	fi
	# Modern distros already ship a tmux that passes tmux_ok — the system
	# package is preferred (security updates, no compiler toolchain needed).
	# The source build only kicks in for old distros (e.g. AlmaLinux 9's
	# 3.2a, CentOS 7's 1.8) or known-bad releases (see tmux_is_known_bad),
	# and builds tmux MASTER.
	info "Installing tmux via the system package manager..."
	install_pkg tmux || warn "system package manager failed — will try building from source."
	if tmux_ok; then
		ok "tmux $(tmux_version) installed."
		return 0
	fi
	build_tmux_from_source
	if tmux_ok; then
		ok "tmux $(tmux_version) built and installed successfully."
	else
		fail "tmux installation completed but tmux is still missing or below requirement."
	fi
}

# No fzf step here: checkhealth.sh's spec row declares the brew,pkg order, so
# a missing fzf is brew-installed with the distro manager as the safety net,
# by checkhealth --install itself.

# Clone the plugins listed in .tmux.conf — what TPM's prefix+I does, without
# needing a running tmux server. tmux-fingers' binary is built by its own
# wizard on first use inside tmux.
install_tpm_and_plugins() {
	# clone_repo owns the whole lifecycle: repair (interrupted clone), pull
	# (existing healthy checkout — plugins also refresh on a re-run), clone
	# (missing), retry inside.
	local tpm_dir="${HOME}/.tmux/plugins/tpm"
	if clone_repo https://github.com/tmux-plugins/tpm "$tpm_dir"; then
		ok "TPM → $tpm_dir"
	else
		warn "TPM clone failed — tmux plugins will not install."
	fi

	local plugin repo
	while IFS= read -r plugin; do
		[ -n "$plugin" ] || continue
		repo="${HOME}/.tmux/plugins/$(basename "$plugin")"
		if clone_repo "https://github.com/$plugin" "$repo"; then
			ok "plugin → $repo"
		else
			warn "failed to clone plugin: $plugin"
		fi
		# `set [-a-z]+` also matches `set -as`/`set -gq` plugin declarations.
	done < <(grep -oE "set -[a-z]+ @plugin [\"'][^\"']+" "$INSTALL_DIR/.tmux.conf" | sed -E "s/set -[a-z]+ @plugin [\"']//")
	ok "Plugins installed."
}

# Every interactive, non-tmux shell attaches to the main session (self-guarded:
# no-op when $TMUX is set or the shell is non-interactive). Written via
# append_env_block so it lands in the profile files with dedup.
#
# `-d` claims the session without attaching, so its exit code is the answer to
# "did I just create it?": 0 → use the window it ships with; 1 → it already
# exists (another terminal, or continuum's restore winning the cold-start race)
# → open a window of our own. `-A` is then the only attach step, so no branch can
# die on `duplicate session`.
#
# The attach is `exec`, not `… && exit`: a tmux client exits **1** when its server
# dies (measured: `kill-server` → client rc=1), so `&& exit` leaves a login shell at
# a prompt after every kill-server — the "pre-tmux" shell that has to be exited by
# hand and that can run this block again, starting a second server and a second
# restore. exec makes the terminal's process *be* the client, so detach, lost server
# and last-pane-closed all end it and the terminal applies its own child-exited
# policy. The `has-session` probe preserves the original safety net: if tmux cannot be
# reached at all, exec never runs and the login shell survives with its error on screen.
install_autostart() {
	local block='if [[ -z "${TMUX:-}" ]] && [[ $- == *i* ]] && command -v tmux >/dev/null; then
	tmux new-session -d -s main 2>/dev/null || tmux new-window -t main 2>/dev/null
	tmux has-session -t main 2>/dev/null && exec tmux new-session -A -s main
fi'
	append_env_block "monkey-tmux auto-start" "$block" "tail"
	ok "tmux auto-start added to shell profiles."
}

# ──────────────────────── hooks ────────────────────────
# A hook prints its own trailing blank line when it produced output.
install_step_prepare() {
	ensure_git
	printf '\n'
}
install_step_tool() {
	install_tmux
	printf '\n'
}
install_step_post_tool() {
	brew_ensure || true
	printf '\n'
}
install_step_after() {
	install_tpm_and_plugins
	printf '\n'
	install_autostart
	printf '\n'
}

install_main "$@"
