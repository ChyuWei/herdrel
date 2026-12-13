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
      (should (equal (string-trim-right (row '(cwd-name group cwd))) "project  ops  /src/project/"))
      ;; Columns keep the configured order; nothing is moved to the right.
      (should (string-match-p "◐  ★  fix  claude  box  box/t7  5m"
                              (row '(status pin name agent machine address status-duration))))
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
    (should (equal (substring-no-properties
                    (herdrel-agents--format-row rec "working" nil :width 80))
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

(ert-deftest herdrel-columns-cwd-abbreviates-home-and-keeps-tail ()
  "Full `cwd' shows `~' for HOME and truncation keeps the last segments."
  (let* ((herdrel--doc nil)
         (home (expand-file-name "~/"))
         (rec `(:address "t1" :state "live"
                         :foreground (:cwd ,(concat home "vmacs/config/emacs/elpa/herdrel/src/"))))
         (herdrel-agents-columns '(cwd group name status)))
    (should (string-prefix-p "~/"
                             (substring-no-properties
                              (herdrel-agents--format-row rec "working" nil :width 100))))
    (let ((line (substring-no-properties
                 (herdrel-agents--format-row rec "working" nil :width 40))))
      (should (<= (string-width line) 40))
      (should (string-match-p "src" line))
      (should-not (string-empty-p line)))))

(ert-deftest herdrel-columns-truncate-right-keeps-tail ()
  (should (equal (herdrel-agents--truncate-right "/Users/me/a/b/herdrel" 30)
                 "/Users/me/a/b/herdrel"))
  (should (equal (herdrel-agents--truncate-right "/Users/me/a/b/herdrel" 20)
                 "…/me/a/b/herdrel"))
  (should (equal (herdrel-agents--truncate-right "/Users/me/a/b/herdrel" 10)
                 "…/herdrel"))
  (should (equal (herdrel-agents--truncate-right "/Users/me/a/b/herdrel" 5) "rdrel"))
  (should (equal (herdrel-agents--truncate-right "plain-text-value" 5) "value"))
  (should (equal (herdrel-agents--truncate-right "/src" 4) "/src")))

(ert-deftest herdrel-columns-row-never-drops-metadata-when-narrow ()
  "A narrow row keeps the status mark instead of truncating it away."
  (let* ((herdrel--doc nil)
         (rec '(:address "box/t7" :state "live" :status (:app "claude" :state "working")))
         (herdrel-agents-columns '(pin program group name address status)))
    (let ((line (substring-no-properties
                 (herdrel-agents--format-row rec "working" nil :width 20))))
      (should (string-suffix-p "◐" line)))))

(ert-deftest herdrel-columns-fixed-width-aligns-rows ()
  "`(FIELD . WIDTH)' columns pad to a shared width so rows line up."
  (let* ((herdrel--doc nil)
         (cols '((pin . 4) (status-duration . 6) (name . 6) cwd-name (status . 3)))
         (herdrel-agents-columns cols)
         (short '(:address "t1" :state "live" :cwd "/a/b/x" :status_ms 1000
                  :labels (:herdrel.name "fx")))
         (long '(:address "t2" :state "live" :cwd "/a/b/y" :status_ms 1000
                 :labels (:herdrel.name "zz-longer-name")))
         (row (lambda (rec)
                (substring-no-properties
                 (herdrel-agents--format-row rec "idle" nil :now 3700.0 :width 80))))
         (lines (list (funcall row short) (funcall row long))))
    (should (equal (length (delete-dups (mapcar (lambda (l) (string-width l)) lines)))
                   1))
    ;; Values start at the same column in both rows, and the reserved width
    ;; is honoured even when the value overflows.
    (should (equal (string-match-p "fx" (nth 0 lines))
                   (string-match-p "r-name" (nth 1 lines))))
    (should (<= (string-width (nth 1 lines)) 80))))

(ert-deftest herdrel-columns-specs-accept-cons-and-list ()
  (let ((specs (herdrel-agents--column-specs '(pin (name . 6) (status 3) group))))
    (should (equal (mapcar #'car specs) '(pin name status group)))
    (should (equal (mapcar #'cdr specs) '(nil 6 3 nil))))
  (should (equal (herdrel-agents--column-specs '(cwd-name address))
                 '((cwd-name) (address)))))

(ert-deftest herdrel-columns-keep-configured-order ()
  "Columns render in exactly the configured order, even metadata fields."
  (let* ((herdrel--doc nil)
         (rec '(:address "t3" :state "live" :cwd "/w/herdrel" :status_ms 1000
                :title "a title" :template "claude"
                :labels (:herdrel.name "fx" :herdrel.group "grp")))
         (herdrel-agents-columns
          '((pin . 2) (status . 2) (program . 10) (status-duration . 6)
            (name . 18) (cwd-name . 18) (address . 10) (group . 18) (title . 20)))
         (line (substring-no-properties
                (herdrel-agents--format-row rec "idle" nil :now 3700.0 :width 200)))
         (positions (mapcar (lambda (s) (string-match-p (regexp-quote s) line))
                            '("Shell" "1h" "fx" "herdrel" "t3" "grp" "a title"))))
    (should (seq-every-p #'identity positions))
    (should (equal positions (sort (copy-sequence positions) #'<)))
    ;; `(pin . 2)' is blank here, then two spaces, then the status column.
    (should (string-prefix-p "    ○  " line))))

(ert-deftest herdrel-columns-drop-all-blank-columns ()
  "A column with no value in any row takes no space at all."
  (let* ((herdrel--doc nil)
         (herdrel-agents-columns '((pin . 2) (status . 2) (program . 12)
                                   (name . 8) (machine . 10) (address . 12)
                                   (group . 10) (title . 20)))
         (recs (list (list :address "t1" :state "live"
                           :status (list :app "claude")
                           :labels (list :herdrel.name "a"))
                     (list :address "t2" :state "live"
                           :status (list :app "codex")
                           :labels (list :herdrel.name "b")))))
    (should (equal (sort (herdrel-agents--blank-columns recs) #'string<)
                   '(group machine title)))
    (let* ((herdrel-agents--empty-fields (herdrel-agents--blank-columns recs))
           (line (substring-no-properties
                  (herdrel-agents--format-row (car recs) "idle" nil :now 1.0 :width 100))))
      ;; The kept columns are pin, status, program, name and address only.
      (should (equal (mapcar #'car (herdrel-agents--column-specs))
                     '(pin status program name address)))
      (should-not (string-match-p "  \{6,\}" (string-trim-right line)))
      (should (string-match-p "a         t1\\'" (string-trim-right line))))))

(provide 'herdrel-columns-test)
;;; herdrel-columns-test.el ends here
