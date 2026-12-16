# herdrel

[![License: GPL-3.0-or-later](https://img.shields.io/badge/license-GPL--3.0--or--later-blue.svg)](LICENSE)

**A native Emacs frontend for [Herdr Core](https://github.com/herdrdev/herdr-core).**

Run coding agents and shell commands in persistent terminals from Emacs.

Herdr Core (`hc`) keeps those terminals running even after you quit Emacs.
Agents can use `hc` to start other agents, delegate tasks, and get results back.

With Herdrel, you can follow agents and their sub-agents in one Emacs buffer,
jump to a terminal that needs your input, and take over at any time.
Send the active region to an agent or review its changes in `diff-mode`.

![Herdrel List showing four example terminals under Atlas API and Orbit Web with shared column headings, alongside search.js and its Git diff](docs/showcase/agent-groups.jpg)

*Press `m` to assign a terminal to a group, `s` to switch to By Group, and `d` to review the selected terminal’s Git diff.*

[Install](#installation) · [Start a terminal](#start-or-duplicate-a-terminal) · [Usage](#usage-examples) · [Configure](#configuration--optional-features) · [Write Lisp commands](#writing-your-own-commands) · [FAQ](#faq--troubleshooting)

## Features

- **Agent dashboard** — View sessions by priority, Herdrel group or machine, fold sub-agents, and jump to the next agent waiting for input.
- **Persistent sessions** — Close a buffer or quit Emacs, then reattach to the same running terminal later.
- **Code and prompts** — Send a region with its file name and line numbers, draft a prompt in a Compose buffer, and review changes in `diff-mode`.
- **Remote work** — Start terminals on remote machines, upload files, and edit remote files through TRAMP.
- **Emacs integration** — Switch sessions with `completing-read`, filter by project, and follow agent activity in the mode line or through desktop notifications.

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

From a local file buffer, run **`M-x herdrel-run`** (`C-c h r`). Press
`RET` to leave the group empty, choose a working directory, then enter
`codex` or press `RET` for a shell. Herdrel connects to Core automatically.

Already have terminals running in Core? Open **`M-x herdrel-list`**
(`C-c h l`) and press `RET` on a terminal to attach.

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

- **No `tab-bar` dependency** — Herdrel stores logical groups in Core’s `herdrel` document. Emacs manages window placement through `display-buffer-alist`.
- **Status from Core only** — Agent status (`blocked`, `error`, `working`, `done`, `idle`) comes exclusively from Core's OSC 7501 reports and turn counter; `herdrel` never scrapes terminal text.

## Usage Examples

### Discover everything with built-in `transient` menus

- Run **`M-x herdrel-menu`** (or **`C-c h ?`**) for the top-level command hub.
- Inside `*herdrel-agents*` or `*herdrel-machines*`, press **`?`** to open the shortcut menu or **`q`** to quit the view. In Evil normal and motion states, **`g?`** or **`H`** opens the menu and **`?`** searches backward. The header and opening message show the active shortcuts.

### Monitor and jump between agents

```text
C-c h A   -> herdrel-agents          Open unified overview (agents only by default)
C-c h l   -> herdrel-list            Open unified overview (all terminals & CLI shells)
C-c h s   -> herdrel-switch          Pick a terminal (grouped & annotated for Vertico/Marginalia)
C-c h a   -> herdrel-next-attention  Jump to next blocked/error or unread-done agent
```

Inside **`*herdrel-agents*`** (unified overview shared by `herdrel-agents` and `herdrel-list`):
- **`s`** cycles through **Priority** (Needs you, Done, Working, Idle and optionally Finished), **By Group** and **By Machine**. Pinned terminals stay at the top. The machine view lists local terminals under Local and remote terminals under their Core machine names.
- Sections and sub-agent trees start expanded. **`TAB`** toggles the section or tree at point. Blocked helpers raise their parent’s priority and force the tree open.
- **`a`** toggles between agents-only and all terminals; **`f`** toggles finished terminals; **`G`** (`gG` in Evil) filters by logical group; **`m`** assigns a logical group.
- **`RET`** opens/attaches (auto-dismissing any popup child-frame); **`o`** observes read-only (never steals size from Herdr App); **`p`** pins (`herdr.pinned`); **`u`** marks unread (`herdr.seen`).
- **`n`** starts a new terminal; **`t`** starts one from `hc` templates (`templates.list`); **`S`** sends text; **`d`** shows `git diff`; **`F`** opens a file; **`q`** closes the window or popup frame.
- **`x`** removes a finished terminal record. **`k`** (`D` in Evil) asks for confirmation before terminating a running terminal.

### Start or duplicate a terminal

Press **`n`** in Agents, List or Machines, or run **`M-x herdrel-run`**
from any buffer. Both use the same command. Herdrel asks for missing
values in this order.

1. **Machine** — Leave it empty to run locally.
2. **Group** — Leave it empty to start without a group.
3. **Working directory** — Choose a local directory. Remote launches use
   Core's default directory on the target machine.
4. **Command** — Enter a command or leave it empty for a shell. Pressing
   `RET` here starts the terminal.

The current buffer determines which questions you see. For example,
pressing `n` on a Machines row asks for **Group → Command**. In Agents
by group, pressing `n` on a named group asks for **Machine**, then
**Working directory** if local, then **Command**.

| Where you run the command | Machine | Group |
| --- | --- | --- |
| Local file buffer | Local | Ask |
| TRAMP buffer | Unique [machine mapping](#writable-remote-editing-via-tramp) or ask | Ask |
| Herdrel terminal | Current terminal's machine | Ask |
| Agents/List by priority | Ask | Ask |
| Agents/List by group | Ask | Selected group or ask |
| Agents/List by machine | Selected machine or ask | Ask |
| Machines | Selected remote machine | Ask |

In Agents/List, a section heading or row supplies only the field you
grouped by. Pinned rows use their own value for that field. The Pinned
heading and blank lines supply neither field. In Machines, select a row.

Use **`C-u n`** or **`C-u C-c h r`** to choose both machine and group
yourself. Outside the overviews, setting `herdrel-run-inherit-machine`
to `nil` makes new terminals local by default.

Press **`N`** on a terminal row in Agents or List, or run **`M-x herdrel-duplicate`**
in a terminal buffer, to start another terminal on the same machine and in
the same group. Herdrel uses the foreground working directory, falls back
to the launch directory, and stops if neither is available. Enter a new
command or press **`RET`** for the default shell. The original process,
history and pin stay with the original terminal.

### Draft prompts and send code from any buffer

- Select a code region in any source buffer and run **`M-x herdrel-send-region`** (`C-c h w`) to send the snippet with relative path, line range (`L12-L34`), and Markdown code fence (use `C-u` to prepend an instruction).
- Run **`M-x herdrel-compose`** (`C-c h C`) to open a dedicated compose buffer (pre-filled if a region is active). Write freely with full Emacs editing, then press **`C-c C-c`** to send or **`C-c C-k`** to cancel.

**`M-x herdrel-send-context`** (`C-c h e`, also in `herdrel-menu`) uses
the selection or the current line. The prompt shows the range and the
project agent when there is a single match.

| First key | Content |
| --- | --- |
| `r` | Reference such as `src/main.el:12-18` |
| `f` | File path without line numbers |
| `t` | Plain text |
| `c` | Code with path, lines and a Markdown fence |
| `b` | Whole accessible buffer as code, with path and line range |

Press `b` then choose an action directly. This ignores the selection,
includes unsaved edits and respects narrowing. Use `C-x h` then `t`
for plain text instead.
To send a diff hunk, select its lines in `diff-mode`. Within one
unified hunk, `r` references the selected source lines (the current line
without a selection) and `f` references the source file. Deletion-only
ranges are marked `(old)`. Without a source location, `t`, `c` and `b`
are available. In a diff, `b` sends the diff buffer itself.

Choose an action next. Use `i` to add an instruction. Press `i` again and
submit a blank line to clear it. Spaces are literal and TAB completes
`herdrel-context-instructions`. A `C-u` prefix also prompts for an
instruction on Paste and Submit.

| Action | Automatic target | Pick a target |
| --- | --- | --- |
| Paste without Enter | `p` | `P` |
| Submit with Enter | — | `s` |
| Append to the latest draft for this Core and terminal | `c` | `C` |
| Start a separate draft | `n` | `N` |

Repeat `r c` across files to collect inline references. Other additions
start a new paragraph. Use `r n` to start a different question without
changing the earlier draft. Plain text drops one final newline.

The picker lists project terminals first. Its prompt shows the default
for RET. The last eligible destination in the same Core and project
(or directory outside a project) takes priority over the project agent.
A unique project agent reporting status is the automatic target, including
in mapped TRAMP projects. Paste excludes blocked agents, observers and
terminals in copy mode.

For a background terminal, Herdrel attaches temporarily at its current
dimensions and detaches after pasting. Core can transfer size control on
user input. Multiline text and tabs need bracketed paste. Herdrel waits
asynchronously for up to one second for the initial replay to enable it.
Use `M-x herdrel-switch` to inspect the destination before submitting.

References use the target's working directory when possible and point
to the saved file. Set `herdrel-context-reference-prefix` to `"@"` for
agents using that syntax. With `herdrel-context-reference-quoting` set
to `auto`, paths with spaces use backslash escapes with a prefix and
double quotes without one. Choose `escape`, `double` or `literal` to
override this. Remote references require a matching
`herdrel-machine-tramp-alist` entry.

![Herdrel Compose prefilled with the selected lines of search.js, the file name, and the line range](docs/showcase/compose-region.jpg)

*Select a function, open Compose, and add your question below the code before sending it to Pi.*

### Work per project (`project.el`)

Use these commands in a project recognized by `project.el`.

- **`M-x herdrel-project-run`** (`C-c h J`) starts a terminal at the project root. By default the project name becomes the group. Set `herdrel-project-auto-group` to `nil` to skip grouping.
- **`M-x herdrel-project-run-agent`** (`C-c h K`) starts `herdrel-agent-command` (default `opencode`) at the same root. Use `C-u` to choose a command.
- **`M-x herdrel-project-switch`** (`C-c h j`) selects a live local terminal by its working directory.
- **`M-x herdrel-project-list`** (`C-c h L`) opens `*herdrel-agents*` (all terminals) filtered to the current project group.

Both launch commands use the project root even on a remote machine.
For `/ssh:dev:/srv/app/`, Herdrel passes `/srv/app/` to Core. It asks
you to choose a remote machine if the TRAMP mapping is missing or ambiguous.

### Remote machines, files & uploads

- **`M-x herdrel-machines`** (`C-c h m`) lists remote Core machines (`a` add, `c` connect, `r` rename, `x` forget). Forgetting a machine leaves remote programs running. Press **`n`** on a machine to choose an optional group, then enter a command.
- **`a`** asks for an SSH target such as `devbox` from `~/.ssh/config` or `user@host:2222`, then an optional machine name. Leave the name empty to use the host name.
- **`C-u a`** lets you choose SSH or Via, specify a remote `hc` session and mark the machine as temporary. Via takes a custom connection command such as `ssh -i ~/.ssh/work user@host` and requires a machine name. The command must accept the remote shell line as its last argument and pass bytes in both directions without prompting. Temporary machines stay registered until removed.
- **`M-x herdrel-diff`** (`C-c h d`) runs `git diff` via Core `machine.exec` and opens `diff-mode` for both local and remote terminals.
- **`M-x herdrel-find-file`** (`C-c h f`) opens local files natively, mapped remote machines via TRAMP, or unmapped remote files read-only via Core `file.read`.
- **`M-x herdrel-put-file`** (`C-c h U`) — or dragging/pasting files into a terminal — uploads via `terminal.put_*` and inserts the remote path.

![Updated search.js beside the unstaged Git diff opened by herdrel-diff in Emacs](docs/showcase/review-diff.jpg)

*After applying Pi's suggestion, press `d` on the terminal in the overview to review the changes in `diff-mode`.*

### Inside a terminal buffer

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
| `herdrel-vt-buffer-name-fields` | `'(name program address)` | Ordered [terminal fields](#terminal-fields) in the buffer name |
| `herdrel-vt-buffer-name-function` | `nil` | Optional [custom naming function](#custom-buffer-names) returning the complete buffer name |
| `herdrel-vt-buffer-name-format` | `"*herdrel: %s*"` | Outer format string. `%s` expands to the label built from the selected fields. |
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
| `herdrel-agents-default-sort` | `'priority` | Default `herdrel-agents` / `herdrel-list` grouping: `'priority`, `'group` or `'machine` |
| `herdrel-programs-file` | `nil` | Optional local [program name overrides](#program-recognition) in Herdr App JSON format |
| `herdrel-agents-columns` | `'(pin program group name cwd-name address status-duration status)` | [Terminal fields](#terminal-fields) in display order |
| `herdrel-agents-column-separator` | `" │ "` | Divider between columns. Set to `"  "` for a borderless table. |
| `herdrel-agents-fold` | `nil` | Sections and sub-agent trees start expanded. Set to `t` to fold them by default in all three views. |
| `herdrel-agents-include-non-agents` | `nil` | Include live non-agent shells in `herdrel-agents` by default (`herdrel-list` always passes `:all t`) |
| `herdrel-ui-popup-child-frame` | `nil` | Display Agents, List and Machines in a shared child frame on graphical displays |
| `herdrel-ui-child-frame-parameters` | `((width . 0.72) (height . 0.60) ...)` | Frame parameters for `herdrel-ui-popup-child-frame` |
| `herdrel-notify-sound` | `nil` | Optional sound alerts in `herdrel-notify-mode`: `nil`, `t` (`done` & `blocked`), `'done`, or `'blocked` |
| `herdrel-notify-sound-when-visible` | `nil` | Play attention sound even when the terminal buffer is visible in a focused frame |
| `herdrel-notify-sound-done` | `'bundled` | Done sound: `'bundled` (`assets/sounds/done.mp3`), `'bell`, custom file path, or `nil` |
| `herdrel-notify-sound-blocked` | `'bundled` | Blocked/error sound: `'bundled` (`assets/sounds/request.mp3`), `'bell`, custom file path, or `nil` |
| `herdrel-notify-sound-players` | `afplay`/`paplay`/`pw-play`/`ffplay`/`mpg123`/`mpv` | Ordered list of asynchronous audio players tried for MP3/audio files |
| `herdrel-project-auto-group` | `t` | Auto-tag `herdrel-project-run` terminals with the project name |
| `herdrel-agent-command` | `"opencode"` | Command started by `herdrel-project-run-agent` (empty string for a plain shell) |
| `herdrel-mode-line-show-when-idle` | `nil` | Show `[H:0]` in `herdrel-mode-line-mode` when no agents are active/unread |
| `herdrel-run-inherit-machine` | `t` | Inherit the current buffer’s machine for interactive `herdrel-run`. Set to `nil` to default to local execution. |
| `herdrel-machine-tramp-alist` | `nil` | Optional `(MACHINE . "/ssh:host:")` mapping for remote TRAMP cwd & editing |
| `herdrel-put-chunk-size` | `524288` (512 KiB) | Chunk size for `terminal.put_chunk` uploads (Core max 1 MiB) |
| `herdrel-evil-setup` | `t` | Install overview and compose bindings when `evil` is loaded |

### Terminal fields

`herdrel-agents` and `herdrel-list` share the same columns. The commands
differ in which terminals they include. Each option below takes a list of
symbols in display order. These are the defaults.

```elisp
(setq herdrel-agents-columns
      '(pin program group name cwd-name address status-duration status)
      herdrel-vt-buffer-name-fields
      '(name program address))
```

For full working directories, replace `cwd-name` with `cwd`. The overview
abbreviates your local home directory to `~` and leaves remote paths intact.
To show a live title alongside a name, add `title` after `name`. Press `g`
to refresh the overview. Sub-agent rows keep their compact tree layout.

The overview shares one column header across all sections. Press `TAB` on
a section heading to fold or expand it.
Widths follow the visible rows, so folding a section can change the layout.
The header disappears when all sections are folded. The default divider
loses its trailing space in narrow windows. Widths count Emacs display
columns. Missing values leave blank cells. The automatic `pin` column
disappears when no visible terminal is pinned. Use `(pin 1 2)` to reserve it
and accommodate a double-width star. If only one column is available,
a double-width `★` is displayed as `*`.

| Entry | Width |
| --- | --- |
| `cwd` or `(cwd)` | Fit the header and visible values. Hide the column if all values are missing. |
| `(cwd 20)` | Reserve 20 columns. |
| `(cwd 10 40)` | Fit the content within 10 to 40 columns. |

Append an optional formatter to any form, such as `(title upcase)`,
`(title 20 upcase)` or `(title 10 40 upcase)`. It takes one display string
and returns a string. The input is plain text. The column face applies
beneath any styling the formatter returns. Herdrel skips missing values,
measures the formatted text, then pads or truncates it. Errors and non-string
results fall back to the original text. Each overview reports a given error
type once per formatter.

```elisp
(defun my-herdrel-path (path)
  "Show the last two directory names in PATH."
  (let* ((dir (directory-file-name path))
         (parent (file-name-directory dir)))
    (if (and parent (file-name-directory (directory-file-name parent)))
        (concat "…/" (file-name-nondirectory (directory-file-name parent))
                "/" (file-name-nondirectory dir))
      path)))

(setq herdrel-agents-columns
      '(pin program (group 10) name (cwd 10 40 my-herdrel-path)
        address status-duration status title))
```

When the window narrows, columns share the space left after reserving
fixed widths, minimum widths, addresses and status indicators. If those
reservations exceed the window width, they shrink too. Truncated values
end in `…`, or `.` if the ellipsis is wider than the column.

The overview supports all 13 fields. Buffer names support the 10 marked
**Both**. Arrows show the order in which Herdrel tries nonempty values.
Buffer names skip missing fields. An empty label falls back to the terminal address.

| Field | Where | Meaning and source |
| --- | --- | --- |
| `address` | Both | Core terminal address, such as `t7` or `box/t7`. Use this with `hc send` on the same Core. |
| `machine` | Both | Prefix of a remote address (`box` in `box/t7`). Empty for local terminals. |
| `group` | Both | Group in the `herdrel` document. The `herdrel.group` label is used only when the document is unavailable. |
| `name` | Both | User-assigned name. Herdrel alias (`r`, stored in `herdrel.name`) → Core `name`. |
| `title` | Both | Live terminal title set by the running program (Core `title`). |
| `program` | Both | [Recognized application](#program-recognition) with a display name such as `Claude Code`. |
| `agent` | Both | Exact identity reported via OSC 7501 (`status.app`) → `program`. A shell can therefore show `zsh`. |
| `process` | Both | OS name of the foreground process (`foreground.name`), such as `node`. |
| `cwd` | Both | Full directory on the terminal's machine. Foreground directory (`foreground.cwd`) → launch directory (Core `cwd`). |
| `cwd-name` | Both | Last component of the resolved `cwd`. |
| `pin` | Overview | Star when the shared `herdr.pinned` label is nonempty. |
| `status` | Overview | Finished on exit. Otherwise Needs you (blocked or error), Working, Done (unread turn when `turn > herdr.seen`), or Idle. A parent can reflect a child's urgency. |
| `status-duration` | Overview | Time since the terminal's own status change (`status_ms`) or exit (`finished_ms`). Falls back to when Emacs observed the change, treating Done and Idle as one state. |

By default, an unnamed shell appears as `*herdrel: zsh (box/t7)*`. To show
its Herdrel group as well, add `group` to the field list.

```elisp
(setq herdrel-vt-buffer-name-fields '(group name program address))
```

A shell in the `backend` group now appears as `*herdrel: backend · zsh (box/t7)*`.
Ungrouped shells keep their original names. A trailing address
goes in parentheses. A program or agent matching the name appears only once.
Emacs adds a suffix such as `<2>` for duplicate names. Fields update as the
terminal changes, so including `cwd-name` can rename a buffer after `cd`.
A manual `rename-buffer` takes precedence.

### Custom buffer names

For custom separators or conditional fields, set `herdrel-vt-buffer-name-function`.
It receives the terminal address and a Core record (a plist, or `nil` if
unavailable). Return a complete name to override both the field list and
the outer format. Return `nil` to use them for that terminal.

```elisp
(defun my-herdrel-buffer-name (address record)
  (when-let* ((group (herdrel-terminal-field record 'group)))
    (format "[%s] %s (%s)" group (herdrel-terminal-field record 'program) address)))

(setq herdrel-vt-buffer-name-function #'my-herdrel-buffer-name)
```

This produces `[backend] zsh (box/t7)` for a grouped shell. Ungrouped terminals
keep the default format. Keep the function fast because Herdrel calls it
again when terminal metadata changes. Manual renames still take precedence.

### Program recognition

Choose `program` for a readable application name, `agent` to prefer the
reported identity, or `process` to see the executable. For example, when
launching Pi from a shell, the values depend on what Core can see.

| Foreground command | Reported `status.app` | `program` | `agent` | `process` |
| --- | --- | --- | --- | --- |
| `zsh` | — | zsh | zsh | zsh |
| `node /bin/pi` | — | Pi | Pi | node |
| `node /pkg/pi-coding-agent/dist/cli.js` | — | Node | Node | node |
| `node /pkg/pi-coding-agent/dist/cli.js` | `pi` | Pi | pi | node |

Herdrel looks up `status.app` in the [program table](assets/programs.json).
An unknown reported identity is shown as supplied. Without a report,
Herdrel checks the foreground command (`foreground.argv`) → launch command
(`argv`) → foreground process name → `Shell`. It recognizes Herdr App shell
wrappers and known script names, including aliases. A generic script name
like `cli.js` may only identify the interpreter. Matches affect display only.
They never determine list membership, agent status or clipboard access.

To customize names, set `herdrel-programs-file` to the absolute path of a local
JSON file. You can reuse Herdr App's `programs.json` or write a small overlay.

```json
{"programs": {"claude": {"name": "Claude"}, "mycli": {"name": "My CLI", "match": ["my-cli"]}}}
```

Run `M-x herdrel-programs-reload` after editing the file. A nonempty `match`
list replaces the built-in aliases for that entry. Top-level `shells` and
`interpreters` arrays extend the defaults.

### Optional Configuration Examples

#### Floating child-frame popups & sound alerts

With popups enabled, Agents and Machines share a child frame by default.
Rules in `display-buffer-alist` take precedence even when a popup is open.
Press `q` to close it or `n` to start a terminal. Herdrel
returns focus to the parent frame before asking for launch details.
On text terminals the overviews open in ordinary windows.

```elisp
(setopt herdrel-ui-popup-child-frame t
        herdrel-open-terminal-display 'same-window
        herdrel-notify-sound t
        ;; Set non-nil to also play sound when focused on the terminal:
        herdrel-notify-sound-when-visible nil)
```

#### Side-window placement (`display-buffer-alist`)

```elisp
(add-to-list 'display-buffer-alist
             '("\\*herdrel-agents\\*"
               (display-buffer-in-side-window)
               (side . left) (window-width . 0.35)))
```

#### Writable remote editing via TRAMP

You can start remote terminals directly from Machines without TRAMP.
Add a mapping to edit remote files and infer a machine from a TRAMP buffer.

```elisp
;; Machines listed here sync `default-directory' to TRAMP and open writable
;; buffers in `herdrel-find-file'. Unlisted machines stay safely read-only
;; via Core `file.read' without triggering TRAMP.
(setopt herdrel-machine-tramp-alist
        '(("devbox" . "/ssh:devbox:")
          ("gpu"    . "/ssh:user@gpu.internal:")))
```

With this mapping, running `M-x herdrel-run` from a file under
`/ssh:devbox:/srv/app/` selects the Core machine `devbox`. Only the machine
is inherited. The remote terminal starts in its usual directory. If no
mapping matches the TRAMP prefix, or several machines match, Herdrel asks
you to choose. It never registers a new machine.

#### Ecosystem notes

- **Vertico / Marginalia / Orderless / Embark**: `herdrel-switch` registers completion category `herdrel-terminal` with `group-function` and `affixation-function`.
- **Evil**: Configured lazily via `with-eval-after-load 'evil` (zero hard dependency). Preserves `j`/`k`/`G`/`?` in `*herdrel-agents*` and `*herdrel-machines*` (`D` kill, `gr` refresh, `gG` filter group, `g?`/`H` menu), guards terminal hidden/streaming cursors from `evil-refresh-cursor`, and opens `herdrel-compose-mode` in `insert` state. Set `(setopt herdrel-evil-setup nil)` to opt out.

## Writing your own commands

Load `(require 'herdrel)` for the examples below. See the
[function layers](docs/function-layers.md) for individual modules,
argument lists and compatibility notes.

### Wrap editor context delivery

`herdrel-send-buffer-context` is a non-interactive Lisp function. Supply a
terminal address with `:target` or let it use the unique project agent.
If the target is ambiguous, it signals a user error without prompting.

```elisp
(defun my-paste-reference ()
  "Paste a reference to the selection or current line."
  (interactive)
  (herdrel-send-buffer-context :content 'reference :delivery 'paste))

(defun my-explain-code ()
  "Draft a question about the selection or current line."
  (interactive)
  (herdrel-send-buffer-context :content 'code :delivery 'compose
                               :instruction "Explain this code."))
```

Use `:beg` and `:end` together for an explicit range. Content can be
`reference`, `file`, `raw` or `code`. Delivery can be `paste`, `submit`,
`compose` or `new`. Code paths default to the target directory.
`herdrel-send-region` uses `:path-base 'project` to preserve its existing
format and still asks for the terminal before the optional instruction.

### Use the current buffer or supply all arguments

A key binding, `M-x` and `call-interactively` all run the command's
`interactive` form. For example, `herdrel-send` uses the terminal at
point in Agents/List or the current terminal buffer. It asks you to pick
a terminal elsewhere. Commands capture the selection before dismissing
a popup. An ordinary overview window stays open.

A direct Lisp call skips the `interactive` form. For `herdrel-run`,
the arguments are machine, group, working directory and command.

```elisp
;; Use the current buffer and the usual launch prompts.
(call-interactively #'herdrel-run)

;; Start a shell in the default directory on devbox, in group ops.
(herdrel-run "devbox" "ops")

;; Specify the remote directory and command as well.
(herdrel-run "devbox" "ops" "/srv/app" "codex")
```

### Fix one launch argument and ask for the rest

Use `herdrel-read-run-args` to fix one or more launch values and let
Herdrel collect the rest. This command skips the command prompt while
keeping the usual machine, group and directory behavior.

```elisp
(defun my-herdrel-claude ()
  (interactive)
  (apply #'herdrel-run (herdrel-read-run-args :line "claude")))
```

The keywords are `:machine`, `:group`, `:cwd` and `:line`. Explicit `nil`
selects local execution, no group, the default directory or the default
shell respectively. A prefix argument overrides inference for omitted
fields only. Pass `:prompt-all nil` to ignore the prefix.

### Read the current terminal or the selected row

`(herdrel-current-terminal)` returns the address of the current Herdrel
terminal buffer. To ask elsewhere, use
`(or (herdrel-current-terminal) (herdrel-read-terminal))`.

`herdrel-machine-at-point` and `herdrel-group-at-point` return the
[launch defaults](#start-or-duplicate-a-terminal) for the current view.
A machine of `'local` means local execution. A `nil` result means the
view supplies no default for that field.

For custom Agents/List bindings, `(herdrel-terminal-at-point)` returns
the address on a terminal or sub-agent row. It returns `nil` on headings,
blank lines and outside the overview. Guard the address before querying
the cache, since a nil address would select all terminals.

```elisp
(when-let* ((address (herdrel-terminal-at-point)))
  (car (herdrel-terminals :address address)))
```

### Start a terminal with a draft

Capture the region before launching, while the source buffer is current.
Pass the new terminal's address and the draft to `herdrel-compose`. Edit
the prompt and press `C-c C-c` when ready to send.

```elisp
(defun my-herdrel-run-with-region ()
  (interactive)
  (let* ((draft (when (use-region-p)
                  (concat (herdrel-format-region-context
                           (region-beginning) (region-end))
                          "\n\n")))
         (result (call-interactively #'herdrel-run)))
    (when draft
      (herdrel-compose (car result) draft))))
```

An explicit draft takes precedence over an active region. If the target's
Compose buffer already contains text, the new draft opens separately.

### Query cached terminals from Lisp

Use `(require 'herdrel-core)` for the [non-interactive API](herdrel-core.el)
or `(require 'herdrel)` for the full package. If you previously loaded only
`herdrel-session` for terminal operations, switch to `herdrel-core`.

`herdrel-terminals` returns a list of records in snapshot order. Use
`:live t` for running terminals or `:address "box/t1"` for a single
address. The filters can be combined. An empty result or unavailable
cache returns `nil`. Treat the records as read-only.

```elisp
(dolist (record (herdrel-terminals :live t))
  (when (herdrel-terminal-field record 'unread)
    (message "%s finished a turn in %s"
             (herdrel-terminal-field record 'address)
             (herdrel-terminal-field record 'cwd))))
```

`herdrel-terminal-field` supports the ten shared [text fields](#terminal-fields)
and five additional queries. `status` returns a derived status string,
`raw-status` the reported state and `seen-turn` the last seen turn number.
Missing values return `nil`. The boolean fields are `pinned` and `unread`.
The latter is true when the derived status is `"done"`. The overview
renders `pin` and `status` using its own symbols and faces.

### Set terminal fields from Lisp

`herdrel-terminal-set-field` takes an address, a field symbol and a value.
An address must be a local identifier such as `t1` or a qualified address
such as `devbox/t1`. Empty or malformed addresses fail before any write.
Read a field from a cached record and write to its terminal address.
The [field reference](docs/function-layers.md#terminal-fields) explains
when changes become visible and how each field is stored.

```elisp
(herdrel-terminal-set-field "devbox/t1" 'group "backend")
(herdrel-terminal-set-field "devbox/t1" 'name "review")
(herdrel-terminal-set-field "devbox/t1" 'pinned t)
(herdrel-terminal-set-field "devbox/t1" 'unread nil)
```

Use a string for `group` or `name`. An empty string or `nil` clears group
membership or the display name override. Use `t` or `nil` for `pinned` and
`unread`. Marking unread requires a completed turn. Marking read acknowledges
the current cached turn, even without an attached buffer. Other fields are
read-only.

### Launch a Core template from Lisp

Use `M-x herdrel-run-template` (or `t` in Agents) to select a template.
For a scripted launch, pass its name and optional task to the same
terminal creation function:

```elisp
(herdrel-create-terminal :template "reviewer"
                         :cwd "/srv/app"
                         :task "Review src/main.rs")
```

Use a template installed on the target machine. Core resolves the first
argument as a template name and can run it as a program if no template
matches. Core combines the template body and task and waits for readiness.
If Core reports that delivery failed, Herdrel warns and opens the terminal
without resending. For ordinary `:line` or `:argv` launches, `:task` still
sends text after attachment.

### Custom hook on agent status transitions

```elisp
(add-hook 'herdrel-status-change-hook
          (lambda (addr _old new _rec)
            (when (member new '("blocked" "error"))
              (message "Herdr agent %s needs attention (%s)" addr new))))
```

### Connecting to a separate isolated Core session

By default, `herdrel` inherits your environment and shares the `default` Core session with Herdr App and `hc`. To try `herdrel` in an isolated session:

```elisp
(let ((process-environment (cons "HC_SESSION=herdrel-sandbox" process-environment)))
  (herdrel-connect))
```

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

## Technical Highlights

- **Session ownership** — Herdr Core owns PTYs and processes. Herdrel maps terminals to Emacs buffers and respects `display-buffer-alist` for window placement.
- **Multiplexed transport** — One long-lived `hc connect` pipe carries JSON-RPC on channel 0, with separate channels for events and terminal streams.
- **Native JSON-RPC** — Herdrel subclasses Emacs's built-in `jsonrpc-connection` in Emacs Lisp to work with Core's binary framing.
- **Flow control** — Herdrel drains terminal output in bounded FIFO batches, yields to the Emacs event loop, and returns `CREDIT` only after the renderer consumes the bytes.
- **Terminal rendering** — [Ghostel](https://github.com/dakra/ghostel) renders each buffer with `libghostty-vt` without a local subprocess per terminal. When supported by Core, Herdrel sends terminal-generated replies separately from keystrokes using `AUTOMATIC_INPUT`.
- **Agent status** — Herdrel tracks OSC 7501 status reports and turn counters from Core without parsing terminal text.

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
