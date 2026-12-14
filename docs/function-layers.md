# Herdrel function layers

**`herdrel-run` is a general Emacs command. `herdrel-create-terminal` is
the underlying capability.** Agents, List and Machines bind `n` directly
to `herdrel-run`. Only actions that depend on a particular view, such as
folding a section, need their own UI command.

See the [README](../README.md) for bindings and the
[architecture guide](../ARCHITECTURE.md) for connection and VT lifetimes.

## Module boundaries

`(require 'herdrel)` loads the full package. Each module below can also
be loaded directly. The dependency chain for the overviews is
`herdrel-ui` → `herdrel-commands` → `herdrel-core` → `herdrel-session`.

| Module | Responsibility | Examples |
| --- | --- | --- |
| [Session](../herdrel-session.el) | Maintain the connection, subscriptions, caches, buffer registry and recovery. Some connection and refresh functions are also commands. | `herdrel-connect`, `herdrel-refresh-machines` |
| [Core](../herdrel-core.el) | Execute operations with explicit inputs. Creation and attachment also display VT buffers. | `herdrel-create-terminal`, `herdrel-terminal-set-field` |
| [Commands](../herdrel-commands.el) | Resolve buffer and row context, read arguments, confirm actions and report results. Loads independently of the overview UI. | `herdrel-run`, `herdrel-set-group` |
| [UI](../herdrel-ui.el) | Open and render overviews, define keymaps and menus, and manage view state. | `herdrel-agents`, `herdrel-machines`, `herdrel-ui--agents-toggle-fold` |
| [Extras](../herdrel-extras.el) | Integrate with projects, regions, drafts, bookmarks, desktop sessions, notifications and Evil. Loads Core and UI. | `herdrel-project-run`, `herdrel-compose` |

Session uses [Transport](../herdrel-transport.el) for framing,
[RPC](../herdrel-rpc.el) for requests, [State](../herdrel-state.el) for
cached records and event updates, and [VT](../herdrel-vt.el) for Ghostel
attachment and terminal I/O.

## Choosing an entry point

- **Explicit operations.** Load `herdrel-core` to query terminals, write
  fields and manage resources from Lisp. Callers supply the target and
  values. These operations work independently of the selected overview row.
- **Commands and custom bindings.** Load `herdrel-commands`. Invoking a
  command through a key, `M-x` or `call-interactively` runs its `interactive`
  form. A direct Lisp call skips that form. Confirmations in the function
  body still apply, for example in `herdrel-kill`.
- **Overviews.** Load `herdrel-ui`. `herdrel-agents` and `herdrel-list`
  share a buffer and keymap. List includes non-agents by default.
  `herdrel-machines` opens the remote machine table. The `herdrel-ui--`
  commands are internal to these views.

## Core operations

The table lists the public functions in [herdrel-core.el](../herdrel-core.el)
by task. The field reader comes from [herdrel-state.el](../herdrel-state.el),
which loads with Core.

| Task | Functions |
| --- | --- |
| Query terminals and read fields | `herdrel-terminals`, `herdrel-terminal-field` |
| Write terminal fields | `herdrel-terminal-set-field` |
| Launch and attach | `herdrel-create-terminal`, `herdrel-open-terminal`, `herdrel-list-templates` |
| Send input or interrupt | `herdrel-send-text`, `herdrel-interrupt-terminal` |
| End a program or remove a finished record | `herdrel-kill-terminal`, `herdrel-remove-terminal` |
| Read and manage groups | `herdrel-groups`, `herdrel-group-names`, `herdrel-group-create`, `herdrel-group-rename`, `herdrel-group-delete` |
| Manage machines | `herdrel-add-machine`, `herdrel-connect-machine`, `herdrel-rename-machine`, `herdrel-remove-machine` |
| Read and upload files | `herdrel-read-file-via-core`, `herdrel-put-local-file`, `herdrel-put-bytes` |
| Run a command and collect output | `herdrel-exec-via-core` |

### Terminal fields

`herdrel-terminals` returns a list of cached records, optionally filtered
by `:address` or `:live`. Read from a **record** and write to an **address**.
For example, this function pins a known terminal if it is currently unpinned.

```elisp
(require 'herdrel-core)

(defun my-herdrel-pin (address)
  (when-let* ((record (and address (car (herdrel-terminals :address address)))))
    (unless (herdrel-terminal-field record 'pinned)
      (herdrel-terminal-set-field address 'pinned t))))
```

Treat records as read-only. To observe a label change, query the cache
again after Core delivers the update. Group membership is available from
the cached document as soon as the document write succeeds.

| Field | Value | Effect |
| --- | --- | --- |
| `name` | String or nil | Set the display name override. Clearing it reveals the underlying name. |
| `group` | String or nil | Move the terminal to a group, creating it if needed. Write the document before updating the derived label. |
| `pinned` | t or nil | Set or clear the shared `herdr.pinned` label. |
| `unread` | t or nil | Write the previous turn for unread or the current turn for read to `herdr.seen`. Marking unread requires a completed turn. |

