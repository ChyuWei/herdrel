# Troubleshooting

## Run Herdrel Doctor

Run **`M-x herdrel-doctor`**, use **`C-c h D`** with the example prefix,
or press **`D`** in **`herdrel-menu`**.
Press **`g`** to refresh, **`w`** to copy a report for an issue, or **`q`**
to quit. The buffer shows local paths and session settings. Use **`w`**
to omit these values before sharing. The report excludes terminal output,
prompts, agent names, machine names and raw connection errors.

Opening and refreshing Doctor checks the local `hc` path without running
it. **Connect to Core** explicitly runs the normal connection command,
which can start Core and reattach existing buffers. Doctor reads the Core
version and capabilities from the current handshake and counts live
terminals, agents and cached machines without making requests. While
disconnected, capabilities are unknown and the session settings come
from the current environment. A feature marked **Not advertised** is
optional. Versions below the tested Core baseline of 0.1.23 trigger a
warning. The last failed connection or unexpected disconnect is shown
locally until a successful connection or explicit disconnect.

Press **`u`** to check for a Herdr Core update. Only this key requests
the [release manifest](https://releases.herdr.dev/core/latest.json).
Doctor uses `HERDR_RELEASES_URL` when set to a nonempty base URL.
An empty or unset value selects the official release service. The check
times out after 10 seconds by default. Press **`u`** to retry. Refreshing
with **`g`** reuses the last result.

While disconnected, Doctor shows the latest release only. Once connected,
it compares the release with the running Core, which may differ from the
local `hc` executable. If the protocol generation differs, check client
compatibility first. To install an update yourself, run `hc update` in
a terminal on the machine running Core. Doctor never installs updates.

Ghostel's MELPA date alone cannot establish compatibility. Before Ghostel
loads, Doctor looks for known signatures in the installed Lisp source,
the minimum module version and the native module's version file. A
signature on disk does not verify that the module can load. Doctor checks
the loaded bridge against the same requirements as terminal creation
and attachment. It also compares the native module version with Ghostel's
minimum when both are available. If the module is unloaded, Doctor can
use its on-disk version file. It never loads or installs the module.
If the bridge is incompatible, upgrade Ghostel to 0.65.0 or newer,
update its native module and restart Emacs.

**Local settings** covers Winner's `C-c` binding, the OSC 52 policy and
notification and sound settings. **Runtime** counts terminal buffers
separately from Core programs. Observers are included in the attached
count. TRAMP mapping counts use cached machine names without opening
remote connections.

## Why can't Emacs find `hc` if it works in my shell?

Graphical Emacs may have a different `exec-path` from your shell. Herdrel checks
`herdrel-hc-executable` first, then searches `exec-path` and finally tries
`~/.local/bin/hc`. Run `command -v hc` in your shell and set
`M-x customize-option RET herdrel-hc-executable RET` to the absolute path it
prints. Retry `M-x herdrel-list`.

## How do I reconnect to terminals I started in the Herdr app or with `hc`?

Run `M-x herdrel-list` and press `RET` to attach or `o` to observe read-only.
If a terminal appears in `hc ls` but not in Emacs, check that both use the same
Core session. Compare `HC_SESSION` and `HC_SOCKET` in your shell with their
values in Emacs (`M-: (getenv "HC_SESSION")` and `M-: (getenv "HC_SOCKET")`).
After correcting the environment, run `M-x herdrel-connect` to reconnect.

## Can I use Herdrel and the official Herdr App together?

Yes. For a predictable layout, start the terminal in the space and tab you
want in Herdr App. In Emacs, run `M-x herdrel-list` on the same Core session
and press `RET` to work in that terminal or `o` to watch it read-only.
Both clients share the running program, pins and read state. Assigning a
Herdrel group in Emacs does not move the terminal in the App.

**Can I group terminals by App space in Emacs?** A [label reader](configuration.md#reading-terminal-labels)
can map known space IDs to names. Replace the example ID with one from
your own session. Terminals from all tabs in that space appear together.

```elisp
(setq herdrel-label-reader-function
      (lambda (record)
        (when (equal (herdrel-terminal-label record "herdr.space") "SPACE-ID")
          '(:group "Backend"))))
```

This mapping only reads labels. Herdrel does not need the App's layout
document or a desktop client to use it.

**Can I start a terminal in Emacs and have it appear in an App tab?**
You can experiment with a [label filter](configuration.md#custom-terminal-labels).
With the App open, run `herdr-app ls` to find the IDs of an existing space
and tab on the target machine. A display name like `Project / 1` is not
an ID. This example previews the outgoing labels without starting a terminal
or writing to Core.

```elisp
(require 'herdrel-commands)

(let ((herdrel-label-filter-function
       (lambda (action _address labels)
         (when (eq action 'create)
           (append labels '(:herdr.space "SPACE-ID" :herdr.tab "TAB-ID"))))))
  (herdrel-build-labels 'create nil '(:herdrel.client "emacs" :herdr.seen "0")))
```

**Placement is experimental.** Herdr App may split a pane, create a new
tab or space, or ignore the labels. Behavior can change between versions.
Herdrel cannot guarantee placement or undo layout changes. To try it at
your own risk, use a disposable tab, replace both placeholders with its
space and tab IDs, and replace the preview call inside `let` with
`(call-interactively #'herdrel-run)`. The filter applies only during that call.

## Which agents are supported, and why is my Agents view empty?

You can run terminal programs such as Claude Code, Codex, and Pi. Live status
depends on the program reporting its state to Core via OSC 7501. By default,
`M-x herdrel-agents` shows live terminals that have reported a status or were
started from a Core template. Press `a` to include plain shells and programs
that haven't reported a status, or `f` to toggle finished sessions.

## Copying inside TUIs (`codex`, `claude`, `tmux`, `neovim`, or SSH) does not update the system clipboard

Modern TUIs copy selected text via **OSC 52** escape sequences (for example Codex's `C-c` / `RET` copy actions). `ghostel` disables OSC 52 by default for security (`ghostel-enable-osc52` is `nil`), silently ignoring those clipboard writes.

Enable OSC 52 only for trusted agents (recommended) or globally in `ghostel`:

```elisp
;; Recommended: allow OSC 52 only in buffers running listed agents/programs
(setopt herdrel-vt-osc52-agents '("codex" "claude"))

;; Or allow OSC 52 globally for all ghostel terminals:
;; (setopt ghostel-enable-osc52 t)
```

Alternatively, press **`C-c C-t`** to enter `ghostel-copy-mode` (which bypasses terminal mouse tracking) and copy with **`M-w`** / **`C-w`**.

## Pressing `C-c` in a terminal opens a prefix menu instead of sending `SIGINT`

Minor modes in `minor-mode-map-alist` take precedence over `ghostel-mode-map`. In particular, Emacs's built-in `winner-mode` leaves an empty `C-c` prefix map even when `winner-dont-bind-my-keys` is `t`. Clear it explicitly if you use `winner-mode`:

```elisp
(setq winner-dont-bind-my-keys t)
(winner-mode 1)
(define-key winner-mode-map (kbd "C-c") nil)
```
