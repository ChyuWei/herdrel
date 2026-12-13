;;; herdrel-programs-test.el --- Program recognition tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'herdrel)

(ert-deftest herdrel-programs-assets-follow-loaded-library ()
  (let ((dir (file-name-directory (symbol-file 'herdrel-programs-reload 'defun))))
    (should (file-equal-p herdrel-programs--assets (expand-file-name "assets/" dir)))
    (should (file-readable-p (expand-file-name "programs.json" herdrel-programs--assets)))))

(ert-deftest herdrel-programs-shell-to-agent-and-back ()
  (let ((rec (list :address "t7" :state "live" :argv ["zsh"] :template "shell")))
    (should (equal (herdrel-terminal-field rec 'program) "zsh"))
    (setq rec (plist-put rec :foreground '(:name "node" :argv ["node" "/bin/claude.js"])))
    (should (equal (herdrel-terminal-field rec 'program) "Claude Code"))
    (should (equal (herdrel-terminal-field rec 'process) "node"))
    (should (equal (herdrel-terminal-field rec 'agent) "Claude Code"))
    (should-not (herdrel-terminal-raw-status rec))
    (setq rec (plist-put rec :status '(:app "codex" :state "working")))
    (should (equal (herdrel-terminal-field rec 'program) "Codex"))
    (should (equal (herdrel-terminal-field rec 'agent) "codex"))
    (setq rec (plist-put rec :status nil))
    (setq rec (plist-put rec :foreground '(:name "zsh" :argv ["/bin/zsh"])))
    (should (equal (herdrel-vt-format-buffer-name "t7" rec) "*herdrel: zsh (t7)*"))
    (should (equal (herdrel-terminal-field rec 'agent) "zsh"))))

(ert-deftest herdrel-programs-agent-fallback-is-display-only ()
  (let ((rec '(:address "t7" :state "live" :argv ["zsh"]
               :foreground (:name "node" :argv ["node" "/bin/pi"])))
        (herdrel-vt-buffer-name-fields '(agent address)))
    (should (equal (herdrel-terminal-field rec 'agent) "Pi"))
    (should (equal (herdrel-vt-format-buffer-name "t7" rec) "*herdrel: Pi (t7)*"))
    (should-not (herdrel-agents--agent-p rec))
    (let ((reported (cons :status (cons '(:app "pi" :state "working") rec))))
      (should (equal (herdrel-terminal-field reported 'program) "Pi"))
      (should (equal (herdrel-terminal-field reported 'agent) "pi"))
      (should (herdrel-agents--agent-p reported)))))

(ert-deftest herdrel-programs-match-commands ()
  (dolist (case '((["node" "server.js"] "Node")
                  (["node" "--trace" "/bin/vite.js"] "Vite")
                  (["npx" "vitest"] "Vitest")
                  (["python3" "-m" "http.server"] "Python")
                  (["uv" "run" "pytest"] "pytest")
                  (["-zsh"] "zsh")
                  (["/bin/vi"] "Vim")
                  (["agent"] "Cursor")
                  (["/bin/zsh" "-lic" "\"$@\"; exec \"$0\" -li" "zsh" "cursor-agent"] "Cursor")
                  (["fish" "-ic" "command $argv[2..]; exec $argv[1] -i" "fish" "vi"] "Vim")
                  (["C:\\Windows\\pwsh.exe" "-NoExit" "-Command" "& 'codex' 'fix it'"] "Codex")
                  (["bash" "-c" "echo claude"] "bash")
                  (["/bin/unknown"] "unknown")))
    (should (equal (herdrel-terminal-field (list :argv (car case)) 'program) (cadr case))))
  (should (equal (herdrel-programs-name nil "CLAUDE-CODE") "Claude Code"))
  (should (equal (herdrel-programs-name nil "myAgent") "myAgent"))
  (should (equal (herdrel-programs--powershell "& 'one''s' 'two'") '("one's" "two"))))

(ert-deftest herdrel-programs-custom-overrides ()
  (let ((herdrel-programs--table nil)
        (herdrel-programs--interpreters nil)
        (herdrel-programs--shells nil)
        (herdrel-programs--loaded-file nil)
        (herdrel-programs-file
         (make-temp-file "herdrel-programs-" nil ".json"
                         "{\"programs\":{\"python3\":{\"name\":\"My Python\"},
                           \"claude\":{\"name\":\"Custom\"}},\"interpreters\":[\"myrunner\"]}")))
    (unwind-protect
        (progn
          (should (equal (herdrel-programs-name nil "python3") "My Python"))
          (should (equal (herdrel-programs-name nil "claude-code") "Custom"))
          (should (equal (herdrel-programs-name '(:argv ["myrunner" "claude"]) nil) "Custom")))
      (delete-file herdrel-programs-file))))

(provide 'herdrel-programs-test)
;;; herdrel-programs-test.el ends here