An empty string or nil clears a name override or group membership. Unknown
fields, read-only fields and invalid value types signal `user-error`.
The `unread` query reflects the derived status. An agent reporting
`working`, `blocked` or `error` keeps that status even after a seen-turn change.

The individual functions `herdrel-rename-terminal`, `herdrel-terminal-set-group`,
`herdrel-set-pinned` and `herdrel-mark-unread` remain available.

### Registering a machine

In Machines, `a` runs `herdrel-machine-add` and asks for an SSH target and
optional name. With a prefix argument it also asks for the connection
method, remote session and temporary flag. Lisp callers can use
`herdrel-add-machine` directly. Supply exactly one connection method.

```elisp
(herdrel-add-machine "devbox")
(herdrel-add-machine nil :via "ssh -i ~/.ssh/work user@host"
                     :name "lab" :session "work" :temporary t)
```

For Via, pass nil as the target and supply a name. Omitting `:session`
uses the remote default. The temporary flag labels a short-lived machine
for clients. Use `herdrel-remove-machine` to forget it.

## Context and prompts

Load `herdrel-commands` to build an interactive command without loading
the overview UI. Context helpers read the current buffer without prompting.

| Function | Result |
| --- | --- |
| `herdrel-current-terminal` | The VT buffer’s address, or nil outside a VT. A different Core signals a user error. |
| `herdrel-current-machine` | A remote name, the symbol `local`, or nil for an unknown or ambiguous TRAMP mapping. A VT address takes priority. |
| `herdrel-current-directory` | In a VT, the cached foreground directory, then the launch directory, then nil. Elsewhere, `default-directory` with any TRAMP prefix removed. |

Custom bindings can inspect the overview without prompting or falling back
to the current VT. Each function returns nil when its value is unavailable.

| Function | Value at point |
| --- | --- |
| `herdrel-terminal-at-point` | Terminal address on an Agents/List row, including sub-agents. |
| `herdrel-machine-at-point` | Remote name on a Machines row. In Agents by machine, a row or heading supplies a remote name or the symbol `local`. |
| `herdrel-group-at-point` | Group name on a row or heading in Agents by group. |

The six readers ask for one value each. `herdrel-read-terminal` returns an
address and `herdrel-read-template` returns a template name. For launch
arguments, `herdrel-read-machine` returns nil for local execution,
`herdrel-read-group` preserves an empty string, and `herdrel-read-command`
returns nil for the default shell. `herdrel-read-directory` uses a local
directory picker or accepts a raw path for an explicit remote machine.
An empty remote path returns nil. Callers decide which prompts to skip.

## Launching a terminal

The interactive form of `herdrel-run` calls `herdrel-read-run-args`.
This public reader returns `(MACHINE GROUP CWD LINE)` for use with
`apply`. Explicit keywords, including nil values, skip their prompts.
It captures the overview defaults before dismissing a Herdrel popup.
An ordinary overview buffer stays open. The `:prompt-all` option defaults
to the current prefix argument and skips machine and group inference
for omitted fields.

| Context | Machine | Group |
| --- | --- | --- |
| Agents/List by priority | Ask | Ask |
| Agents/List by group | Ask | Use the selected group or ask if absent |
| Agents/List by machine | Use the selected machine or ask if absent | Ask |
| Machines | Use the selected row. Without a row, `n` signals a user error. | Ask |
| VT | Use the terminal's machine | Ask |
| TRAMP | Use a unique machine mapping or ask | Ask |
| Ordinary local buffer | Local | Ask |

Outside overviews, setting `herdrel-run-inherit-machine` to nil defaults
to local execution. A prefix argument still asks for the machine.
In Agents/List, a terminal row uses its own value for the active grouping,
including pinned rows. The Pinned heading and blank lines supply no defaults.

The `herdrel-run` prompt order is machine → group → working directory (local
only) → command. An empty group leaves the terminal ungrouped. An empty
command starts the default shell. Duplication has its own rules. It preserves
an empty source group and stops if neither the foreground nor the launch
directory is available.

For example, a custom binding can prompt for inputs or supply them directly.

```elisp
;; Ask for inputs using the current buffer's context.
(call-interactively #'herdrel-run)

;; Ask for missing values, always launching a shell without a group.
(apply #'herdrel-run (herdrel-read-run-args :group nil :line nil))

;; Use exactly these launch values. No launch prompts or machine inference.
(herdrel-run "devbox" "backend" "/srv/app" "codex")
```

In the Core module, `herdrel-create-terminal`
collects window dimensions and display facts, calls `terminal.run`, optionally
assigns a group, opens the terminal and optionally sends an initial task.
It returns `(ADDRESS . BUFFER)`. A Lisp call still opens a view.

