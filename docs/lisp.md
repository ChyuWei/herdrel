# Writing your own commands

Load `(require 'herdrel)` for the examples below. See the
[function layers](function-layers.md) for individual modules,
argument lists and compatibility notes.

## Wrap editor context delivery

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
`compose`, `new` or `run`. Code paths default to the target directory.
`herdrel-send-region` uses `:path-base 'project` to preserve its existing
format and still asks for the terminal before the optional instruction.

For `run`, pass `:run-args` in the same order as `herdrel-run`
(machine, group, directory, command). Omit `:target`. The function returns
the formatted text before the [readiness check and submission](context.md#run-a-new-agent)
finish.

```elisp
(herdrel-send-buffer-context :content 'raw :delivery 'run
                             :run-args (list nil "dev" "/srv/app/" "pi"))
```

## Use the current buffer or supply all arguments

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

## Fix one launch argument and ask for the rest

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

## Read the current terminal or the selected row

`(herdrel-current-terminal)` returns the address of the current Herdrel
terminal buffer. To ask elsewhere, use
`(or (herdrel-current-terminal) (herdrel-read-terminal))`.

`herdrel-machine-at-point` and `herdrel-group-at-point` return the
[launch defaults](usage.md#start-or-duplicate-a-terminal) for the current view.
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

## Start a terminal with a draft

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

## Query cached terminals from Lisp

Use `(require 'herdrel-core)` for the [non-interactive API](../herdrel-core.el)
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

`herdrel-terminal-field` supports the ten shared [text fields](configuration.md#terminal-fields)
and five additional queries. `status` returns a derived status string,
`raw-status` the reported state and `seen-turn` the last seen turn number.
Missing values return `nil`. The boolean fields are `pinned` and `unread`.
The latter is true when the derived status is `"done"`. The overview
renders `pin` and `status` using its own symbols and faces.

## Set terminal fields from Lisp

`herdrel-terminal-set-field` takes an address, a field symbol and a value.
An address must be a local identifier such as `t1` or a qualified address
such as `devbox/t1`. Empty or malformed addresses fail before any write.
Read a field from a cached record and write to its terminal address.
The [field reference](function-layers.md#terminal-fields) explains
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

## Launch a Core template from Lisp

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

## Custom hook on agent status transitions

```elisp
(add-hook 'herdrel-status-change-hook
          (lambda (addr _old new _rec)
            (when (member new '("blocked" "error"))
              (message "Herdr agent %s needs attention (%s)" addr new))))
```

## Connecting to a separate isolated Core session

By default, `herdrel` inherits your environment and shares the `default` Core session with Herdr App and `hc`. To try `herdrel` in an isolated session:

```elisp
(let ((process-environment (cons "HC_SESSION=herdrel-sandbox" process-environment)))
  (herdrel-connect))
```
