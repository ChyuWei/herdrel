;;; herdrel-columns-test.el --- Overview columns -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'herdrel)

(ert-deftest herdrel-columns-order-and-defaults ()
  (let ((herdrel--doc nil)
        (rec '(:address "box/t7" :state "live" :cwd "/launch"
               :foreground (:cwd "/src/project/")
               :status (:app "claude" :state "working") :status_ms 100000
               :labels (:herdr.pinned "1" :herdrel.name "fix" :herdrel.group "ops"))))
    (cl-flet ((row (columns &optional width)
                (let ((herdrel-agents-columns columns))
                  (herdrel-agents--format-row rec "working" nil :now 400.0
                                               :width (or width 100)))))
      (should (equal herdrel-agents-columns
                     '(pin program group name cwd-name address status-duration status)))
      (should (string-match-p "ops +fix +project +box/t7 +5m +◐" (row herdrel-agents-columns)))
      (should (equal (row '(cwd-name group cwd)) "project  ops  /src/project/"))
      (should (string-match-p "◐.*★.*fix.*box.*claude.*box/t7.*5m"
                              (row '(status pin name machine agent address status-duration))))
      (let ((line (row '(cwd group name status) 15)))
        (should (<= (string-width line) 15))
        (should (string-suffix-p "◐" line))
        (should (equal (get-text-property 0 'herdrel-address line) "box/t7"))))))

(ert-deftest herdrel-columns-local-cwd-and-duration ()
  (let* ((herdrel--doc nil)
         (herdrel-agents--changed (make-hash-table :test 'equal))
         (herdrel-agents-columns '(machine cwd status-duration))
         (rec '(:address "t2" :state "live" :cwd "/launch")))
    (herdrel-agents--track-changes (list rec) 100.0)
    (should (string-match-p "\\`/launch +2h\\'"
                            (herdrel-agents--format-row rec "idle" nil :now 7300.0 :width 60)))
    (should (equal "1m" (herdrel-agents--status-duration
                         '(:state "finished" :finished_ms 7240000 :status_ms 1000) 7300.0)))
    (should (equal "<1m" (herdrel-agents--status-duration '(:status_ms 9000000) 7300.0)))))

(ert-deftest herdrel-fields-fallbacks-and-shared-order ()
  (let* ((herdrel--doc nil)
         (rec '(:address "box/t7" :name "core" :title "live" :template "codex"
                :labels (:herdrel.name "alias" :herdrel.group "dev")
                :status (:app "claude") :cwd "/launch" :foreground (:name "zsh" :cwd "/work")))
         (herdrel-agents-columns '(machine name title cwd-name))
         (herdrel-vt-buffer-name-fields herdrel-agents-columns))
    (should (equal (herdrel-vt-format-buffer-name "box/t7" rec)
                   "*herdrel: box · alias · live · work*"))
    (should (equal (herdrel-agents--format-row rec "working" nil :width 80)
                   "box  alias  live  work"))
    (should (equal (herdrel-terminal-field rec 'agent) "claude"))
    (should (equal (herdrel-terminal-field '(:status (:app "") :argv ["codex"]) 'agent)
                   "Codex"))
    (should (equal (herdrel-terminal-field '(:foreground (:name "zsh")) 'agent) "zsh"))
    (should (equal (herdrel-terminal-field rec 'program) "Claude Code"))
    (should (equal (herdrel-terminal-field rec 'process) "zsh"))
    (should (equal (herdrel-terminal-field '(:name "core" :labels (:herdrel.name "")) 'name)
                   "core"))
    (should-not (herdrel-terminal-field '(:title "live") 'name))
    (should (equal (herdrel-terminal-field '(:foreground (:cwd "") :cwd "/start") 'cwd)
                   "/start"))
    (let ((herdrel-vt-buffer-name-fields '(group name agent address)))
      (should (equal (herdrel-vt-format-buffer-name "box/t7" rec)
                     "*herdrel: dev · alias · claude (box/t7)*")))))

(ert-deftest herdrel-buffer-name-group-is-opt-in ()
  (let ((herdrel--doc '(:groups [(:name "backend" :terminals ["box/t7"])]))
        (rec '(:address "box/t7" :name "API" :argv ["zsh"])))
    (should (equal herdrel-vt-buffer-name-fields '(name program address)))
    (should (equal (herdrel-vt-format-buffer-name "box/t7" rec)
                   "*herdrel: API · zsh (box/t7)*"))
    (let ((herdrel-vt-buffer-name-fields '(group name program address)))
      (should (equal (herdrel-vt-format-buffer-name "box/t7" rec)
                     "*herdrel: backend · API · zsh (box/t7)*"))
      (should (equal (herdrel-vt-format-buffer-name "t8" '(:argv ["zsh"]))
                     "*herdrel: zsh (t8)*")))))

(ert-deftest herdrel-fields-follow-doc-title-and-manual-rename ()
  (let* ((herdrel--state (herdrel-state-create))
         (herdrel--doc nil)
         (herdrel--doc-version 0)
         (herdrel--buffers (make-hash-table :test 'equal))
         (herdrel-vt-buffer-name-fields '(group title address))
         (rec '(:address "t9" :title "first")))
    (with-temp-buffer
      (setq-local herdrel-vt--address "t9")
      (puthash "t9" (current-buffer) herdrel--buffers)
      (puthash "t9" rec (herdrel-state-terminals herdrel--state))
      (cl-letf (((symbol-function 'herdrel--schedule-ui-refresh) #'ignore))
        (herdrel--cache-doc '(:value (:groups [(:name "dev" :terminals ["t9"])])))
        (should (equal (buffer-name) "*herdrel: dev · first (t9)*"))
        (herdrel--on-state-change herdrel--state 'event
                                  '(:type "title" :terminal "t9"
                                    :_record (:address "t9" :title "second")))
        (should (equal (buffer-name) "*herdrel: dev · second (t9)*"))
        (rename-buffer "manual-rename-t9")
        (herdrel--cache-doc '(:value (:groups [])))
        (should (equal (buffer-name) "manual-rename-t9"))))))

(ert-deftest herdrel-fields-stable-duplicate-buffer-names ()
  (let ((herdrel-vt-buffer-name-fields '(program))
        (rec '(:address "t2" :foreground (:name "zsh"))))
    (with-temp-buffer
      (rename-buffer "*herdrel: zsh*" t)
      (with-temp-buffer
        (setq-local herdrel-vt--address "t2")
        (herdrel-vt-sync-buffer-name (current-buffer) rec)
        (let ((assigned (buffer-name)))
          (should-not (equal assigned "*herdrel: zsh*"))
          (herdrel-vt-sync-buffer-name (current-buffer) rec)
          (should (equal assigned (buffer-name))))))))

(ert-deftest herdrel-buffer-name-function-override-and-fallback ()
  (let* ((herdrel--doc nil)
         (herdrel-vt-buffer-name-fields '(name address))
         (herdrel-vt-buffer-name-format "<%s>")
         (herdrel-vt-buffer-name-function
          (lambda (address record)
            (when-let* ((group (herdrel-terminal-field record 'group)))
              (format "[%s] %s (%s)" group (herdrel-terminal-field record 'program) address)))))
    (should (equal (herdrel-vt-format-buffer-name
                    "box/t7" '(:labels (:herdrel.group "backend") :argv ["zsh"]))
                   "[backend] zsh (box/t7)"))
    (should (equal (herdrel-vt-format-buffer-name "t1" '(:name "API")) "<API (t1)>"))
    (should (equal (herdrel-vt-format-buffer-name "t1") "<t1>"))
    (let ((herdrel-vt-buffer-name-function (lambda (&rest _) (error "broken user function"))))
      (should (equal (herdrel-vt-format-buffer-name "t1" '(:name "API")) "<API (t1)>")))))

(ert-deftest herdrel-buffer-name-function-follows-group-and-title ()
  (let* ((herdrel--state (herdrel-state-create))
         (herdrel--doc nil)
         (herdrel--doc-version 0)
         (herdrel--buffers (make-hash-table :test 'equal))
         (herdrel-vt-buffer-name-fields '(address))
         (herdrel-vt-buffer-name-function
          (lambda (_addr record)
            (format "%s/%s" (herdrel-terminal-field record 'group)
                    (herdrel-terminal-field record 'title)))))
    (with-temp-buffer
      (setq-local herdrel-vt--address "t9")
      (puthash "t9" (current-buffer) herdrel--buffers)
      (puthash "t9" '(:address "t9" :title "one") (herdrel-state-terminals herdrel--state))
      (cl-letf (((symbol-function 'herdrel--schedule-ui-refresh) #'ignore))
        (herdrel--cache-doc '(:value (:groups [(:name "ops" :terminals ["t9"])])))
        (should (equal (buffer-name) "ops/one"))
        (herdrel--on-state-change herdrel--state 'event
                                  '(:type "title" :terminal "t9"
                                    :_record (:address "t9" :title "two")))
        (should (equal (buffer-name) "ops/two"))
        (rename-buffer "manual-custom-t9")
        (herdrel--cache-doc '(:value (:groups [])))
        (should (equal (buffer-name) "manual-custom-t9"))))))

(provide 'herdrel-columns-test)
;;; herdrel-columns-test.el ends here
