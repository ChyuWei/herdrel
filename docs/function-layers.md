# Herdrel function layers

[Layer responsibilities](#layer-responsibilities) · [Terminal fields](#terminal-fields) ·
[Context and prompts](#context-and-prompts) · [Launch defaults](#launching-a-terminal) ·
[Command reference](#command-reference) · [Compatibility](#compatibility-for-lisp-configurations)

## Layer responsibilities

**General commands can use the current buffer without requiring an overview.**
For example, `M-x herdrel-run` works in a source file, a terminal, or a
machine list. Each buffer supplies different launch defaults.

| Layer | What it can use | What it does when you press `n` in Machines |
| --- | --- | --- |
| [Core](#core-operations) | Explicit arguments, Core state and the display environment needed to attach a terminal | `herdrel-create-terminal` creates the terminal and displays its buffer. |
| [Interactive](#interactive-commands) | Buffer, point, region, project, TRAMP, user options, prefix argument and minibuffer input | `herdrel-run` gets the machine from the row and asks for the group and command. |
| [UI](#view-specific-commands) | Mode, rows, headings, grouping, folds, keymaps and popup windows | The Machines keymap binds `n` directly to `herdrel-run`. |

Both general and view-specific commands use Emacs's `interactive` form.
The distinction is whether the operation needs a particular view. Starting
a terminal works across buffers. Folding an Agents section needs that view.

Load `herdrel` for the full package. For a smaller dependency, load
[herdrel-core](../herdrel-core.el) for explicit operations or
[herdrel-commands](../herdrel-commands.el) for commands and readers.
[herdrel-ui](../herdrel-ui.el) adds the overviews. [herdrel-extras](../herdrel-extras.el)
adds project, region, Compose and other editor workflows.

[Session](../herdrel-session.el) manages connections, subscriptions, caches
and recovery for all three layers. See the [architecture guide](architecture.md)
for transport, RPC, state and terminal lifetimes.

## Core operations

Use these functions when the caller knows the target and values. They
do not prompt or select a target from the row at point.

| Task | Public functions |
| --- | --- |
| Query cached terminals | `herdrel-terminals`, `herdrel-terminal-field`, [`herdrel-terminal-label`](configuration.md#reading-terminal-labels) |
| Write terminal fields | `herdrel-terminal-set-field` |
| Build outgoing labels without sending a request | [`herdrel-build-labels`](configuration.md#custom-terminal-labels) |
| Launch and attach | `herdrel-create-terminal`, `herdrel-open-terminal`, `herdrel-list-templates` |
| Send input or interrupt | `herdrel-send-text`, `herdrel-interrupt-terminal` |
| End a program or remove a finished record | `herdrel-kill-terminal`, `herdrel-remove-terminal` |
| Read and manage groups | `herdrel-groups`, `herdrel-group-names`, `herdrel-group-create`, `herdrel-group-rename`, `herdrel-group-delete` |
| Manage machines | `herdrel-add-machine`, `herdrel-connect-machine`, `herdrel-rename-machine`, `herdrel-remove-machine` |
| Read and upload files | `herdrel-read-file-via-core`, `herdrel-put-local-file`, `herdrel-put-bytes` |
| Execute a command and collect output | `herdrel-exec-via-core` |

**Display effects.** `herdrel-create-terminal` uses the selected window's
dimensions and frame display settings, passes `:cwd` to Core without
redundant trailing slashes, and returns `(ADDRESS . BUFFER)`. It calls `herdrel-open-terminal`, which
attaches or reuses a VT buffer, displays it and returns the buffer.
Closing a window leaves the program running.

### Terminal fields

Read from a **record** and write to an **address**. `herdrel-terminals`
returns a list in snapshot order. Use `:live t` to filter by state and
`:address` to select one terminal. A nil address selects all terminals,
so guard a possibly missing address before taking the first record.

```elisp
(require 'herdrel-core)

(defun my-herdrel-pin (address)
  (when-let* ((record (and address (car (herdrel-terminals :address address)))))
    (unless (herdrel-terminal-field record 'pinned)
      (herdrel-terminal-set-field address 'pinned t))))
```

[State](../herdrel-state.el) provides `herdrel-terminal-field`. Treat its
input records as read-only. Query the cache again after Core delivers a
label change. The group document cache updates on a successful write.
`herdrel-groups` returns stored groups. `herdrel-group-names` includes
those names and any additional groups resolved from live terminals.

| Writable field | Accepted values | Effect |
| --- | --- | --- |
| `name` | String or `nil` | Set the display name override. Clearing it reveals the underlying name. |
| `group` | String or `nil` | Move the terminal, creating the group if needed. Write the document before the derived label. |
| `pinned` | `t` or `nil` | Set or clear `herdr.pinned`. |
| `unread` | `t` or `nil` | Set `herdr.seen` to the previous turn for unread or the current turn for read. |

An empty string or `nil` clears a name override or group membership.
Marking unread requires a completed turn. A reported `working`, `blocked`
or `error` status still takes precedence in the unread query.
Invalid addresses, unsupported fields and invalid value types signal
`user-error`. The individual functions `herdrel-rename-terminal`,
`herdrel-terminal-set-group`, `herdrel-set-pinned` and `herdrel-mark-unread`
remain available.

### Registering a machine

Supply either an SSH target or a Via command. Via requires a name and
a nil target. Omitting `:session` uses the remote default. A temporary
machine stays registered until removed.

```elisp
(herdrel-add-machine "devbox")
(herdrel-add-machine nil :via "ssh -i ~/.ssh/work user@host"
                     :name "lab" :session "work" :temporary t)
```

## Interactive commands

A key binding, `M-x` or `call-interactively` runs the command's
`interactive` form to collect arguments. A direct Lisp call skips that
form. The function body still runs, including any confirmation in
`herdrel-kill` or local path expansion in `herdrel-run`.

```elisp
(require 'herdrel-commands)

;; Use the same context and prompts as M-x herdrel-run.
(call-interactively #'herdrel-run)

;; Fix the command and collect only the remaining launch arguments.
(defun my-herdrel-claude ()
  (interactive)
  (apply #'herdrel-run (herdrel-read-run-args :line "claude")))

;; Supply all four values without prompting.
(herdrel-run "devbox" "backend" "/srv/app" "codex")
```

### Context and prompts

**Current buffer** helpers describe where the command runs. **At point**
helpers describe the selected overview row or heading. Neither family
prompts. A missing row value returns `nil`.

| Source | Public helper | Result |
| --- | --- | --- |
| VT buffer | `herdrel-current-terminal` | Terminal address, or `nil` outside a VT. A different Core signals an error. |
| VT or TRAMP | `herdrel-current-machine` | VT machine first, otherwise a unique TRAMP mapping. Returns `'local` for local execution and `nil` for an unresolved mapping. |
| Working directory | `herdrel-current-directory` | VT foreground directory, then launch directory, then `nil`. Elsewhere, `default-directory` without the TRAMP prefix. |
| Agents/List terminal row | `herdrel-terminal-at-point` | Address in any grouping, including sub-agents. |
| Machines or Agents/List by machine | `herdrel-machine-at-point` | Selected remote name or `'local` for a known local target. |
| Agents/List by group | `herdrel-group-at-point` | Selected group, if any. |
| Project in Extras | `herdrel-project-root`, `herdrel-project-name` | Project root and its directory name. |
| Region in Extras | `herdrel-format-region-context` | Selected code with file name and line range. |

For example, in Agents by priority, `herdrel-machine-at-point` returns
`nil` even on a remote terminal. To inspect that terminal regardless of
grouping, use `herdrel-terminal-at-point` and query its record. A Machines
row supplies a machine only. The list buffer's `default-directory` does
not tell you the remote machine's working directory.

For individual prompts, use `herdrel-read-terminal`, `herdrel-read-machine`,
`herdrel-read-group`, `herdrel-read-directory`, `herdrel-read-command` or
`herdrel-read-template`. The machine reader returns `nil` for a local
choice. The directory reader accepts a raw remote path when given a
remote machine explicitly.

### Launching a terminal

`herdrel-read-run-args` returns `(MACHINE GROUP CWD LINE)` in prompt
order. The table compares launches with `herdrel-run-inherit-machine`
enabled and no prefix. **Local only** means ask for a directory when
the chosen machine is local and use Core's default directory otherwise.

| Context | Machine | Group | CWD | Line |
| --- | --- | --- | --- | --- |
| Agents/List by priority | Ask | Ask | Local only | Ask |
| Agents/List by group | Ask | Selected group or ask | Local only | Ask |
| Agents/List by machine | Selected machine or ask | Ask | Local only | Ask |
| Machines | Selected remote machine | Ask | Core default | Ask |
| VT | Terminal's machine | Ask | Local only | Ask |
| TRAMP | Unique mapping or ask | Ask | Local only | Ask |
| Ordinary local buffer | Local | Ask | Ask | Ask |
| Duplicate (`N` in Agents/List) | Source machine | Source group, even if empty | Source directory | Ask |

- **Explicit values win.** Supply `:machine`, `:group`, `:cwd` or `:line`
  to skip that prompt. Explicit `nil` means local execution, no group,
  Core's default directory or the default shell, respectively.
- **Prefix arguments.** `:prompt-all` defaults to `current-prefix-arg`.
  With `C-u`, omitted machine and group values are always requested.
  The directory prompt still depends on the chosen machine.
- **Overview selection.** Pinned rows use their own machine or group.
  The Pinned heading and blank lines supply neither. Machines requires
  a row unless the caller supplies a machine or requests a prompt.
- **Outside overviews.** Setting `herdrel-run-inherit-machine` to `nil`
  defaults to local execution. `herdrel-run` expands local paths against
  `default-directory` and passes remote paths through.
- **Duplication.** `herdrel-duplicate` has its own reader. It accepts a
  terminal row or VT and requires a known
  foreground or launch directory.

### Command reference

The middle column identifies the underlying Core operation. Context
helpers and minibuffer readers belong to the interactive layer.

| Interactive command | Core operation | Interactive behavior |
| --- | --- | --- |
| `herdrel-run` | `herdrel-create-terminal` | Collect the four launch arguments above. |
| `herdrel-duplicate` | `herdrel-create-terminal` | Select a source and ask for a new command. |
| `herdrel-run-template` | `herdrel-list-templates`, `herdrel-create-terminal` | Read a template, directory, task and group. Core delivers the first message. |
| `herdrel-switch`, `herdrel-attach`, `herdrel-observe` | `herdrel-open-terminal` | Use the row or prompt. Observe opens a read-only view. |
| `herdrel-next`, `herdrel-prev`, `herdrel-next-attention` | `herdrel-open-terminal` | Navigate live terminals or jump to one needing attention. |
| `herdrel-restore-group` | `herdrel-open-terminal` | Select a group and passively attach its live terminals. |
| `herdrel-send` | `herdrel-send-text` | Select a terminal and read text. |
| `herdrel-interrupt` | `herdrel-interrupt-terminal` | Select a terminal to interrupt. |
| `herdrel-kill` | `herdrel-kill-terminal` | Confirm termination, including live children. |
| `herdrel-rm` | `herdrel-kill-terminal`, `herdrel-remove-terminal` | Confirm and kill if running, then remove the finished record. |
| `herdrel-rename`, `herdrel-set-group` | `herdrel-terminal-set-field` | Read a display name or group. |
| `herdrel-toggle-pin`, `herdrel-mark-unread-command` | `herdrel-terminal-set-field` | Toggle pinning or mark the last turn unread. |
| `herdrel-group-new` | `herdrel-group-create` | Read the new group name. |
| `herdrel-group-rename-command` | `herdrel-group-rename` | Select the group and read its new name. |
| `herdrel-group-remove` | `herdrel-group-delete` | Confirm deletion. Terminals stay alive. |
| `herdrel-machine-add` | `herdrel-add-machine` | Read an SSH target and optional name. `C-u` adds method, session and temporary options. |
| `herdrel-machine-connect` | `herdrel-connect-machine` | Use the Machines row or ask for a machine. |
| `herdrel-machine-rename` | `herdrel-rename-machine` | Read a new machine name. |
| `herdrel-machine-rm` | `herdrel-remove-machine` | Confirm removal. Remote programs stay alive. |
| `herdrel-diff` | `herdrel-exec-via-core` | Display the terminal's Git diff. |
| `herdrel-find-file` | `herdrel-read-file-via-core` for unmapped remotes | Use Emacs for local and TRAMP files. Show Core file contents read-only. |

#### Editor workflows in Extras

| Interactive command | Core operation | Interactive behavior |
| --- | --- | --- |
| `herdrel-project-run` | `herdrel-create-terminal` | Use the project root and optionally group by project name. Resolve a TRAMP root to a remote machine or ask for one. |
| `herdrel-project-run-agent` | `herdrel-create-terminal` via `herdrel-project-run` | Use `herdrel-agent-command` or ask with a prefix. |
| `herdrel-send-context` | `herdrel-send-buffer-context` | Pick editor context, action and destination. |
| `herdrel-send-region` | `herdrel-send-buffer-context` | Format the active region and optionally prepend an instruction. |
| `herdrel-put-file` | `herdrel-put-local-file`, optionally `herdrel-send-text` | Upload a file and optionally insert its path. |

`herdrel-compose` opens an editable draft without sending. Pass a target
and draft string or let it format the active region. A custom launcher can
[capture the selection before launching](lisp.md#start-a-terminal-with-a-draft)
and pass the new address and text to `herdrel-compose`.

## View-specific commands

Agents and List share a buffer and keymap. `herdrel-list` includes
non-agents by default. `herdrel-machines` opens the remote machine table.
The views bind shared actions directly to general commands. For example,
`n` runs `herdrel-run` and `x` removes the selected kind of record.

| View | View-specific behavior |
| --- | --- |
| Agents/List | `RET` opens a terminal or folds a heading. `TAB` folds a section or helper tree. Sorting, filtering and rendering use buffer-local state. |
| Machines | The table tracks the machine cache. `g` calls `herdrel-refresh-machines` in Session, which notifies open views. |
| Compose | `herdrel-compose-change-target`, `herdrel-compose-send` and `herdrel-compose-cancel` act on the current draft. |

Internal `herdrel-ui--` commands handle view actions such as folding.
Use the public commands in custom bindings. The overview header shows
the active menu key, `?` in Emacs or `g?` in Evil normal and motion states.

On graphical displays, `herdrel-ui-popup-child-frame` enables a shared
popup. User rules in `display-buffer-alist` take precedence. Launch
commands capture row defaults before closing the popup and prompting
in the parent frame. Ordinary overview windows stay open. In both
views, `q` dismisses the popup or calls `quit-window`.

## Compatibility for Lisp configurations

- `herdrel-agents-run` is an obsolete wrapper around interactive
  `herdrel-run`. It accepts the old optional `prompt-all` argument and
  now uses the same buffer defaults as `herdrel-run` outside Agents/List.
  Use `(call-interactively #'herdrel-run)` to keep interactive selection.
  Calling `(herdrel-run)` directly starts a local shell.
- `herdrel-machines-run-on` and `herdrel-agents-observe` retain their
  row-only behavior. Both do nothing without a selected row. The current
  keymaps bind the general commands directly.
- Direct Lisp calls to `herdrel-duplicate`, `herdrel-run-template` and
  `herdrel-find-file` require explicit arguments. Examples follow below.
- Load `herdrel-core` for terminal operations previously loaded through
  `herdrel-session`. Load `herdrel-commands` for convenience accessors
  such as `herdrel-terminal-cwd` and `herdrel-terminal-group`, or use
  `herdrel-terminal-field` directly from State.

```elisp
(herdrel-duplicate "devbox/t1" "codex")
(herdrel-run-template "review" "/srv/app" "Review the diff" "ops")
(herdrel-find-file "devbox/t1" "README.md")
```
