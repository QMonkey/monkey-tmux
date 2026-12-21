# monkey-tmux

A tmux configuration focused on functional completeness, performance, Vim-like keybindings, and TTY compatibility.

## Screenshot

![tmux](pictures/tmux.png "tmux")

## Features

- **Session persistence**: auto-save/restore via `tmux-resurrect` + `tmux-continuum` (every 5 min, `@continuum-save-interval`)
- **Vim-style copy mode**: `v/V/C-v` for selection, `H/L` for line nav, `h/j/k/l` for movement
- **Fuzz copy**: `tmux-fingers` provides vimium-style hint-based copy/paste
- **Fuzzy completion**: `extrakto` grabs text from the current window's scrollback into an fzf popup (insert/copy/open/edit/filter)
- **URL picker**: `prefix + u` fzf-picks URLs in the pane and opens them (`tmux-fzf-url`)
- **Pane/window management**: standard keybindings + `tmux-pain-control` + `tmux-sessionist`
- **fzf integration**: prefix+Z for fuzzy session/window/pane/command/keybinding/clipboard/process search
- **Clipboard**: `tmux-yank` for system clipboard, `tmux-open` for opening files/urls
- **Logging**: `tmux-logging` for saving pane output
- **Status bar**: custom Sonokai andromeda theme with session, hostname, time, battery
- **Automatic window naming**: tabs show `index.name`, where `name` is `process:directory` (basename), `process:~` in home, or `ssh` for remote sessions
- **AI agent monitoring**: `tmux-scout` status widget + fzf picker, extended by vendored
  `assistant-scout/` for Qwen Code, DSH TUI and OpenClaw (OpenCode uses the plugin's own hooks)
- **AI session persistence**: vendored `assistant-resurrect/` hooks restore Qwen Code, DSH TUI, OpenCode and OpenClaw sessions across tmux restarts
- **Mouse support**: native tmux mouse (`set -g mouse on`)
- **Modal indicator**: mode indicator (prefix/copy/sync/normal) in status bar
- **TTY-safe**: no powerline glyphs, pure block separators, works in any terminal

## Requirements

- tmux >= 3.5 (the config uses `destroy-unattached keep-last`, which distro-packaged 3.4 rejects — so the floor is 3.5, not the 3.4 that added the option upstream)
- [fzf](https://github.com/junegunn/fzf) >= 0.51 (required for `tmux-fzf`, `tmux-scout`, `extrakto`, `tmux-fzf-url`)
- [python3](https://www.python.org/) (required for `extrakto`; the OpenCode session and run lookup in `assistant-resurrect/`)
- [Node.js](https://nodejs.org/) >= 16 (required for `tmux-scout`)
- [jq](https://jqlang.github.io/jq/) (required for `assistant-resurrect/`)
- [lsof](https://github.com/lsof-org/lsof) (required for `assistant-resurrect/`: per-process session binding — no `/proc` is read, so the hooks work the same on macOS)
- xclip, xsel (X11) or [wl-clipboard](https://github.com/bugaevc/wl-clipboard) (Wayland) — a clipboard provider for `tmux-yank`; macOS uses the built-in `pbcopy`, WSL the Windows `clip.exe`
- [ripgrep](https://github.com/BurntSushi/ripgrep) (optional — recommended for faster fzf search; never installed automatically)

`tmux-fzf-url` downloads its `xre` helper on first use (needs `curl` once).

### Install dependencies

```bash
# Ubuntu/Debian
sudo apt-get install git fzf python3 nodejs jq debianutils xclip

# OpenSUSE
sudo zypper install git fzf python3 nodejs jq which terminfo

# CentOS (enable EPEL first)
sudo dnf install epel-release
sudo dnf install git fzf python3 nodejs jq xclip

# Arch Linux
sudo pacman -S git fzf python nodejs jq which xclip

# macOS
brew install git fzf python3 node jq
```

`checkhealth.sh --install` resolves these names per distro (`node` → `nodejs`,
Arch's `python`, Debian/Ubuntu's `which` inside `debianutils`), so the check
script is the shorter path. On openSUSE the full `terminfo` package matters:
`terminfo-base`/`terminfo-screen` carry no `tmux-256color` entry, so every
shell inside tmux hits `tset: unknown terminal type tmux-256color`.

## Installation

Pick one of the two ways below: a one-click script, or manual setup.

### Option 1: One-click install

Install tmux (system package when possible, built from source only if the distro version is too old or known-broken), all dependencies, and the plugin set automatically:

```bash
curl -fsSL https://raw.githubusercontent.com/QMonkey/monkey-tmux/master/install.sh | bash 2>&1 | tee monkey-tmux-install.log
```

> The one-liner needs `git` besides `curl` itself: the installer clones this repository into `~/Documents/monkey-tmux` before it can install anything. If `git` is missing, the script stops with an error — install it with your system's package manager and re-run the same command.

What the script does, step by step:

1. Pre-authorize `sudo` once — the only password entry of the whole run — and install a **temporary** NOPASSWD sudoers drop-in for the invoking user, removed automatically on exit. Homebrew resets the sudo timestamp on every `brew` invocation and WSL2 clock jumps invalidate tickets; NOPASSWD makes the run immune to both in any command order. If the drop-in cannot be installed, or is written but not parsed, the run falls back to the sudo timestamp: one re-authentication on a long run, and a privileged step that cannot prompt fails and is reported instead
2. Install tmux — the system package is preferred (tmux >= 3.5 is all the config needs); if the distro version is too old or a known-bad release (3.7, 3.7a, 3.7b crash on session exit), tmux master is built from source into `/usr/local`
3. Install Homebrew (Linuxbrew) as the fallback package manager — its shellenv is persisted to your shell rc files (with PATH dedup guards) even when Homebrew already existed
4. Clone monkey-tmux to `~/Documents/monkey-tmux` (or update it if already cloned)
5. Install the dependencies (git, which, fzf >= 0.51, node, jq, python3, a clipboard provider) via `checkhealth.sh --install`; fzf asks Homebrew first and the distro manager second (`brew,pkg` — most distro repos ship an fzf far below 0.51), and WSL Windows-PATH shims (`/mnt/...`) are detected so the real Linux packages get installed instead
6. Symlink `~/.tmux.conf` to the repo, clone TPM, and clone every plugin listed in `.tmux.conf` — no need to press `prefix + I`
7. Add the auto-start block to your shell profiles — every interactive non-tmux shell attaches to the `main` session, adding one window per terminal (see [Disable auto-start](#disable-auto-start))

> The script keeps the tmux source tree at `~/Documents/tmux` only when the fallback build was used. Once your distro ships a fixed/current tmux, remove `/usr/local/bin/tmux` to fall back to the system package.
>
> Set these before the one-liner to move things: `INSTALL_DIR` (where the repo is cloned and the config lives, default `~/Documents/monkey-tmux`), `TMUX_SRC_DIR` (source tree of the fallback build, default `~/Documents/tmux`), `JOBS` (build parallelism, default `nproc`). `SUDO_DROPIN` (NOPASSWD drop-in on/off) is documented by `./checkhealth.sh --help`.
>
> WSL note: the config yanks through Windows' `clip.exe` on purpose — it is the one "Windows shim" the scripts treat as a first-class tool.

### Option 2: Manual installation

```bash
git clone https://github.com/QMonkey/monkey-tmux.git ~/Documents/monkey-tmux
ln -sfn ~/Documents/monkey-tmux/.tmux.conf ~/.tmux.conf
```

Start tmux. The config's first-start hook clones TPM and installs every
plugin listed in `.tmux.conf` in a popup — `prefix + I` is the manual retry
for anything missing, `prefix + U` updates what is already there.

### Dependency check

Run `checkhealth.sh` to verify all dependencies are installed:

```bash
./checkhealth.sh
```

To auto-install missing packages:

```bash
./checkhealth.sh --install
```

Either run exits 1 when a required dependency is missing and 0 otherwise; a
missing optional tool never changes that.

### Install tmux-scout agent hooks

`tmux-scout` tracks AI coding agent sessions via hooks written into each
agent CLI's config. The hooks fire from the agent CLI itself, not from tmux
start. `.tmux.conf` checks them on every start and reload (in the background)
and runs `install` for any agent that is missing them, so after `prefix + I`
this is normally automatic — run it by hand to wire up all installed agents
(Claude Code, OpenCode, Cursor, Codex, Gemini, Kimi, Copilot CLI, etc.)
explicitly:

```bash
eval "$(tmux show-env -g SCOUT_DIR)" && "$SCOUT_DIR/scripts/setup.sh" install
```

To install hooks for a single agent, or to inspect/clean up:

```bash
eval "$(tmux show-env -g SCOUT_DIR)" && "$SCOUT_DIR/scripts/setup.sh" install --claude    # Claude Code only
eval "$(tmux show-env -g SCOUT_DIR)" && "$SCOUT_DIR/scripts/setup.sh" install --codex     # Codex only
eval "$(tmux show-env -g SCOUT_DIR)" && "$SCOUT_DIR/scripts/setup.sh" install --opencode  # OpenCode only
eval "$(tmux show-env -g SCOUT_DIR)" && "$SCOUT_DIR/scripts/setup.sh" install --cursor    # Cursor Agent only

eval "$(tmux show-env -g SCOUT_DIR)" && "$SCOUT_DIR/scripts/setup.sh" status   # Check installation status
eval "$(tmux show-env -g SCOUT_DIR)" && "$SCOUT_DIR/scripts/setup.sh" doctor   # Environment diagnostics
eval "$(tmux show-env -g SCOUT_DIR)" && "$SCOUT_DIR/scripts/setup.sh" uninstall # Remove all hooks
```

Re-run `install` only when the plugin directory has moved (e.g. TPM re-cloned
it to a new path) or when you add a new agent CLI — in that case the
automatic check on the next start (or `prefix + R`) picks it up by itself.

### Assistant → tmux-scout bridge (`assistant-scout/`)

tmux-scout registers eleven agents — claude, codex, opencode, gemini, copilot-cli, cursor, kimi,
hermes, coco, traex, agy — and **none of the three used here**: Qwen Code, DSH TUI, OpenClaw. Its
checkout is still **not modified**: it stays at upstream `a5a438c` with a clean worktree, so
`prefix + U` and a re-clone are both safe. `assistant-scout/` extends it through the contract
`docs/session-contract.md` defines for external producers, one route per tool — hooks for qwen,
file polling for dsh-tui, footer parsing for openclaw:

- `qwen-hook.js` is what qwen's hooks run. It reads qwen's Claude-shaped payload on stdin
  (`hook_event_name`, `session_id`, `tool_name`, `tool_input`, `permission_mode`) and calls
  the plugin's own exported helpers (`updateSessionDirect`, `defaultPaths`,
  `createHookContext` from `scripts/lib/hook-adapter.js`, `AGENT_EVENTS` from
  `scripts/lib/agent-events.js`) to write `~/.tmux-scout/sessions/<id>.json` with
  `agentType: "qwen"`.
- **A session start sends `session_start` then `discovered`.** `session_start` alone maps to
  `running` (`session-contract.js:275`; upstream `hooks/claude.js` likewise sends
  `status: 'working'`) — a claim that a turn is in flight. Harmless for a CLI the user prompts a
  second later, wrong for a session this repo's restore hook resumes: it then sits at its prompt
  for hours while the bar reads busy (measured: `phase=running`, `lastEvent=session_start`,
  `turnStartedAt=0` — no turn was ever opened). `discovered` alone is also wrong, and quieter: it
  maps to `idle` (`session-contract.js:298`, and `status-bar.js:78` gives idle its own `{I}`
  bucket) but is **not** in `SESSION_END_RESET_EVENTS` (`session-state.js:52-58`), and an explicit
  `endedAt: null` in the updates is ignored — so a session that had fired `SessionEnd` kept its end
  marker and `if (session.endedAt …) return 'hidden'` swallowed the row: idle in the store, nothing
  in the bar. `session_start` clears the marker (that is what the reset list is for), `discovered`
  then lands the phase. Verified end to end: `idle`, `endedAt=null`, `isVisibleInPicker='pane'`,
  `{I}` increments.
- **The row carries the real CLI pid.** qwen is not in scout's `AGENTS`, so scout's own resolver
  cannot find its process: `baseUpdates` handed back a transient wrapper pid (2950455) while the
  live CLI was 2940183, and the liveness check then marked the row `stale` (`staleReason: "pid …
exited while pane %2 remained"`), which is hidden whatever the phase says. `process.ppid` is no
  better — hooks run under a shell, so the parent is that wrapper. `qwen-hook.js` walks the
  ancestors for the same argv signature assistant-resurrect uses (`@qwen-code/qwen-code/`), ~3 ms,
  and stamps `pidSource: 'argv-chain'`. `baseUpdates` is deliberately unused for both reasons,
  including its ~103 ms per call: the hook is ~49 ms without it and runs on every tool call.
- **Waits must be resolved explicitly.** scout's reducer leaves a wait state _only_ on its
  matching resolver (`session-state.js:285`) and maps a resolver to `running`, so
  `turn_complete` arriving during a wait is discarded. The hook therefore sends
  `permission_resolved` / `question_answered` before `UserPromptSubmit`, `PostToolUse`,
  `PostToolUseFailure`, `Stop`, `StopFailure` and `SessionEnd` whenever the stored row has an
  open `pendingInteraction` — the same sites upstream `hooks/claude.js` uses. Without it a pane
  that ever hit an approval stays "busy" for the rest of the session (measured).
- **`Notification` is deliberately not forwarded.** The contract maps it to `running`
  (`session-contract.js:287`) and qwen's usual notification is the idle ping that arrives _after_
  `Stop`, which rewrote a finished turn back to busy with nothing left to clear it. Approvals and
  questions already arrive as `PermissionRequest` and as `ask_user_question`'s `PreToolUse`.
- **The bridge carries `lastUserPrompt` itself.** scout hides any hook-shaped row without a user
  prompt (`session-contract.js:393`), and `stateSource: "qwen-hooks"` _is_ hook-shaped by that
  test — the suffix — so a qwen row that never sets the field stays out of the picker and the
  status bar however fresh its writes are. Only scout's own transcript reader fills it
  (`pane-classifier.js:410`) and that reader is per-agent: it does not know qwen. Measured
  consequence: every qwen session started after the claude manager was uninstalled read
  `hidden`, while an old row stayed visible on fields that writer had left behind. Poll rows are
  exempt because `assistant-scout-poll` does not match the suffix — which is why `poll.js` can
  omit the field for openclaw and still show the pane.
- No registry entry is needed: `agentConfig()` synthesizes a config for any unknown id
  (label = the id, color `37`), so the picker and the `W|B|D` widget render qwen as-is.
  The one field the views require is `tmuxPane` (`picker/render.js`: a session without it is
  filtered out), which is why the hook exits when neither `$TMUX_PANE` nor the payload gives one.
- `install.sh [install|status|uninstall]` manages the 12 subscribed events in
  `$QWEN_HOME/settings.json`. It is byte-stable when already wired (this file lives in a
  versioned dotfiles repo, so a rewrite-for-nothing is phantom drift), keeps unrelated keys
  and any third-party hook on the same event, and writes _through_ the symlink rather than
  over it (`rename(2)` would replace the link and detach the file from git).
- `.tmux.conf` re-checks it on every parse, the same way it checks scout's own managers.

Why not the two obvious alternatives: `scripts/hooks/generic.js` dispatches per known agent id
and is ACK-only otherwise (measured: rc 0, nothing written), and `scripts/hooks/claude.js`
hardcodes `agentType: 'claude'` — patching either was rejected in favour of this bridge.

Two limits worth knowing: qwen loads hook config **at session start**, so installing this only
affects sessions started afterwards; and qwen also executes the Claude-shaped hooks that scout
installed into `~/.claude/settings.json`, so a qwen pane can show up a second time labelled
`claude` (`stateSource: "claude-hooks"`).

DSH TUI — **polled**, no hook and no plugin (`assistant-scout/poll.js`). It has no hook
mechanism, so the bridge reads what dsh already writes:

- **which session** — the app's deepest child holds `~/.dsh/sessions/<cwd>/<uuid>/session.lock`
  open; `lsof -p <all pane pids> -Fn` returns it (44 ms), and the directory name is the uuid.
  The whole tree is scanned, not only the process whose argv matched, because the descriptor can
  be held by an ancestor or inherited by a child.
- **which phase** — the transcript beside it is a real event log:
  `turn/start` without a matching `turn/end` means running, `turn/end
{reason:{kind:"completed"}}` means done. `session.v4.jsonl.zstd` is decompressed only when its
  mtime/size moved, and the conclusion is cached in `~/.tmux-scout/assistant-scout.poll.json`.
  Note that `session.lock`'s mtime is _not_ a heartbeat (two live instances shared one timestamp,
  78 min stale), so mtime alone is used only as a fallback when `zstd` is unavailable.
- **visible in the picker** — `session-contract.js:393` hides a hook-shaped snapshot until a real
  user prompt exists, so the record carries `lastUserPrompt` from a `user/message` with
  `data.source.kind == "user"` (not the `runtime-context` ones, which are injected) and
  `sessionTitle` from dsh's own `session/title` record. Measured: `validate: true`,
  `isVisibleInPicker: pane`, `stateConfidence 0.6`.
- **honesty markers** — `stateSource: "assistant-scout-poll"` and `stateEvidence:
"transcript: turn/open (34 records)"`. It never emits a WAIT phase: an approval prompt leaves no
  trace in dsh's files, so claiming one would be invention.

Lifecycle matches tmux-scout's watcher: started by `.tmux.conf` via `run-shell -b`, single
instance through `~/.tmux-scout/assistant-scout.pid` with a signal-0 liveness test, options
re-read every tick, exits when the tmux server is gone, and **the same switch stops both** —
`set -g @scout-watchdog off` ends the poll loop too (verified). `@assistant-scout-poll-interval`
(default 5 s) tunes only the poller. It stands down automatically if scout ever registers
`dsh-tui` or the pane model covers it. Commands:
`node assistant-scout/poll.js [--once|start|ensure|status|stop|--doctor]`.

Survival has two layers, and the second is proven: tmux-scout's own revive
(`watcher-revive.js`) only respawns `watcher.js` — its `spawn(process.execPath,
[watcherScript, 'start'])` is hardcoded and its `watcher-revive.<slot>.claim` namespace is
private — so the poll loop keeps its own watchdog-free cover:

- **A** — `.tmux.conf` starts `node poll.js start` on every server start / reload;
  `assistant-scout.pid` plus a signal-0 check keeps it single-instance.
- **B** — `status-right` runs `#(node #{SCOUT_BRIDGE_DIR}/poll.js ensure >/dev/null 2>&1)`:
  verified silent (0 bytes on stdout and stderr, so it cannot leak text into the bar),
  ~39 ms per refresh with a 60-second claim throttle (`assistant-scout.ensure`) so a live
  loop costs one pid read. Measured: killing the loop and touching nothing brought it back
  within ~12 s purely through the status line.

One limitation to know, measured rather than assumed: **tmux evaluates `#()` only while a
client is attached** (8 s with no client produced zero runs on a throwaway `-L` server), so B
covers "fresh while you are looking" and the moment you re-attach — not background liveness.
That is why the resident loop (A) is still the primary mechanism, and the same caveat applies
to tmux-continuum's auto-save, which is also status-driven.

OpenClaw — **screen-parsed footer** (`assistant-scout/poll.js`, same file as the DSH poll).
A bare `openclaw tui` gives the gateway nothing to bind a pane to — `openclaw tui` has no
pane-identity flag, so every bare launch shares the session key `agent:main:main` and the gateway
only tells clients apart by an internal `conn=` — but the TUI itself prints the state per pane:

```text
 gateway connected | idle
 agent main | session main | zhipu/glm-5.3-flash | deliver:off | tokens 22k/1.0m (2%)
```

The poll captures that pane, reads connection state, phase word, session key and model, and writes
a scout snapshot per pane (`openclaw:pane:%6`). An explicit `--session <key>` instead yields the
stable id `openclaw:<key>`, so the two identity schemes never fight over one file.

Two facts about that footer drove the parser. The first is that it **wraps**: `capture-pane` on a
live pane returns `connected | idle` on its own line with `gateway` left on the preceding one, so
the status is recognised by _line shape_ — the last bar-separated segment of a line in the
footer block, short and word-like. That rejects the identity line (its last segment,
`tokens 23k/1.0m (2%)`, carries a slash and parentheses) and the agent's prose, and only the last
four lines are considered at all.

The word table is annotated by provenance because only two values are provable in the bundle
(`idle`, `starting up` — `dist/tui-*.mjs` `setActivityStatus`): `thinking`, `working`,
`device approval`, `needs input`, `cancelled` are **candidates**, and anything unmatched invents no
phase. Two things make a miss survivable rather than fatal:

- **the token counter is a live progress signal.** `tokens 22k/1.0m` only advances while the model
  streams and prose cannot fake it, so an unmatched footer word plus a rising count writes
  `running` with that evidence named in the event details.
- **the gate reconciles against the row, not against a cache.** `updateSessionDirect` creates a
  missing row as `running` (`hook-adapter.js:188`) and `pane_state` never changes a phase
  (`session-state.js:293`), so an emit-only-on-change loop keyed on the poller's own belief froze
  two live rows on `running` while their footers read `idle` — 20 consecutive neutral ticks. The
  poller now reads the stored phase and emits a phase event whenever the reading disagrees, which
  self-heals within one tick (measured: `discovered` → `turn_complete (idle -> completed)` →
  neutral) and moved both stuck rows to `completed` on the next pass. A stored wait the footer no
  longer reports is resolved first, for the same reason.

The default interval is 5 s, not 10 s: a tick costs ~40 ms and the widget already redraws on
`status-interval` (5 s), so it only shortens how long a change takes to appear.

Calibrate the table further by watching a real turn and promoting or deleting rows deliberately.

Two deliberate choices: the record omits `lastHookEventName` (scout hides a snapshot carrying it
until a real user prompt is known, and plain `capture-pane` cannot tell an echoed user line from
assistant text), and `openclaw-gateway` / `dist/*.worker.js` are excluded by signature, since
tmux-scout's own scorer has no deny list and would match the id inside those basenames.

Live result on this host: `openclaw:pane:%6` and `:pane:%9` validate and render as `pane` in the
picker.

#### Why scout's install branch is scoped to `--opencode`

The auto-install line used to run a bare `setup.sh install`, and because
`status --quiet` exits 1 whenever _any_ registered manager is incomplete (here:
`Codex: not installed`, `Antigravity CLI: 0/5`), that branch fired on every reload and
re-installed hooks for agents that are not even installed — including Claude Code.
Qwen Code also executes the hooks it finds in `~/.claude/settings.json` (proven
2026-12-09: scout's claude hooks were writing this qwen session's scout record as
`stateSource: "claude-hooks"` from the qwen process, while our bridge wrote the same
session file as `qwen`), so the picker showed a **`claude` row for a qwen pane**. Fixed by
`setup.sh uninstall --claude` (the two user hooks in that file were preserved) and by
scoping the branch to the one agent scout supports here. Note that a running qwen caches
its hook config from process start, so the stale row only clears when that session restarts.

### tmux-scout status bar

`tmux-scout` shows a `W|B|D|I` counter in `status-right` summarizing all
tracked AI agent sessions. The letters are session counts, not raw statuses:

| Letter | Meaning                                             | Color                   |
| ------ | --------------------------------------------------- | ----------------------- |
| `W`    | waiting for your input (approval / question / plan) | `@thm_red` `#fb617e`    |
| `B`    | busy — agent is running a prompt or tool            | `@thm_orange` `#f89860` |
| `D`    | done — latest turn completed                        | `@thm_green` `#9ed06c`  |
| `I`    | idle — CLI is up, at its prompt, nothing running    | `@thm_blue` `#7aa5ff`   |

`I` is a real bucket (`status-bar.js:78`), not an invention of this config — without it a
session that is merely open contributes nothing, making "started and idle" indistinguishable
from "not there". Other tokens the plugin supports: `{A}` approval, `{Q}` question, `{P}` plan,
`{T}` total, `{J}` classifier warning.

Separators use `@thm_muted` `#7e8294`. Colors are defined via `set -gF` with
`#{@thm_*}` references, so they track the theme palette automatically.

The `I` (idle) placeholder is intentionally omitted: it is an internal
tmux-scout placeholder for process-only-discovered sessions that never reaches
the picker, so only `W`, `B`, and `D` are shown.

The segment is clickable (opens the picker) but has no underline hint; the
underline was disabled via `@scout-status-click-style off`. Open the full
picker with `prefix + O`.

### Window naming

Tabs are named automatically (`automatic-rename on` + custom
`automatic-rename-format`) and displayed as `index.name`:

- normal: `process:directory` (directory is the basename of the active pane's
  working directory, e.g. `zsh:monkey-tmux`)
- in `$HOME`: `process:~` (e.g. `zsh:~`)
- over SSH: `ssh` (the local working directory would be misleading)

Names refresh when the foreground process changes — after `cd`, the tab
updates when you run the next command. `set-titles-string` uses the same
format, so the terminal window title matches the tab.

## Assistant session restore (`assistant-resurrect/`)

tmux-resurrect restores layouts, not conversations: an assistant pane comes back
as a plain shell. `assistant-resurrect/` is a vendored replacement for
[timvw/tmux-assistant-resurrect](https://github.com/timvw/tmux-assistant-resurrect)
covering the four CLIs used here. Upstream is ~4.5k lines because it supports ten
assistants and installs `SessionStart`/`SessionEnd` hooks (or plugin files) into
each one; every assistant here already records its own session id somewhere, so
nothing is installed into any of them and no state is mirrored — the hooks only
read.

Two files, wired through the two hooks tmux-resurrect exposes:

| Script       | Hook                               | Job                                                       |
| ------------ | ---------------------------------- | --------------------------------------------------------- |
| `save.sh`    | `@resurrect-hook-post-save-all`    | map each pane to its assistant session, write the sidecar |
| `restore.sh` | `@resurrect-hook-post-restore-all` | type the recorded resume command into the matching pane   |

Sidecar: `<resurrect-dir>/assistant-resurrect.json` (mode 0600), log:
`assistant-resurrect.log` beside it — the log is how you find out why a pane came
back empty, since both hooks run unattended. `.tmux.conf` resolves the paths from
the `~/.tmux.conf` symlink target and sets both options _after_ TPM's init line, so
a leftover `tmux-assistant-resurrect` checkout cannot win the options by loading
later.

Every file in this directory is **0644**: the hook values are `bash "$path"`, `save.sh`
calls `python3 "$path"`, and `lib.sh` is sourced, so no caller needs the exec bit — and the
`.tmux.conf` guard therefore tests `-r` on `save.sh`/`restore.sh` rather than `-x`, which
would misreport an intact install that lost its mode bits (drvfs copy, zip unpack, strict
umask) as "not installed".

### What is restored, and how it is found

| Assistant           | Detected by (in the pane's process tree)           | Session id source                                                                                                        | Replayed as                       |
| ------------------- | -------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------ | --------------------------------- |
| Qwen Code           | `@qwen-code/qwen-code/` in argv                    | `$QWEN_HOME/sessions/<pid>.json` (`kind: tui`)                                                                           | `qwen <flags> --resume <id>`      |
| DSH TUI (`dsh-tui`) | `@deepseek-harness-tui/`, `profiles/dsh-tui/`      | the `~/.dsh/sessions/<cwd>/<uuid>/session.lock` this pane's process holds open (`lsof`); else `~/.dsh-tui/last-run.json` | `dsh-tui <flags> --resume [<id>]` |
| OpenCode            | `opencode-ai/`, argv basename                      | the `run=<id>` in `opencode.log` that booted with this pid; else the newest `session`/`session_v2` row for its cwd       | `opencode <flags> --session <id>` |
| OpenClaw            | `openclaw/openclaw.mjs`, **no** non-TUI subcommand | none needed — sessions live in the gateway                                                                               | the launch command itself         |

Detection walks the pane's process tree and matches the **package path** rather
than `pane_current_command`, because all four are Node programs and tmux reports
the interpreter: a Qwen pane shows `node`. The tree walk is BFS from `pane_pid`,
so a launcher that spawns rather than execs (`dsh-tui` → its app child) is still
covered, and the state file is looked up against _every_ pid in the pane because
the process that writes it is not always the one whose argv matched. Matching the
program token instead of any token is what keeps `rg qwen` from being read as a
session.

OpenClaw is matched by **excluding** non-interactive subcommands rather than
requiring `tui`, because `openclaw` with no arguments _is_ the TUI — that is how it
is normally started (verified: with a non-tty stdin it answers "OpenClaw TUI needs
an interactive TTY"). The same package directory also holds the long-lived gateway
and RPC commands, and some of those are destructive to replay (`reset`,
`uninstall`, `cron add`), so the first positional token is checked against the
interactive set (`tui`, `terminal`, `chat`, `resume`, `setup`, `onboard`,
`configure`) with value-taking global flags (`--profile`, `--container`,
`--log-level`) skipped along with their argument. Because OpenClaw keeps sessions
gateway-side, the conversation already outlives tmux — the pane only has to
reconnect.

DSH TUI is resolved **per process** rather than per workspace. Each instance keeps
its own `~/.dsh/sessions/<cwd>/<uuid>/session.lock` open while it runs, so the hooks
ask `lsof` for the paths the pane's processes hold open (`lsof -p <pids> -Fn`, one call
per pane) and take the uuid out of that path — exact even when two instances share one
directory (measured: two panes in `~/Documents` held `60fa01b3…` and `29b5649f…`), and it
follows a session switch inside the TUI because the lock moves with it. `ps` cannot answer
this at all (it has no descriptor output), which is why `lsof` is a dependency; nothing
reads `/proc`, so the same code path runs on macOS. Cost measured: 44 ms, and a whole
ten-pane save with two lsof and two python invocations finishes in 0.37 s.
`~/.dsh-tui/last-run.json` is only the fallback: it is a single global record stamped at
_launch_, so its `sessionId` is empty until a session exists — in that case the replay is a
bare `dsh-tui --resume` (`mode: bare` in the sidecar), meaning "the most recent session
here", and no value is ever borrowed from a neighbouring field.

OpenCode keeps no pid anywhere — not in its SQLite schema, not in a per-session file
(`/tmp/opencode` stays empty, `snapshot/` is content-addressed) — but its own log does the
job: each process writes under a per-process `run=<8hex>` field, starting with
`message="creating instance" directory=<cwd>` and continuing with `session.id=ses_…` on
every step it takes. So `opencode_session.py runs` pairs a pane with the run whose
`creating instance` timestamp sits closest to that pid's `ps -o lstart=` plus the measured
bootstrap lag (2.7 s, twice), restricted to runs in the same directory, and takes that
run's **last** session id — which is why a switch made inside the TUI is picked up too.
Measured on two instances in one directory: `run=889a90ae` → `ses_dc4dc4db…` and
`run=15806a9b` → `ses_dc4dc3da…`, where the old cwd query handed the same id to both.
Fallbacks: an instance that has not processed a message yet logs no `session.id`, and a
renamed log field breaks the match; either way it degrades to the newest row for that
directory, and the restore-side dedup keeps that from putting two panes on one session.

### Argument policy

`ps` hands over argv with its quoting already stripped, so the arity of an
unrecognised flag is a guess, and guessing wrong is not cosmetic: a dropped
flag's value can be re-read as a positional prompt and **re-submitted to the
model** on restore. So each tool keeps an explicit whitelist of flags plus the
subset of those that take a value (read off each `--help`), and everything else —
including the old `--resume`, `-p/--prompt`, `--message`, and `--token`/
`--password`/`--proxy` — is dropped along with a following value token. Positional
tokens are dropped for Qwen/OpenCode (they are prompt text) and kept for
DSH TUI/OpenClaw (they are a workspace target and a subcommand).

Configuration you actually want back — `--model`, `--approval-mode`, `-y`,
`--backend`, `--session <key>` — survives.

### Guards

- text is typed only into a pane whose foreground process is a shell, so a pane
  restored with `nvim`/`ssh` (see `@resurrect-processes`) is never interrupted;
- a pane that already runs the same tool is left alone — that is why a second
  manual restore is harmless;
- the **same conversation is never resumed twice**: once a pane has claimed a
  `(tool, session_id)` (or a bare `--resume` command), a later entry asking for the
  same one is skipped and stays a plain shell. Two panes on one session would both
  write to it, and the second is never what was wanted — this covers the case where a
  selector-less lookup hands the same newest row to every pane in a directory. Entries
  with no selector at all (`mode: none`, i.e. OpenClaw) are exempt, since several panes
  attaching one gateway session is that tool's intended behaviour;
- any entry whose command or cwd contains a control character (tab included) is
  skipped: `send-keys` delivers those bytes as keystrokes, where no quoting stops
  a CR or `^C` from reaching the line editor;
- if the recorded pane is gone, the entry falls back to the _single_ shell pane in
  the same directory, and refuses when two panes qualify;
- the pane is **moved into the recorded directory** before the command is typed.
  tmux-resurrect's reuse branch (its `restore.sh:185`, taken unless the server holds exactly
  **one** pane when continuum's delayed restore lands) never applies the saved `-c`, so a
  resumed assistant would otherwise open wherever the pane happened to start — and the next
  save would record that directory as the pane's own. Skipped when the pane is already there,
  when the recorded directory no longer exists (creating it would invent a project), and when
  it contains a control character;
- state roots (`QWEN_HOME`, `XDG_DATA_HOME`) are read from the pane process environment
  (`ps -p … -o environ=`, then BSD `ps eww`), not the hook's own, because a tmux hook
  inherits the server environment and an override exported from a profile would be
  invisible there;
- multi-field records are parsed **one value per line** (`tr '\t' '\n'` +
  `mapfile`, or jq's comma-separated field list), never with `read` on tab output:
  tab counts as IFS whitespace, so bash collapses a run of tabs into one delimiter
  and an empty field shifts every later field left. That is how a dsh-tui record
  whose `sessionId` was still empty produced `dsh-tui --resume dsh` — the backend id
  landed in the session slot. `mapfile` keeps empty lines, so positions hold.

### Options

| Option             | Default | Meaning                                              |
| ------------------ | ------- | ---------------------------------------------------- |
| `@ar-launch-delay` | `1.5`   | seconds before the first `send-keys` (rc files load) |
| `@ar-stagger`      | `0.5`   | seconds between consecutive panes                    |

Both delays accept numbers only; anything else falls back to the default, since
`sleep abc` inside resurrect's restore path would print an error into the spinner.

### Limits worth knowing

- **No running state**: the conversation comes back, an in-flight tool call does
  not. That is a property of restarting a process, not of these hooks.
- **DSH TUI resolves per process** through the lock file it holds, so two instances in
  one directory each get their own session. If a build ever stops holding
  `session.lock` open, that pane falls back to the single global `last-run.json`
  record, and a pane whose record was overwritten by a later launch stays a plain
  shell rather than guessing; when the record exists but its `sessionId` is still
  empty, the replay is a bare `--resume` (the workspace's most recent session, which is
  what dsh-tui's own `--resume`/`-c` means).
- **OpenCode binds per process through its log**, so two sessions in one directory come
  back as two sessions. Two conditions can defeat that: an instance that has not
  processed a message yet writes no `session.id`, and the `run=` / `creating instance` /
  `session.id=` field names are internal to OpenCode. Either case falls back to "newest row
  for that directory", and the restore-side dedup stops that from putting two panes on one
  conversation. An explicit `--session` in argv always wins.
- **`lsof` and `jq` are load-bearing.** Without lsof the dsh-tui lock scan is silent and
  only the `last-run.json` record resolves; the pairing itself is not platform-specific —
  nothing in these hooks reads `/proc`, so Linux, WSL and macOS take the same path.
- **`timeout` / `gtimeout` are optional on purpose.** The OpenCode database read is bounded
  by whichever of them exists (`timeout` → Homebrew's `gtimeout` → none, following the same
  ladder as `scripts/lib/retry.sh`); with neither, that one call simply runs unbounded, so
  the hooks need no extra dependency and nothing in `checkhealth.sh` demands it either — the
  spec model probes a single binary name and cannot express an "either/or".
- **OpenClaw panes share one gateway context** by design: with no `--session` in argv
  every pane reconnects to the default key, and there is no per-process record to bind
  (sessions list without a pid, and the gateway log records a `conn=` id with no session
  key). Switches made inside the TUI are therefore not tracked — the history itself is
  safe in the gateway.
- Claude Code, Codex, Cursor, Copilot, Pi, Grok and Kiro are **not** supported here
  (upstream covers them, at the cost of installing hooks into each).

### Checking it

There is no test suite: run `prefix + Ctrl-s` (or wait for a continuum save) and read
`<resurrect-dir>/assistant-resurrect.log` — it lists every assistant pane found, the
session id resolved, the source of that id (`pid=`, `argv`, `cwd`, `bare`, `gateway`) and
the exact command that will be typed, then `restore.sh` appends what it did under a
`--- restore ---` marker. A pane that came back as a plain shell is explained there.

The directory lines in that section are the action records of the `cd` guard described in
Guards: `cd <dir> (pane was in <where>)` when it moved the pane, `recorded dir is gone — …` when
the recorded directory no longer exists and nothing was typed. They matter because
tmux-resurrect can leave a pane in the wrong place for two separate reasons — it asked for a
directory that could not be used (tmux never errors: a deleted path yields `$HOME`, an empty one
the server cwd), or it **reused** a pane that already exists and never applied a directory at all
(its `restore.sh:185`, taken unless the server holds exactly one pane when continuum's delayed
restore lands). The second case is the one that persists: the surviving directory is recorded as
the pane's own by the next save, so one bad boot keeps producing wrong restores for days.

When exercising this by hand, never run a bare `tmux kill-server` (or any other
destructive tmux command) while the work targets a private server: the assistant
session itself lives on the default socket, so the command destroys the very session
it was written for. Scope every such call with `-L <socket>`.

### Removing the old plugin

Dropping the `@plugin` line stops TPM from loading it, but TPM does not delete an
already-cloned checkout, and the old plugin also left hooks in the assistants it
installed into. To clean up:

```bash
rm -rf ~/.tmux/plugins/tmux-assistant-resurrect      # or: prefix + alt + u in TPM
# plus, if you ever used it: the SessionStart/SessionEnd entries it wrote into
# ~/.claude/settings.json, ~/.cursor/hooks.json and ~/.config/opencode/plugins/
```

Leaving the directory in place is harmless for the hooks: `.tmux.conf` sets
`@resurrect-hook-post-*` after TPM's init line, so the vendored scripts win.

## `scripts/` (shared framework)

The `scripts/` directory is a [git subtree](https://git-scm.com/docs/git-subtree)
of [monkey-scripts](https://github.com/QMonkey/monkey-scripts) — the shared
install/checkhealth framework that this repo's `install.sh` and
`checkhealth.sh` are built on. Do not edit it here; update it from upstream:

```bash
# first-time fetch (cloned without the subtree):
git subtree add -P scripts https://github.com/QMonkey/monkey-scripts.git master
# later updates:
git subtree pull -P scripts --squash https://github.com/QMonkey/monkey-scripts.git master
```

The one-click installer works without a subtree: on the `curl | bash` path it
clones _this_ repo straight into the install directory (`~/Documents/monkey-tmux`)
and runs the `install.sh` from that clone, so the installer and the `scripts/`
it loads always come from the same revision. If that directory already exists
but is not a git clone, the installer refuses to touch it and tells you so.
A regular `git clone` of this repo already contains `scripts/` — there is
nothing extra to clone or pull; updates arrive through a plain `git pull`.
Only a checkout from before the subtree commit lacks `scripts/`: `git pull`
(or re-running `install.sh`, which pulls that checkout in place) fixes it.

## Auto-start tmux on shell login

> **Warning:** Do NOT set tmux as your login shell (e.g. `chsh -s $(which tmux)`).
> `login`/`getty` invokes the login shell before `$TERM` is configured, so tmux
> aborts with `missing or unsuitable terminal: tty1` and the terminal becomes
> unusable. Keep `/bin/bash` as your shell and auto-start via `.bashrc` instead.
> Auto-starting via `.bashrc` works fine on TTY/kmscon too, because `$TERM` is
> already set by the time the shell runs.
>
> **Recovery:** Leave the `root` account untouched (default shell, no auto-start
> script). If a user's shell/rc ever breaks, you can still log in as `root` or
> drop to single-user mode to fix it.

The installer writes this block into your login profile (`~/.zprofile` for zsh,
`~/.bash_profile`/`~/.profile` plus `~/.bashrc` for bash) under a marker line,
guarded against duplicates; to add it by hand, put it in the same file:

- `-z "$TMUX"` — only run when not already inside tmux, preventing nested
  sessions.
- `[[ $- == *i* ]]` — only run in interactive shells, so `scp`/`rsync`/`ssh`
  remote commands don't spawn tmux.
- `command -v tmux` — skip silently when tmux isn't installed.
- `new-session -d` — claims `main` **without** attaching, so its exit code is the
  answer to "did I just create it?" and a lost race can't kill the terminal.
- `tmux has-session … && exec tmux …` — the attach **replaces** the login shell, so the
  terminal's own process is the tmux client: detach, `tmux kill-server`, or closing the
  last pane all end it, and the terminal applies its child-exited policy (usually closing
  the tab). A plain `tmux … && exit` does not: the client returns **1** when its server dies
  (measured), so every `kill-server` would leave the pre-tmux login shell at a prompt — which
  then has to be exited by hand and can run the block again, starting a second server and a
  second restore. The `has-session` probe keeps the failure mode the other way round: when
  tmux cannot be reached at all, `exec` never happens and you keep the shell you were in,
  with its error on screen.

**Shared session (recommended, what the installer writes)**:

```bash
if [[ -z "${TMUX:-}" ]] && [[ $- == *i* ]] && command -v tmux >/dev/null; then
    tmux new-session -d -s main 2>/dev/null || tmux new-window -t main 2>/dev/null
    tmux has-session -t main 2>/dev/null && exec tmux new-session -A -s main
fi
```

The first terminal claims `main` (which then runs the continuum auto-restore in
the background) and uses the window it ships with; every later terminal adds one
window of its own. `new-session -A` is the only attach step, so it either joins
the existing session or creates it — no branch can fail with `duplicate session`.

Two consequences worth knowing before you change this:

- All terminals share `main`'s single current-window pointer (tmux has no
  per-client current window), so switching windows in one moves the others. The
  previous revision avoided that with grouped alias sessions created by
  `new-session -t main`, which is also where names like `main-1 (group main)`
  came from; those are gone now, and so is that independence.
- Continuum's restore and this block both act on `main` within the first second
  of a cold start, and the order is not controllable: the restore fires after
  `sleep 1` while a 15-plugin `~/.tmux.conf` takes ~1.1 s to parse. Whichever
  wins, the block above lands you inside a session. If you need the first
  terminal to always get the restored windows instead of an extra one, set
  `@continuum-restore 'off'` and restore manually with `prefix + Ctrl-r`.

**Independent sessions**:

```bash
if [[ -z "$TMUX" ]] && [[ $- == *i* ]] && command -v tmux >/dev/null; then
    if ! tmux has-session -t main 2>/dev/null; then
        exec tmux new-session -s main
    else
        exec tmux new-session
    fi
fi
```

First terminal restores, rest get independent sessions with default
names (0, 1, 2…). Requires `@continuum-restore 'on'` in `.tmux.conf`.

For a desktop-only setup (skip TTY):

```bash
if [[ -z "$TMUX" ]] && [[ $- == *i* ]] && [[ -n "${DISPLAY}${WAYLAND_DISPLAY}" ]] && command -v tmux >/dev/null; then
    # use shared session or independent sessions logic above
fi
```

## Theme

Custom hand-written theme using the **Sonokai andromeda** palette. Colors are
defined once as `@thm_*` variables and referenced throughout the status bar
and UI styles.

```tmux
# .tmux.conf — color palette (truecolor hex, Sonokai andromeda)
set -g @thm_bg        '#2b2d3a'  # bg0 — main / pane background
set -g @thm_status_bg '#393e53'  # bg3 — status bar background (StatusLine)
set -g @thm_fg        '#e1e3e4'  # fg — foreground text
set -g @thm_muted     '#7e8294'  # grey — inactive tab
set -g @thm_gray      '#363a4e'  # bg2 — message background
set -g @thm_blue      '#7aa5ff'  # session (custom accent)
set -g @thm_cyan      '#6dcae8'  # blue — mode / active tab / hostname
set -g @thm_soft      '#e1e3e4'  # fg — light text on dark blocks
set -g @thm_coal      '#333648'  # bg1 — time + date block
set -g @thm_slate     '#3f445b'  # bg4 — battery block
set -g @thm_green     '#9ed06c'  # green — done / activity
set -g @thm_orange    '#f89860'  # orange — attention
set -g @thm_red       '#fb617e'  # red — bell / reject
set -g @thm_purple    '#bb97ee'  # purple — free
```

Status sections map to these colors:

| Section                      | Color                         |
| ---------------------------- | ----------------------------- |
| status bar background        | `@thm_status_bg`              |
| mode / active-tab / hostname | `@thm_cyan`                   |
| session                      | `@thm_blue`                   |
| inactive tab                 | `@thm_muted`                  |
| time + date                  | `@thm_coal`                   |
| battery                      | `@thm_slate`                  |
| free / attention             | `@thm_orange` / `@thm_purple` |
| bell / reject                | `@thm_red`                    |

The battery block is shown only when a real battery is present. On Linux it
checks `/sys/class/power_supply/*/type` for a `Battery` entry (a bare dir check
isn't enough — desktops have `Mains`/`USB` supplies); on macOS it requires
`pmset -g batt` to report `present: true` (so desktop Macs never show a bogus
`BAT:0%`). Other platforms let the plugin try. The gate is the `@battery_enabled`
option set via `if-shell` in `.tmux.conf`.

The palette is truecolor hex by default; on a bare Linux TTY
(`TERM=linux`) it falls back to the fixed 16-color VGA palette via the `%if`
block in `.tmux.conf`. Block-style separators only — no powerline glyphs,
works in any terminal.

To change the theme, edit the `@thm_*` values in `.tmux.conf`.

## Keyboard shortcuts

Prefix is `Ctrl+a`. Use `Ctrl+a` `Ctrl+a` to send literal Ctrl+a to the shell.

### Session

| Key            | Action                        |
| -------------- | ----------------------------- |
| `prefix + C-s` | Save session                  |
| `prefix + C-r` | Restore session               |
| `prefix + g`   | Switch to session (prompt)    |
| `prefix + s`   | Choose session from list      |
| `prefix + S`   | Switch to last session        |
| `prefix + (`   | Previous session              |
| `prefix + )`   | Next session                  |
| `prefix + C`   | Create session by name        |
| `prefix + X`   | Kill current session          |
| `prefix + @`   | Promote pane to new session   |
| `prefix + C-@` | Promote window to new session |
| `prefix + t`   | Join pane into current window |
| `prefix + $`   | Rename session                |

`C-@` is how tmux lists `Ctrl+Space` — sessionist's default promote-window
key.

### Window (tab)

| Key                  | Action                  |
| -------------------- | ----------------------- |
| `prefix + c`         | Create window           |
| `prefix + w`         | Choose window from list |
| `prefix + f`         | Find window             |
| `prefix + 1~9`       | Switch to window 1-9    |
| `prefix + n` / `C-n` | Next window             |
| `prefix + p` / `C-p` | Previous window         |
| `prefix + a`         | Last window             |
| `prefix + Tab`       | Last window             |
| `prefix + ,`         | Rename window           |
| `prefix + &`         | Kill window             |
| `prefix + <`         | Move window left        |
| `prefix + >`         | Move window right       |

### Pane (split)

| Key                  | Action                           |
| -------------------- | -------------------------------- |
| `prefix + \|`        | Split vertically                 |
| `prefix + \`         | Split vertically (full width)    |
| `prefix + -`         | Split horizontally               |
| `prefix + _`         | Split horizontally (full height) |
| `prefix + h` / `C-h` | Left pane                        |
| `prefix + j` / `C-j` | Down pane                        |
| `prefix + k` / `C-k` | Up pane                          |
| `prefix + l` / `C-l` | Right pane                       |
| `prefix + ;`         | Last pane                        |
| `prefix + o`         | Next pane                        |
| `prefix + x`         | Kill pane                        |
| `prefix + z`         | Toggle zoom                      |
| `prefix + {` / `}`   | Swap pane position               |
| `prefix + E`         | Toggle synchronize-panes         |
| `prefix + q`         | Display pane numbers             |
| `prefix + H/J/K/L`   | Resize pane 5 cells              |
| `prefix + !`         | Move pane to new window          |
| `prefix + m`         | Mark pane                        |

### Copy mode (vi-style)

Enter with `prefix + [`.

| Key           | Action                                        |
| ------------- | --------------------------------------------- |
| `h/j/k/l`     | Cursor movement                               |
| `w/b`         | Next/previous word                            |
| `H`           | Start of line                                 |
| `L`           | End of line                                   |
| `0`           | Start of line (alt)                           |
| `^`           | Back to indentation                           |
| `$`           | End of line (alt)                             |
| `g` / `G`     | Top/bottom of buffer                          |
| `C-f` / `C-b` | Page down/up                                  |
| `C-d` / `C-u` | Half page down/up                             |
| `J` / `K`     | Scroll down/up                                |
| `v`           | Begin selection (character)                   |
| `V`           | Select line                                   |
| `C-v`         | Rectangle selection (begin)                   |
| `y`           | Copy to clipboard                             |
| `Y`           | Put: copy selection, then paste into the pane |
| `M-y`         | Yank and put (copy + paste)                   |
| `Esc` / `q`   | Cancel/exit                                   |
| `/` / `?`     | Search forward/backward (regex)               |
| `n` / `N`     | Next/previous match                           |
| `*` / `#`     | Search forward/backward for word under cursor |
| `f` / `F`     | Jump forward/backward                         |
| `t` / `T`     | Jump to forward/backward                      |
| `{` / `}`     | Previous/next paragraph                       |
| `%`           | Matching bracket                              |
| `o`           | Open selection with system handler            |
| `C-o`         | Open selection in \$EDITOR                    |

### Search (native regex)

tmux >= 3.1 has built-in regex search — `tmux-copycat` is no longer needed.

| Key          | Action                                             |
| ------------ | -------------------------------------------------- |
| `prefix + /` | Enter copy mode and start a regex search (forward) |
| `/` / `?`    | Search forward/backward (inside copy mode)         |
| `n` / `N`    | Next/previous match                                |
| `*` / `#`    | Search for word under cursor                       |

`prefix + /` is bound to `copy-mode` + `search-forward` in `.tmux.conf`,
replacing `tmux-copycat`'s `prefix + /`.

### Logging

| Key            | Action                |
| -------------- | --------------------- |
| `prefix + P`   | Toggle logging        |
| `prefix + M-p` | Save visible text     |
| `prefix + M-P` | Save complete history |
| `prefix + M-c` | Clear pane history    |

### TPM (plugin manager)

| Key            | Action                   |
| -------------- | ------------------------ |
| `prefix + I`   | Install plugins          |
| `prefix + U`   | Update plugins           |
| `prefix + M-u` | Uninstall unused plugins |

### Fingers (hint-based copy / jump)

`tmux-fingers` highlights matches (words, paths, hashes, etc.) with letter
hints; press the hint letters to act on a match.

| Key                 | Action                                                |
| ------------------- | ----------------------------------------------------- |
| `prefix + F`        | Hint mode: select a match to copy it to the clipboard |
| `prefix + T`        | Jump mode: select a match to move the cursor to it    |
| `TAB`               | Toggle multi mode (select multiple matches)           |
| `q` / `Esc` / `C-c` | Exit fingers mode                                     |

`prefix + T` (jump mode) is bound to `T` — not the upstream default `J` — to
keep `prefix + J` free for pain-control's resize-down and `prefix + t` for
sessionist's join-pane.

The plugin ships no prebuilt binary for every platform: TPM clones it, and
the first run inside tmux (right after `prefix + I`) walks through a wizard
that builds the binary. Until that build finishes, the keys above are not
bound at all — `checkhealth.sh` reports the missing binary as an advisory
item, never as a failure.

### Extrakto (fuzzy completion from scrollback)

`prefix + G` opens an fzf popup with text grabbed from the current window
(`@extrakto_grab_area` default `window full` = all panes of the window, full
scrollback). Type to narrow the list, then act on the highlighted match:
`TAB` inserts it into the active pane, `Enter` copies it to the clipboard.

The letters in the popup header (`i c o e f g h`) are the format tokens of
`@extrakto_fzf_header`, not keys: each token says which action to show and is
rendered as `<key>=<action>` from the matching `@extrakto_*_key` option
(`ctrl-` is printed as `^`), so the default header reads
`tab=insert, enter=copy, ^o=open, ^e=edit, ^f=filter, ^g=grab, ^l=help` — the
filter and grab entries additionally show their current mode.
The key defaults:

| Key          | Action                                            |
| ------------ | ------------------------------------------------- |
| `prefix + G` | Open the popup with the grabbed text              |
| `TAB`        | Insert the selection into the active pane         |
| `Enter`      | Copy the selection to the clipboard               |
| `ctrl-o`     | Open the selection with the OS open command       |
| `ctrl-e`     | Open the selection in `$EDITOR`                   |
| `ctrl-f`     | Cycle filter mode (word / all / line)             |
| `ctrl-g`     | Cycle grab area (recent / full / window variants) |
| `ctrl-l`     | Help                                              |
| `ctrl-t`     | Cycle clipboard mode (bg / buffer)                |

`shift-TAB` selects multiple entries. `ctrl-t` is the one action the default
header does not show — its token is `m`, add it to `@extrakto_fzf_header` to
see it.

Bound to `G` instead of upstream's default `Tab`, which would clash with
`prefix + Tab` (last-window).

### URL picker (tmux-fzf-url)

| Key          | Action                                            |
| ------------ | ------------------------------------------------- |
| `prefix + u` | fzf over URLs in the pane; Enter opens them       |
| `ctrl-y`     | In the picker, copy the selected URL to clipboard |

On first use the plugin downloads and installs its `xre` helper (`curl` is
required once); the URL list is then extracted with it.

### Other

| Key          | Action                                             |
| ------------ | -------------------------------------------------- |
| `prefix + Q` | One-key quit: detach current client (server stays) |
| `prefix + Z` | fzf launcher menu (items listed below)             |
| `prefix + O` | tmux-scout AI agent session picker (fzf)           |
| `prefix + =` | Clipboard buffer history                           |
| `prefix + R` | Reload config                                      |
| `prefix + ?` | List keybindings                                   |
| `prefix + :` | Command prompt (tmux commands)                     |
| `prefix + y` | Copy command line to clipboard                     |
| `prefix + Y` | Copy pane CWD to clipboard                         |
| `prefix + d` | Detach client                                      |
| `prefix + D` | Choose client to detach                            |

`prefix + Z` is `tmux-fzf`'s launcher key (`TMUX_FZF_LAUNCH_KEY Z` in
`.tmux.conf`). With the plugin defaults its menu lists: session, window,
pane, command, keybinding, clipboard, process — plus copy-mode, which is
dropped unless the active pane is in copy mode — and `[cancel]`.
`TMUX_FZF_ORDER` (a `set-environment -g` variable) reorders or disables
entries.

### Command prompt key bindings

The `prefix + :` prompt (a single-line command editor) uses **emacs** keys
(`status-keys emacs`); copy mode uses **vi** keys (`mode-keys vi`).

| Key           | Action                               |
| ------------- | ------------------------------------ |
| `Up` / `Down` | Previous / next command from history |
| `C-a` / `C-e` | Start / end of line                  |
| `C-k`         | Delete to end of line                |
| `C-u`         | Delete entire line                   |
| `M-f` / `M-b` | Forward / backward one word          |
| `Tab`         | Completion                           |
| `C-y`         | Insert top paste buffer              |
| `Esc`         | Cancel                               |

## Configuration

Edit `~/.tmux.conf`. After changes, reload with `prefix + R`.

### Disable auto-start

Delete the auto-start block the installer wrote: it is the block under the
marker line `# [tail] monkey-tmux auto-start` in your login profile
(`~/.zprofile` for zsh, `~/.bash_profile`/`~/.profile` plus `~/.bashrc` for
bash). Remove the block and its marker line — new shells then start without
tmux. `tmux-continuum` is a separate concern: it auto-restores the session
inside tmux, and disabling it does not stop the shell from exec'ing into tmux.

## Troubleshooting

### WSL: `'... clip.exe' returned 2` / `run-detectors` errors

On WSL2 several plugins shell out to Windows binaries: `tmux-yank` pipes yanks
to `clip.exe`, `extrakto` copies via `tmux show-buffer|clip.exe`, and
`tmux-fzf-url` opens URLs via `explorer.exe`. All of these rely on WSL
interop: the kernel's `binfmt_misc` `WSLInterop` entry matches PE executables
(magic `MZ`) and delegates them to `/init`, which forwards execution to the
Windows host.

When that entry goes stale (typically after a WSL kernel or `/init` update),
every `.exe` fails with `run-detectors: unable to find an interpreter` and
exit code 2, surfacing in tmux as e.g. `'tmux show-buffer|clip.exe' returned 2`.

Fix (no WSL restart needed) — re-register the binfmt entry against the
current kernel:

```sh
sudo sh -c 'echo -1 > /proc/sys/fs/binfmt_misc/WSLInterop && echo ":WSLInterop:M::MZ::/init:PF" > /proc/sys/fs/binfmt_misc/register'
cmd.exe /c "echo ok"   # verify
```

WSL re-registers the entry on every VM boot, so this does not need to be
redone after `wsl --shutdown` or a reboot. If the error reappears on every
boot, the kernel and `/init` are persistently out of sync — run `wsl --update`
on the Windows side.

### WSL: `tmux-fzf-url` reports `'... returned 1'` but the URL opens

This is harmless noise: with interop fixed, `explorer.exe` actually runs and
opens the URL, but it notoriously exits with code 1 even on success (it
delegates to the running instance). The plugin passes that exit code through.
No action needed; to silence it, wrap the opener so exit codes `0`/`1` are
treated as success and point `@fzf-url-open` at the wrapper.