`herdrel-open-terminal` reuses or attaches a VT buffer,
displays the buffer and handles focus and seen state. It also serves
`herdrel-switch`, `herdrel-attach` and `herdrel-observe`. These are reusable
Emacs operations with display effects. Core owns the process independently
of whether a window displays it.

`herdrel-run` expands local working directories against `default-directory`
and passes remote paths through. `herdrel-create-terminal` passes `:cwd`
unchanged. Use an absolute path on the target machine for a predictable
location.

### Other launch commands

| Entry | How it launches |
| --- | --- |
| `herdrel-duplicate` | Agents/List `N` or `M-x` in a VT selects the source. The command inherits its machine, group and directory and reads a new command. |
| `herdrel-run-template` | Reads a template name, directory, task and group. `herdrel-create-terminal` passes the template name and optional task in the argument vector. Herdr Core handles the first message. |
| `herdrel-project-run` | Uses the project root, optionally groups by project name and reads a command if needed. For TRAMP roots, resolves the remote machine or asks for one and passes the remote path to Core. |
| `herdrel-project-run-agent` | Calls `herdrel-project-run` with the configured agent command unless a prefix requests a prompt. |

## Commands and capabilities

The following tables omit the common `herdrel-` prefix.

| General command | Functions it uses | Command responsibilities |
| --- | --- | --- |
| `send`, `interrupt` | `send-text`, `interrupt-terminal` | Resolve the target, read text when needed and report success |
| `kill`, `rm` | `kill-terminal`, `remove-terminal` | Confirm termination including live children, or select a finished record for removal |
| `rename`, `mark-unread-command` | `terminal-set-field` | Collect the new name or select the target |
| `toggle-pin` | `terminal-pinned-p`, `terminal-set-field` | Determine the next value |
| `group-new`, `group-rename-command`, `group-remove` | `group-create`, `group-rename`, `group-delete` | Read names and confirm deletion |
| `set-group` | `terminal-set-field` | Select a terminal and group, allowing an empty group |
| `machine-add`, `machine-connect` | `add-machine`, `connect-machine` | Read connection details or select a machine |
| `machine-rename`, `machine-rm` | `rename-machine`, `remove-machine` | Read the new name or confirm removal |
| `send-region`, `put-file` | `format-region-context`, `send-text`, `put-local-file`, `put-bytes` | Read a region or file and decide what to send |
| `diff`, `find-file` | `exec-via-core`, `read-file-via-core`, `tramp-path` | Choose the file access path and present the result |

The UI module installs overview bindings when Evil loads. The header and
opening message show `g?` for the menu in Evil normal and motion states,
where `?` searches backward. In plain Emacs, `?` opens the menu.

Local keys, Evil and Transient share general commands with `M-x`.
Agents `S` runs `herdrel-send`. Its interactive form resolves the row or
current VT before asking for a target. Machines `c` runs
`herdrel-machine-connect` on the selected machine. Explicit Lisp arguments
bypass selection.

Commands capture the address before leaving a popup to collect input.
This prevents a VT in the parent frame from replacing the original target.
Operations such as pinning stay in the overview. A diff with no changes
leaves the popup open. Ordinary overview windows are never dismissed by
the popup helper.

### Drafting prompts

`herdrel-compose` in Extras accepts an optional address and draft string.
It returns the displayed buffer and leaves sending to `herdrel-compose-send`.
With no draft, it formats the active region if present. A custom launcher
can [capture the region before opening a terminal](../README.md#optional-configuration-examples)
and pass the resulting string to `herdrel-compose`.

### Commands tied to a view

| View | Current commands | Context they consume |
| --- | --- | --- |
| Agents/List | `ui--agents-open`, `ui--agents-toggle-fold` | A section heading folds or expands. RET on a terminal opens it. |
| Agents/List | `ui--agents-toggle-sort`, `ui--agents-toggle-all`, `ui--agents-toggle-finished`, `ui--agents-filter-group` | Buffer-local display options and the overview renderer |
| Agents/List | `ui--agents-refresh` | Refresh the named overview or defer rendering while hidden |
| Compose | `compose-change-target`, `compose-send`, `compose-cancel` | Draft contents, target, Core identity and draft lifetime |

Agents row and filter commands check the mode before reading input or
changing view state. The renderer also checks the mode before replacing
buffer contents. Background refresh looks up the named overview and
checks its mode independently of the calling buffer.

Agents `o` uses `herdrel-observe`, prompting when no terminal is selected.
Machines `g` runs `herdrel-refresh-machines`, which refreshes the cache and
notifies views. Agents, List and Machines use `herdrel-ui--display-buffer` to
share a popup when `herdrel-ui-popup-child-frame` is enabled on a graphical
display. In each view, `q` calls `herdrel-ui--quit-window` to dismiss the
popup or call Emacs's `quit-window` in an ordinary window.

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
