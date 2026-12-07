# herdrel

Native Emacs frontend for [Herdr Core](https://github.com/herdrdev/herdr-core).

**Herdr Core** owns PTYs, process lifetimes, raw terminal streams, OSC 7501 agent status, and remote machines. **Emacs** owns buffers, windows, navigation, and editing workflows. `herdrel` is written in 100% pure Emacs Lisp, talking to a single long-lived `hc connect` binary pipe and delegating terminal rendering to [`ghostel`](https://github.com/dakra/ghostel) (`libghostty-vt`).

## Features

- **Decoupled lifecycles** — Deleting a window hides the view; killing a buffer silently detaches; quitting Emacs leaves all Core terminals running; ending a program requires an explicit kill command.
- **Single long-lived framed connection** — Multiplexes channel-0 JSON-RPC (custom `jsonrpc-connection` subclass), an independent `events.subscribe` stream, and attach channels with chunked backpressure and batched `CREDIT`.
- **Native `libghostty-vt` rendering via `ghostel`** — Uses `ghostel`'s Bridged Terminal API (zero local subprocesses per terminal), matching Herdr App's VT engine with source-level `AUTOMATIC_INPUT` separation.
- **Agent-first navigation** — `tabulated-list-mode` overview (`herdrel-list`), metadata-rich `completing-read` (`herdrel-switch`), one-key jump to urgent/unread agents (`herdrel-next-attention`), and cross-client `herdr.seen` / `herdr.pinned` sync.
- **Editor ↔ Agent workflows** — Send annotated code regions (`herdrel-send-region`), draft multi-line prompts in a dedicated compose buffer (`herdrel-compose`), inspect local/remote `git diff` (`herdrel-diff`), and upload files via `terminal.put_*` (`herdrel-put-file`).
- **Emacs ecosystem native** — Respects `display-buffer-alist` (no `tab-bar` lock-in), syncs `default-directory` from `foreground.cwd`, integrates with `project.el`, `bookmark.el`, `desktop.el`, `global-mode-string`, `notifications.el`, optional TRAMP mapping, and optional Evil bindings.

## Requirements

- **GNU Emacs 28.1+** built with `--with-modules` (Emacs 30+ recommended for built-in `use-package :vc` and native C JSON).
- **`hc`** (Herdr Core, tested on `0.1.23+`).
- **`ghostel`** with Bridged Terminal API support (tested on `20261111.2050` / module `0.63.0`).

## Installation

Install `ghostel` first, then install `herdrel` with `use-package`:

```elisp
(use-package ghostel
  :ensure t)

(use-package herdrel
  :vc (:url "https://github.com/ChyuWei/herdrel.git" :rev :newest)
  :after ghostel
  :bind-keymap ("C-c h" . herdrel-command-map)
  :custom
  ;; Optional: map remote Core machines to TRAMP prefixes for writable remote editing.
  ;; (herdrel-machine-tramp-alist '(("devbox" . "/ssh:devbox:")))
  (herdrel-auto-reconnect t)
  :config
  ;; Optional: show live agent counts in `global-mode-string' (e.g. [H:1! 2✓])
  (herdrel-mode-line-mode 1)
  ;; Optional: desktop notifications when background agents block or finish a turn
  (herdrel-notify-mode 1))
```

`herdrel` never binds any global keys by default; bind `herdrel-command-map` to whichever prefix you prefer (or invoke commands via `M-x herdrel-menu`).

## Lifecycle & Design

| Action | Effect |
| --- | --- |
| Delete Emacs window (`C-x 0`) | Hides the view; attach stream stays open |
| Kill terminal buffer (`C-x k`) | Detaches (`CLOSE`) silently; Core terminal keeps running |
| `M-x herdrel-kill` | Explicitly terminates the Core program (with confirmation) |
| Quit Emacs | Disconnects cleanly; all Core programs keep running |

- **No `tab-bar` dependency** — Logical groups are stored in Core's `herdrel` document (never touching Herdr App's `herdr-app` document or `herdr.space`/`herdr.tab` labels). Window layout stays 100% under Emacs's native windows and `display-buffer-alist`.
- **Status from Core only** — Agent status (`blocked`, `error`, `working`, `done`, `idle`) comes exclusively from Core's OSC 7501 reports and turn counter; `herdrel` never scrapes terminal text.

## Usage Examples

### 1. Discover everything with built-in `transient` menus

- Run **`M-x herdrel-menu`** (or **`C-c h ?`**) for the top-level command hub.
- Inside `*herdrel-list*` or `*herdrel-machines*`, press **`?`** (or **`g?`** / **`H`** in Evil) to open a contextual keybinding menu.

### 2. Monitor and jump between agents

```text
C-c h l   -> herdrel-list            Open the terminal & agent overview
C-c h s   -> herdrel-switch          Pick a terminal (grouped & annotated for Vertico/Marginalia)
C-c h a   -> herdrel-next-attention  Jump to next blocked/error or unread-done agent
```

Inside `*herdrel-list*`:
- **`RET`** attaches interactively; **`o`** opens in read-only **observe mode** (never steals size from Herdr App).
- **`p`** toggles cross-client pin (`herdr.pinned`); **`u`** marks unread (`herdr.seen`).
- **`m`** assigns a logical group; **`G`** / **`s`** / **`f`** filter by group, status, or finished state.
- **`n`** starts a new terminal; **`t`** starts one from `hc` templates (`templates.list`).
- **`d`** shows `git diff` in `diff-mode`; **`F`** opens a file in the terminal's working directory.

### 3. Draft prompts and send code from any buffer

- Select a code region in any source buffer and run **`M-x herdrel-send-region`** (`C-c h w`) to send the snippet with relative path, line range (`L12-L34`), and Markdown code fence (use `C-u` to prepend an instruction).
- Run **`M-x herdrel-compose`** (`C-c h C`) to open a dedicated compose buffer (pre-filled if a region is active). Write freely with full Emacs editing, then press **`C-c C-c`** to send or **`C-c C-k`** to cancel.

### 4. Work per project (`project.el`)

Inside any Git repository or worktree:
- **`M-x herdrel-project-run`** (`C-c h J`) launches a terminal at `project-root` and tags it with the project group.
- **`M-x herdrel-project-switch`** (`C-c h j`) switches only among terminals in the current project.
- **`M-x herdrel-project-list`** (`C-c h L`) opens `*herdrel-list*` filtered to the current project.

### 5. Remote machines, files & uploads

- **`M-x herdrel-machines`** (`C-c h m`) lists remote Core machines (`a` add, `c` connect, `r` rename, `D` forget, `n` run terminal on machine).
- **`C-u M-x herdrel-run`** (`C-u C-c h r`) starts a terminal on a chosen remote machine.
- **`M-x herdrel-diff`** (`C-c h d`) runs `git diff` via Core `machine.exec` and opens `diff-mode` for both local and remote terminals.
- **`M-x herdrel-find-file`** (`C-c h f`) opens local files natively, mapped remote machines via TRAMP, or unmapped remote files read-only via Core `file.read`.
- **`M-x herdrel-put-file`** (`C-c h U`) — or dragging/pasting files into a terminal — uploads via `terminal.put_*` and inserts the remote path.

### 6. Inside a terminal buffer

- Standard `ghostel` modes apply: **`C-c C-t`** toggles read-only Copy mode (`isearch`, selection, `M-w`), **`C-q`** forwards the next key literally to the terminal.
- In read-only mode, `goto-address-mode` is enabled automatically, and **`M-x herdrel-open-at-point`** jumps to URLs or `file:line` references.
- Standard Emacs **`bookmark-set`** / **`bookmark-jump`** and **`desktop-save-mode`** save and restore Core terminals by address (compatible with `activities.el` and `burly`).

## Configuration & Optional Features

All optional features are opt-in and built on Emacs's own extension points.

### Optional Minor Modes (off by default)

- **`(herdrel-mode-line-mode 1)`** — Adds a clickable status summary (e.g. `[H:1! 2✓ 1…]`) to `global-mode-string` (`mouse-1` jumps to next attention, `mouse-3` opens `herdrel-list`). Set `herdrel-mode-line-show-when-idle` to `t` to keep `[H:0]` visible when idle.
- **`(herdrel-notify-mode 1)`** — Sends desktop notifications via built-in `notifications.el` when a background (non-focused) agent becomes `blocked`/`error` or finishes a turn.

### All `defcustom` Options

**Connection, Persistence & Hooks**

| Variable | Default | Description |
| --- | --- | --- |
| `herdrel-hc-executable` | `nil` | Path to `hc` binary (`nil` auto-detects `exec-path`, then `~/.local/bin/hc`) |
| `herdrel-auto-reconnect` | `t` | Automatically reconnect and reattach open buffers after an unexpected drop |
| `herdrel-reconnect-delays` | `'(1 2 4 8 15 30)` | Backoff schedule (seconds) for reconnect attempts |
| `herdrel-document-name` | `"herdrel"` | Core document name for logical groups (never set to `"herdr-app"`) |
| `herdrel-default-env` | `(:TERM "xterm-256color" :COLORTERM "truecolor" :TERM_PROGRAM "herdr")` | Default environment variables passed to `terminal.run` |
| `herdrel-status-change-hook` | `nil` | Called with `(ADDRESS OLD-STATUS NEW-STATUS RECORD)` on OSC 7501 changes |
| `herdrel-turn-finished-hook` | `nil` | Called with `(ADDRESS TURN RECORD)` when a turn completes |

**VT & Flow Control**

| Variable | Default | Description |
| --- | --- | --- |
| `herdrel-vt-buffer-name-format` | `"*herdrel: %s*"` | Format string for terminal buffer names |
| `herdrel-vt-attach-history` | `2000` | Scrollback history lines requested on `terminal.attach` |
| `herdrel-vt-chunk-budget` | `32768` (32 KiB) | Max bytes fed to VT per event-loop slice before yielding to Emacs |
| `herdrel-vt-credit-batch` | `32768` (32 KiB) | Consumed bytes threshold for returning batched `CREDIT` frames |
| `herdrel-vt-resize-debounce` | `0.06` | Debounce delay (seconds) for outbound `RESIZE` / `FACTS.size` |
| `herdrel-vt-readonly-goto-address` | `t` | Enable `goto-address-mode` in read-only Copy/Emacs terminal modes |

**UI, Remote & Ecosystem**

| Variable | Default | Description |
| --- | --- | --- |
| `herdrel-list-subagent-prefix` | `"└─ "` | Tree prefix for nested sub-agents in `herdrel-list` (e.g. `"|- "` for ASCII) |
| `herdrel-project-auto-group` | `t` | Auto-tag `herdrel-project-run` terminals with the project name |
| `herdrel-mode-line-show-when-idle` | `nil` | Show `[H:0]` in `herdrel-mode-line-mode` when no agents are active/unread |
| `herdrel-machine-tramp-alist` | `nil` | Optional `(MACHINE . "/ssh:host:")` mapping for remote TRAMP cwd & editing |
| `herdrel-put-chunk-size` | `524288` (512 KiB) | Chunk size for `terminal.put_chunk` uploads (Core max 1 MiB) |
| `herdrel-evil-setup` | `t` | Install non-conflicting Evil bindings when `evil` is loaded |

### Optional Configuration Examples

**Side-window placement (`display-buffer-alist`)**

```elisp
(add-to-list 'display-buffer-alist
             '("\\*herdrel-list\\*"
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
- **Evil**: Configured lazily via `with-eval-after-load 'evil` (zero hard dependency). Preserves `j`/`k`/`?` in `*herdrel-list*` and `*herdrel-machines*` (`D` kill, `a` new, `gr` refresh, `g?`/`H` menu), and opens `herdrel-compose-mode` in `insert` state. Set `(setopt herdrel-evil-setup nil)` to opt out.

## Development & Testing

Architecture, plan, and VT backend benchmarks:
- [ARCHITECTURE.md](ARCHITECTURE.md)
- [PLAN.md](PLAN.md)
- [docs/p0.1-vt-evaluation.md](docs/p0.1-vt-evaluation.md)

Run byte-compilation and tests (integration tests use strictly isolated `HC_SESSION` and scratch directories under `/tmp` and never touch your real Core):

```sh
# Strict byte-compile check (zero warnings)
emacs --batch -L . -L /path/to/ghostel -L /path/to/compat \
  --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile herdrel-*.el herdrel.el && rm -f *.elc

# Unit tests + P1/P2 isolated Core E2E tests
emacs --batch -L . -L /path/to/ghostel -L /path/to/compat \
  -l test/herdrel-p0-unit-test.el \
  -l test/herdrel-p1-test.el \
  -l test/herdrel-p2-test.el \
  -f ert-run-tests-batch-and-exit

# P0 isolated Core integration tests (vim, less, 3 MiB flood, observe)
emacs --batch -L . -L /path/to/ghostel -L /path/to/compat \
  -l test/herdrel-p0-integration-test.el \
  -f ert-run-tests-batch-and-exit
```
