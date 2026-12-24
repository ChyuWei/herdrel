# Showcase

Community setups and custom configurations for Herdrel.

Want to add yours? Open a PR with a screenshot under `docs/showcase/`, a brief
description, and your configuration snippet.

---

## @DivineDominion (Christian Tietze)

Borderless, proportional-font Agents overview.

![Custom borderless Agents overview with a proportional font and left-aligned status marks](showcase/proportional-overview.png)

**Notes**

- Puts `status` first and omits `pin`; the custom formatter reads
  `herdrel-column-record` to replace `○` / `●` with `☆` / `★` for pinned rows,
  while keeping working and blocked status marks beside the star.
- Drops column dividers (`"  "`), adds section spacing, and inherits
  `variable-pitch` on `herdrel-agents-default`.
- On standard Herdrel, this styles parent rows in both graphical and terminal
  Emacs, while sub-agents keep their default tree connectors and right-aligned
  marks. The screenshot above also includes extra local tweaks (macOS SF
  Symbols and left-aligned sub-agent marks).

```elisp
(defun my-herdrel-mark (mark)
  "Keep the row's status visible when it is pinned."
  (if (herdrel-terminal-pinned-p herdrel-column-record)
      (pcase (string-trim mark)
        ("○" "☆")
        ("●" "★")
        (other (concat "★ " other)))
    (string-trim mark)))

(setq herdrel-agents-columns
      '((status my-herdrel-mark) group name cwd-name address status-duration)
      herdrel-agents-column-separator "  "
      herdrel-agents-section-spacing t)

(custom-set-faces
 '(herdrel-agents-default ((t (:inherit variable-pitch)))))
```
