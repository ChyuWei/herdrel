# Troubleshooting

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
