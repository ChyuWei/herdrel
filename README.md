# herdrel

[![License: GPL-3.0-or-later](https://img.shields.io/badge/license-GPL--3.0--or--later-blue.svg)](LICENSE)

**A native Emacs frontend for [Herdr Core](https://github.com/herdrdev/herdr-core).**

Run coding agents and shell commands in persistent terminals from Emacs.

Herdr Core (`hc`) keeps those terminals running even after you quit Emacs.
Agents can use `hc` to start other agents, delegate tasks, and get results back.

With Herdrel, you can follow agents and their sub-agents in one Emacs buffer,
jump to a terminal that needs your input, and take over at any time.
Send the active region to an agent or review its changes in `diff-mode`.

![Herdrel groups four live terminals by workspace above search.js, with Pi's suggested fix on the right](docs/showcase/agent-workspace.jpg)

*In Orbit Web, one Pi session suggests a fix for a search bug while another works on regression tests.*

## Features

- **Agent dashboard** — Group sessions by priority or workspace, fold sub-agents, and jump to the next agent waiting for input.
- **Persistent sessions** — Close a buffer or quit Emacs, then reattach to the same running terminal later.
- **Code and prompts** — Send a region with its file name and line numbers, draft a prompt in a Compose buffer, and review changes in `diff-mode`.
- **Remote work** — Start terminals on remote machines, upload files, and edit remote files through TRAMP.
- **Emacs integration** — Switch sessions with `completing-read`, filter by project, and follow agent activity in the mode line or through desktop notifications.

## Technical Highlights

- **Session ownership** — Herdr Core owns PTYs and processes. Herdrel maps terminals to Emacs buffers and respects `display-buffer-alist` for window placement.
- **Multiplexed transport** — One long-lived `hc connect` pipe carries JSON-RPC on channel 0, with separate channels for events and terminal streams.
- **Native JSON-RPC** — Herdrel subclasses Emacs's built-in `jsonrpc-connection` in Emacs Lisp to work with Core's binary framing.
- **Flow control** — Herdrel drains terminal output in bounded FIFO batches, yields to the Emacs event loop, and returns `CREDIT` only after the renderer consumes the bytes.
- **Terminal rendering** — [Ghostel](https://github.com/dakra/ghostel) renders each buffer with `libghostty-vt` without a local subprocess per terminal. When supported by Core, Herdrel sends terminal-generated replies separately from keystrokes using `AUTOMATIC_INPUT`.
- **Agent status** — Herdrel tracks OSC 7501 status reports and turn counters from Core without parsing terminal text.

## Requirements

- **GNU Emacs 28.1+** built with `--with-modules` (Emacs 30+ recommended for built-in `use-package :vc` and native C JSON).
- **`hc`** (Herdr Core, tested on `0.1.23+`).
- **Ghostel 0.65.0+** with its matching native module. For MELPA snapshots, use a build with the keyword-based Bridged Terminal API.

## Installation

Follow the [Herdr Core installation instructions](https://github.com/herdrdev/herdr-core#install)
for your platform, then run `hc --version` in a shell to verify the installation.
The Herdr desktop app is optional.

On Emacs 30+, use this minimal `use-package` setup for [Ghostel](https://github.com/dakra/ghostel) and Herdrel.
For all options, defaults, and examples, see [Configuration & Optional Features](#configuration--optional-features).

```elisp
(use-package ghostel
  :ensure t)

(use-package herdrel
  :vc (:url "https://github.com/ChyuWei/herdrel.git" :rev :newest)
  :after ghostel
  :bind-keymap ("C-c h" . herdrel-command-map))
```

If upgrading from an older Ghostel, update the package and restart Emacs.
Run `M-x ghostel-download-module` if the native module is missing or outdated.

The examples below use `C-c h`. You can change the prefix or omit `:bind-keymap`
and use `M-x herdrel-menu` instead.

**Start a terminal** with `M-x herdrel-run`. Choose a working directory, enter
a command such as `codex` (or leave it blank for a shell), and optionally pick a group.
Herdrel connects to Core automatically.

**Already using Herdr Core or the Herdr app?** Run `M-x herdrel-list` and press
`RET` on a terminal to attach. Herdrel can only attach to terminals managed by
Core. Use `M-x herdrel-agents` for the agent overview.

## Lifecycle & Design

| Action | Effect |
| --- | --- |
| Delete Emacs window (`C-x 0`) | Hides the view; attach stream stays open |
| Kill terminal buffer (`C-x k`) | Detaches (`CLOSE`) silently; Core terminal keeps running |
| `M-x herdrel-kill` | Explicitly terminates the Core program (with confirmation) |
| Exit the shell or top-level program | Keeps the final output in a read-only buffer by default |
| Quit Emacs | Disconnects cleanly; all Core programs keep running |

To close the buffer on a successful exit, use
`(setq herdrel-kill-buffer-on-exit 'success)`. In Bash and Zsh, `exit`
without an argument or `C-d` can inherit the last command's nonzero exit
status. To close the buffer regardless of exit status, use
`(setq herdrel-kill-buffer-on-exit t)`. Exiting an agent started inside a
shell leaves the buffer open until the shell itself exits.

- **No `tab-bar` dependency** — Logical groups are stored in Core's `herdrel` document (never modifying Herdr App's private `herdr-app` document or `herdr.space`/`herdr.tab` labels; Herdr App's public `where` label is read read-only to display workspace names). Window layout stays 100% under Emacs's native windows and `display-buffer-alist`.
- **Status from Core only** — Agent status (`blocked`, `error`, `working`, `done`, `idle`) comes exclusively from Core's OSC 7501 reports and turn counter; `herdrel` never scrapes terminal text.

## Usage Examples

### 1. Discover everything with built-in `transient` menus

- Run **`M-x herdrel-menu`** (or **`C-c h ?`**) for the top-level command hub.
- Inside `*herdrel-agents*` or `*herdrel-machines*`, press **`?`** (or **`g?`** / **`H`** in Evil) to open a contextual keybinding menu.

### 2. Monitor and jump between agents

```text
C-c h A   -> herdrel-agents          Open unified overview (agents only by default)
C-c h l   -> herdrel-list            Open unified overview (all terminals & CLI shells)
C-c h s   -> herdrel-switch          Pick a terminal (grouped & annotated for Vertico/Marginalia)
C-c h a   -> herdrel-next-attention  Jump to next blocked/error or unread-done agent
```

Inside **`*herdrel-agents*`** (unified overview shared by `herdrel-agents` and `herdrel-list`):
- **`s`** toggles between **Priority** (`Pinned` → `Needs you` → `Done` → `Working` → `Idle`, plus `Finished` when shown) and **By Workspace** (read-only `where` space label / CWD basename).
- Sections and sub-agent trees start expanded. **`TAB`** toggles the section or tree at point. Blocked helpers raise their parent’s priority and force the tree open.
- **`a`** toggles between agents-only and all terminals (including terminal addresses); **`f`** toggles finished terminals; **`G`** (`gG` in Evil) filters by logical group; **`m`** assigns a logical group.
- **`RET`** opens/attaches (auto-dismissing any popup child-frame); **`o`** observes read-only (never steals size from Herdr App); **`p`** pins (`herdr.pinned`); **`u`** marks unread (`herdr.seen`).
- **`n`** starts a new terminal; **`t`** starts one from `hc` templates (`templates.list`); **`S`** sends text; **`d`** shows `git diff`; **`F`** opens a file; **`q`** closes the window or popup frame.

### 3. Draft prompts and send code from any buffer

- Select a code region in any source buffer and run **`M-x herdrel-send-region`** (`C-c h w`) to send the snippet with relative path, line range (`L12-L34`), and Markdown code fence (use `C-u` to prepend an instruction).
- Run **`M-x herdrel-compose`** (`C-c h C`) to open a dedicated compose buffer (pre-filled if a region is active). Write freely with full Emacs editing, then press **`C-c C-c`** to send or **`C-c C-k`** to cancel.

![Herdrel Compose prefilled with the selected lines of search.js, the file name, and the line range](docs/showcase/compose-region.jpg)

*Select a function, open Compose, and add your question below the code before sending it to Pi.*

### 4. Work per project (`project.el`)

Inside any Git repository or worktree:
- **`M-x herdrel-project-run`** (`C-c h J`) launches a terminal at `project-root` and tags it with the project group.
- **`M-x herdrel-project-run-agent`** (`C-c h K`) starts `herdrel-agent-command` (default `opencode`) in the project root; `C-u` prompts for the command instead.
- **`M-x herdrel-project-switch`** (`C-c h j`) switches only among terminals in the current project.
- **`M-x herdrel-project-list`** (`C-c h L`) opens `*herdrel-agents*` (all terminals) filtered to the current project group.

### 5. Remote machines, files & uploads

- **`M-x herdrel-machines`** (`C-c h m`) lists remote Core machines (`a` add, `c` connect, `r` rename, `D` forget, `n` run terminal on machine).
- **`C-u M-x herdrel-run`** (`C-u C-c h r`) starts a terminal on a chosen remote machine.
- **`M-x herdrel-diff`** (`C-c h d`) runs `git diff` via Core `machine.exec` and opens `diff-mode` for both local and remote terminals.
- **`M-x herdrel-find-file`** (`C-c h f`) opens local files natively, mapped remote machines via TRAMP, or unmapped remote files read-only via Core `file.read`.
- **`M-x herdrel-put-file`** (`C-c h U`) — or dragging/pasting files into a terminal — uploads via `terminal.put_*` and inserts the remote path.

![Updated search.js beside the unstaged Git diff opened by herdrel-diff in Emacs](docs/showcase/review-diff.jpg)

*After applying Pi's suggestion, press `d` on the terminal in the overview to review the changes in `diff-mode`.*

### 6. Inside a terminal buffer

- Standard `ghostel` modes apply: **`C-c C-t`** toggles read-only Copy mode (`isearch`, selection, `M-w`), **`C-q`** forwards the next key literally to the terminal.
- In read-only mode, `goto-address-mode` is enabled automatically, and **`M-x herdrel-open-at-point`** jumps to URLs or `file:line` references.
- Standard Emacs **`bookmark-set`** / **`bookmark-jump`** and **`desktop-save-mode`** save and restore Core terminals by address (compatible with `activities.el` and `burly`).

## Configuration & Optional Features

All optional features are opt-in and built on Emacs's own extension points.

### Optional Minor Modes (off by default)

- **`(herdrel-mode-line-mode 1)`** — Adds a clickable status summary (e.g. `[H:1! 2✓ 1…]`) to `global-mode-string` (`mouse-1` jumps to next attention, `mouse-3` opens `herdrel-list`). Set `herdrel-mode-line-show-when-idle` to `t` to keep `[H:0]` visible when idle.
- **`(herdrel-notify-mode 1)`** — Sends desktop notifications via built-in `notifications.el` when a background (non-focused) agent becomes `blocked`/`error` or finishes a turn, and optionally plays asynchronous attention sounds (Herdr App's bundled `done.mp3` / `request.mp3`, Emacs bell, or custom audio files) when `herdrel-notify-sound` is enabled. Preview sounds anytime with `M-x herdrel-play-sound`.

### All `defcustom` Options

**Connection, Persistence & Hooks**

| Variable | Default | Description |
| --- | --- | --- |
| `herdrel-hc-executable` | `nil` | Path to `hc` binary (`nil` auto-detects `exec-path`, then `~/.local/bin/hc`) |
| `herdrel-kill-buffer-on-exit` | `nil` | Keep the buffer (`nil`), kill it on exit code zero (`'success`), or kill it whenever Core marks the terminal finished (`t`). Disconnects and pending restarts keep the buffer open. |
| `herdrel-auto-reconnect` | `t` | Automatically reconnect and reattach open buffers after an unexpected drop |
| `herdrel-rpc-log-size` | `200000` | Maximum characters in the hidden RPC log. Set to `0` before connecting to stop recording. View recorded events with `M-x herdrel-show-events`. |
| `herdrel-reconnect-delays` | `'(1 2 4 8 15 30)` | Backoff schedule (seconds) for reconnect attempts |
| `herdrel-document-name` | `"herdrel"` | Core document name for logical groups (never set to `"herdr-app"`) |
| `herdrel-default-env` | `(:TERM "xterm-256color" :COLORTERM "truecolor" :TERM_PROGRAM "herdr")` | Default environment variables passed to `terminal.run` (`COLORFGBG` is auto-added from theme background) |
| `herdrel-open-terminal-display` | `'same-window` | How `herdrel-open-terminal` displays unshown terminals: `'same-window`, `'fullscreen`, or `'default` (always reuses visible windows and respects `display-buffer-alist`) |
| `herdrel-status-change-hook` | `nil` | Called with `(ADDRESS OLD-STATUS NEW-STATUS RECORD)` on OSC 7501 changes |
| `herdrel-turn-finished-hook` | `nil` | Called with `(ADDRESS TURN RECORD)` when a turn completes |

**VT, Contrast & Flow Control**

| Variable | Default | Description |
| --- | --- | --- |
| `herdrel-vt-buffer-name-format` | `"*herdrel: %s*"` | Format string for dynamic terminal buffer names (includes agent/custom name and address; preserves manual `rename-buffer`) |
| `herdrel-vt-attach-history` | `2000` | Scrollback history lines requested on `terminal.attach` |
| `herdrel-vt-chunk-budget` | `32768` (32 KiB) | Max bytes fed to VT per event-loop slice before yielding to Emacs |
| `herdrel-vt-credit-batch` | `32768` (32 KiB) | Consumed bytes threshold for returning batched `CREDIT` frames |
| `herdrel-vt-resize-debounce` | `0.15` | Debounce delay (seconds) for outbound `RESIZE` / `FACTS.size` |
| `herdrel-vt-main-screen-rows-resize` | `'grow-only` | Height-only main-screen resize policy (`'grow-only`, `'ignore`, `'always`, or positive defer seconds); entering alt-screen always syncs exact dimensions |
| `herdrel-vt-minimum-contrast` | `4.5` | Minimum WCAG 2.1 contrast ratio enforced on low-contrast foregrounds (keeps CLI output legible on light themes without darkening the background), or `nil` to disable |
| `herdrel-vt-hide-cursor-while-streaming` | `0.15` | Quiet delay (seconds) to hide the Emacs cursor during active output bursts (guards Evil cursor refresh too), or `nil` to disable |
| `herdrel-vt-osc52-agents` | `nil` | Optional allowlist of agent/program names (e.g. `'("codex" "claude")`) permitted to write clipboard via OSC 52 buffer-locally (`nil` leaves `ghostel-enable-osc52` as-is) |
| `herdrel-vt-readonly-goto-address` | `t` | Enable `goto-address-mode` in read-only Copy/Emacs terminal modes |

**UI, Notifications, Remote & Ecosystem**

| Variable | Default | Description |
| --- | --- | --- |
| `herdrel-agents-default-sort` | `'priority` | Default `herdrel-agents` / `herdrel-list` grouping: `'priority` or `'space` (Workspace) |
| `herdrel-agents-fold` | `nil` | Sections and sub-agent trees start expanded. Set to `t` to fold them by default in both Priority and Workspace views. |
| `herdrel-agents-include-non-agents` | `nil` | Include live non-agent shells in `herdrel-agents` by default (`herdrel-list` always passes `:all t`) |
| `herdrel-ui-popup-child-frame` | `nil` | Display `herdrel-agents` and `herdrel-list` in a centered built-in `child-frame` on GUI frames |
| `herdrel-ui-child-frame-parameters` | `((width . 0.72) (height . 0.60) ...)` | Frame parameters for `herdrel-ui-popup-child-frame` |
| `herdrel-notify-sound` | `nil` | Optional sound alerts in `herdrel-notify-mode`: `nil`, `t` (`done` & `blocked`), `'done`, or `'blocked` |
| `herdrel-notify-sound-when-visible` | `nil` | Play attention sound even when the terminal buffer is visible in a focused frame |
| `herdrel-notify-sound-done` | `'bundled` | Done sound: `'bundled` (`assets/sounds/done.mp3`), `'bell`, custom file path, or `nil` |
| `herdrel-notify-sound-blocked` | `'bundled` | Blocked/error sound: `'bundled` (`assets/sounds/request.mp3`), `'bell`, custom file path, or `nil` |
| `herdrel-notify-sound-players` | `afplay`/`paplay`/`pw-play`/`ffplay`/`mpg123`/`mpv` | Ordered list of asynchronous audio players tried for MP3/audio files |
| `herdrel-project-auto-group` | `t` | Auto-tag `herdrel-project-run` terminals with the project name |
| `herdrel-agent-command` | `"opencode"` | Command started by `herdrel-project-run-agent` (empty string for a plain shell) |
| `herdrel-mode-line-show-when-idle` | `nil` | Show `[H:0]` in `herdrel-mode-line-mode` when no agents are active/unread |
| `herdrel-machine-tramp-alist` | `nil` | Optional `(MACHINE . "/ssh:host:")` mapping for remote TRAMP cwd & editing |
| `herdrel-put-chunk-size` | `524288` (512 KiB) | Chunk size for `terminal.put_chunk` uploads (Core max 1 MiB) |
| `herdrel-evil-setup` | `t` | Install non-conflicting Evil bindings when `evil` is loaded |

### Optional Configuration Examples

**Floating child-frame popups & sound alerts**

```elisp
(setopt herdrel-ui-popup-child-frame t
        herdrel-open-terminal-display 'same-window
        herdrel-notify-sound t
        ;; Set non-nil to also play sound when focused on the terminal:
        herdrel-notify-sound-when-visible nil)
```

**Side-window placement (`display-buffer-alist`)**

```elisp
(add-to-list 'display-buffer-alist
             '("\\*herdrel-agents\\*"
               (display-buffer-in-side-window)
               (side . left) (window-width . 0.35)))
```

**Writable remote editing via TRAMP**

```elisp
;; Machines listed here sync `default-directory' to TRAMP and open writable
;; buffers in `herdrel-find-file'. Unlisted machines stay safely read-only
;; via Core `file.read' without triggering TRAMP.
(setopt herdrel-machine-tramp-alist
        '(("devbox" . "/ssh:devbox:")
          ("gpu"    . "/ssh:user@gpu.internal:")))
```

**Custom hook on agent status transitions**

```elisp
(add-hook 'herdrel-status-change-hook
          (lambda (addr _old new _rec)
            (when (member new '("blocked" "error"))
              (message "Herdr agent %s needs attention (%s)" addr new))))
```

**Connecting to a separate isolated Core session**

By default, `herdrel` inherits your environment and shares the `default` Core session with Herdr App and `hc`. To try `herdrel` in an isolated session:

```elisp
(let ((process-environment (cons "HC_SESSION=herdrel-sandbox" process-environment)))
  (herdrel-connect))
```

**Ecosystem notes**

- **Vertico / Marginalia / Orderless / Embark**: `herdrel-switch` registers completion category `herdrel-terminal` with `group-function` and `affixation-function`.
- **Evil**: Configured lazily via `with-eval-after-load 'evil` (zero hard dependency). Preserves `j`/`k`/`G`/`?` in `*herdrel-agents*` and `*herdrel-machines*` (`D` kill, `gr` refresh, `gG` filter group, `g?`/`H` menu), guards terminal hidden/streaming cursors from `evil-refresh-cursor`, and opens `herdrel-compose-mode` in `insert` state. Set `(setopt herdrel-evil-setup nil)` to opt out.

## FAQ / Troubleshooting

**Why can't Emacs find `hc` if it works in my shell?**

Graphical Emacs may have a different `exec-path` from your shell. Herdrel checks
`herdrel-hc-executable` first, then searches `exec-path` and finally tries
`~/.local/bin/hc`. Run `command -v hc` in your shell and set
`M-x customize-option RET herdrel-hc-executable RET` to the absolute path it
prints. Retry `M-x herdrel-list`.

**How do I reconnect to terminals I started in the Herdr app or with `hc`?**

Run `M-x herdrel-list` and press `RET` to attach or `o` to observe read-only.
If a terminal appears in `hc ls` but not in Emacs, check that both use the same
Core session. Compare `HC_SESSION` and `HC_SOCKET` in your shell with their
values in Emacs (`M-: (getenv "HC_SESSION")` and `M-: (getenv "HC_SOCKET")`).
After correcting the environment, run `M-x herdrel-connect` to reconnect.

**Which agents are supported, and why is my Agents view empty?**

You can run terminal programs such as Claude Code, Codex, and Pi. Live status
depends on the program reporting its state to Core via OSC 7501. By default,
`M-x herdrel-agents` shows live terminals that have reported a status or were
started from a Core template. Press `a` to include plain shells and programs
that haven't reported a status, or `f` to toggle finished sessions.

**Copying inside TUIs (`codex`, `claude`, `tmux`, `neovim`, or SSH) does not update the system clipboard**

Modern TUIs copy selected text via **OSC 52** escape sequences (for example Codex's `C-c` / `RET` copy actions). `ghostel` disables OSC 52 by default for security (`ghostel-enable-osc52` is `nil`), silently ignoring those clipboard writes.

Enable OSC 52 only for trusted agents (recommended) or globally in `ghostel`:

```elisp
;; Recommended: allow OSC 52 only in buffers running listed agents/programs
(setopt herdrel-vt-osc52-agents '("codex" "claude"))

;; Or allow OSC 52 globally for all ghostel terminals:
;; (setopt ghostel-enable-osc52 t)
```

Alternatively, press **`C-c C-t`** to enter `ghostel-copy-mode` (which bypasses terminal mouse tracking) and copy with **`M-w`** / **`C-w`**.

**Pressing `C-c` in a terminal opens a prefix menu instead of sending `SIGINT`**

Minor modes in `minor-mode-map-alist` take precedence over `ghostel-mode-map`. In particular, Emacs's built-in `winner-mode` leaves an empty `C-c` prefix map even when `winner-dont-bind-my-keys` is `t`. Clear it explicitly if you use `winner-mode`:

```elisp
(setq winner-dont-bind-my-keys t)
(winner-mode 1)
(define-key winner-mode-map (kbd "C-c") nil)
```

## Development & Testing

Design and historical benchmarks:
- [ARCHITECTURE.md](ARCHITECTURE.md)
- [Implementation history](docs/implementation-history.md)
- [docs/p0.1-vt-evaluation.md](docs/p0.1-vt-evaluation.md)

Run the same checks as [GitHub Actions](.github/workflows/test.yml) with a
module-enabled Emacs, Ghostel and its native module, Compat, Evil, Git, Vim,
`less`, and `hc` on your system. Pass package directories using `-L`:

```sh
test/check.sh -L /path/to/ghostel -L /path/to/compat -L /path/to/evil
```

The script checks byte-compiler warnings and Checkdoc diagnostics, then runs
all ERT files against the compiled code. It uses temporary XDG directories and
isolated Core sessions. The live dual-viewer test requires a Core that advertises
`size_control`. Check the ERT summary for skipped tests.

CI runs on pushes, pull requests, manual dispatch and Mondays at 04:23 UTC.
Alongside the minimum and pinned configurations, it tests the latest Ghostel
release, the published Ghostel MELPA package and the latest Herdr Core
release one at a time. The run summary lists the resolved versions.

A failed scheduled or manual run on the default branch opens a tracking
issue. Further failures are posted to the same issue while it remains open.
Check the failed step for download or runner errors before diagnosing a
compatibility regression.

## License

Herdrel is distributed under the [GNU General Public License, version 3 or later](LICENSE)
(`GPL-3.0-or-later`).

The bundled notification sounds, `done.mp3` and `request.mp3`, are unmodified
copies from [Herdr App](https://github.com/herdrdev/herdr-app/tree/3b155aa71d8945d8fc3c5fbeb2be9ac711ce7885/assets/sounds)
and retain their [Apache License 2.0](assets/sounds/LICENSE).
