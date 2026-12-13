;;; herdrel-p1-test.el --- Unit and isolated Core E2E tests for P1 MVP -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'herdrel)

(defun herdrel-p1-test--wait-until (pred &optional timeout)
  "Pump process I/O and timers until PRED returns non-nil or TIMEOUT expires."
  (let ((deadline (+ (float-time) (or timeout 5.0))))
    (while (and (< (float-time) deadline) (not (funcall pred)))
      (accept-process-output nil 0.02))
    (funcall pred)))

;;; =====================================================================
;;; Pure Unit Tests (Status, Seen/Pinned, Ordering, Completion Metadata)
;;; =====================================================================

(ert-deftest herdrel-p1-run-machine-context ()
  "Prefer the terminal's Core address and ignore overview rows."
  (with-temp-buffer
    (let ((herdrel-run-inherit-machine t)
          (current-prefix-arg nil)
          (herdrel--core-id "current")
          (herdrel-machine-tramp-alist '(("gpu" . "/ssh:dev:/"))))
      (should-not (herdrel-ui--run-machine))
      (setq default-directory "/ssh:dev:/srv/app/")
      (should (equal (herdrel-ui--run-machine) "gpu"))
      (let ((herdrel-machine-tramp-alist '(("bad" . 42) ("gpu" . "/ssh:dev:"))))
        (should (equal (herdrel-ui--run-machine) "gpu")))
      (setq-local herdrel-vt--address "build/t7")
      (should (equal (herdrel-ui--run-machine) "build"))
      (let ((herdrel-run-inherit-machine nil))
        (should-not (herdrel-ui--run-machine)))
      (setq-local herdrel-vt--address "t7")
      (should-not (herdrel-ui--run-machine))
      (setq-local herdrel-vt--core-id "old")
      (should-error (herdrel-ui--run-machine) :type 'user-error)
      (setq-local herdrel-vt--address nil)
      (setq-local major-mode 'herdrel-agents-mode)
      (insert (propertize "remote row" 'herdrel-address "build/t8"))
      (goto-char (point-min))
      (should-not (herdrel-ui--run-machine)))))

(ert-deftest herdrel-p1-run-machine-interactive ()
  "Check command arguments, TRAMP ambiguity, explicit selection and Lisp calls."
  (with-temp-buffer
    (let ((herdrel-run-inherit-machine t)
          (current-prefix-arg nil)
          (herdrel-machine-tramp-alist '(("gpu" . "/ssh:dev:")))
          (default-directory "/ssh:dev:/srv/app/")
          (choice "other") prompt)
      (cl-letf (((symbol-function 'herdrel-ensure-connected) #'ignore)
                ((symbol-function 'herdrel-refresh-machines) #'ignore)
                ((symbol-function 'completing-read) (lambda (&rest _) choice))
                ((symbol-function 'read-directory-name) (lambda (_ dir &rest _) dir))
                ((symbol-function 'read-string) (lambda (p &rest _) (setq prompt p) "codex"))
                ((symbol-function 'herdrel-ui--prompt-group) (lambda (&rest _) ""))
                ((symbol-function 'herdrel-create-terminal) #'list))
        (should (equal (call-interactively #'herdrel-run)
                       '(:on "gpu" :cwd nil :line "codex" :group nil)))
        (should (string-match-p "gpu" prompt))
        (should (equal (plist-get (herdrel-run "manual") :on) "manual"))
        (should-not (plist-get (herdrel-run) :on))
        (let ((herdrel-machine-tramp-alist nil))
          (should (equal (plist-get (call-interactively #'herdrel-run) :on) "other")))
        (let ((herdrel-machine-tramp-alist '(("gpu" . "/ssh:dev:") ("box" . "/ssh:dev:"))))
          (should (equal (plist-get (call-interactively #'herdrel-run) :on) "other")))
        (let ((current-prefix-arg '(4)))
          (should (equal (plist-get (call-interactively #'herdrel-run) :on) "other"))
          (setq choice "")
          (let ((args (call-interactively #'herdrel-run)))
            (should-not (plist-get args :on))
            (should-not (file-remote-p (plist-get args :cwd)))))))))

(ert-deftest herdrel-run-lisp-never-prompts ()
  (let ((unexpected (lambda (&rest _) (ert-fail "Unexpected launch prompt"))))
    (cl-letf (((symbol-function 'herdrel-create-terminal) #'list)
              ((symbol-function 'herdrel-ui--run-machine) unexpected)
              ((symbol-function 'herdrel-ui--read-command) unexpected)
              ((symbol-function 'herdrel-ui--prompt-group) unexpected)
              ((symbol-function 'read-directory-name) unexpected)
              ((symbol-function 'herdrel--dismiss-popup-frame) unexpected))
      (should (equal (herdrel-run) '(:on nil :cwd nil :line nil :group nil)))
      (should (equal (herdrel-run "box" "ops")
                     '(:on "box" :cwd nil :line nil :group "ops")))
      (should (equal (herdrel-run nil "" "/tmp/" "codex")
                     '(:on nil :cwd "/tmp/" :line "codex" :group nil))))))

(ert-deftest herdrel-overview-run-checks-connection-before-state-and-prompts ()
  (let ((herdrel--state nil) (herdrel--doc nil) events)
    (with-temp-buffer
      (insert (propertize "row" 'herdrel-address "box/t2"))
      (herdrel-agents-mode)
      (setq herdrel-agents--sort 'group)
      (cl-letf (((symbol-function 'herdrel-ensure-connected)
                 (lambda () (push 'connect events)))
                ((symbol-function 'herdrel--dismiss-popup-frame)
                 (lambda () (push 'dismiss events)))
                ((symbol-function 'herdrel-ui--read-run-machine)
                 (lambda () (push 'machine events) "lab"))
                ((symbol-function 'herdrel-ui--read-command)
                 (lambda (_) (push 'command events) "codex"))
                ((symbol-function 'herdrel-create-terminal) #'list))
        (should-error (herdrel-agents-run) :type 'user-error)
        (should (equal events '(connect)))
        (setq events nil)
        (cl-letf (((symbol-function 'herdrel-ensure-connected)
                   (lambda ()
                     (push 'reconnect events)
                     (setq herdrel--state (herdrel-state-create))
                     (puthash "box/t2" '(:address "box/t2" :labels (:herdrel.group "dev"))
                              (herdrel-state-terminals herdrel--state)))))
          (should (equal (herdrel-agents-run)
                         '(:on "lab" :cwd nil :line "codex" :group "dev")))
          (should (equal (reverse events) '(reconnect dismiss machine command))))))))

(ert-deftest herdrel-template-no-valid-selection-keeps-popup ()
  (cl-letf (((symbol-function 'herdrel-ensure-connected) #'ignore)
            ((symbol-function 'herdrel-list-templates) (lambda () '((:error "invalid"))))
            ((symbol-function 'herdrel--dismiss-popup-frame)
             (lambda () (ert-fail "Dismissed before checking templates"))))
    (should-error (herdrel-run-template) :type 'user-error)))

(ert-deftest herdrel-create-terminal-group-warning ()
  "Report a failed group write and still open the new terminal."
  (let ((herdrel--conn nil) warning)
    (cl-letf (((symbol-function 'herdrel-vt-ensure-ghostel) #'ignore)
              ((symbol-function 'herdrel-ensure-connected) #'ignore)
              ((symbol-function 'herdrel-vt-window-grid-size) #'ignore)
              ((symbol-function 'herdrel-vt-collect-facts) #'ignore)
              ((symbol-function 'herdrel-rpc-request)
               (lambda (&rest _) '(:address "box/t9")))
              ((symbol-function 'herdrel-terminal-set-group)
               (lambda (&rest _) (error "Document write failed")))
              ((symbol-function 'display-warning)
               (lambda (source text &rest _) (setq warning (cons source text))))
              ((symbol-function 'herdrel-open-terminal)
               (lambda (&rest _) (current-buffer))))
      (should (equal (herdrel-create-terminal :group "backend")
                     (cons "box/t9" (current-buffer))))
      (should (eq (car warning) 'herdrel))
      (should (string-match-p "box/t9.*backend.*Document write failed" (cdr warning))))))

(ert-deftest herdrel-duplicate-context ()
  "Copy launch context from a row or VT without replaying the command."
  (let ((herdrel--state (herdrel-state-create))
        (herdrel--doc nil)
        (herdrel-run-inherit-machine nil)
        (prompts nil))
    (dolist (rec '((:address "box/t2" :cwd "/start" :foreground (:cwd "/app")
                    :labels (:herdrel.group "backend" :herdr.pinned "1"))
                   (:address "t1" :cwd "/local")
                   (:address "t3")))
      (puthash (plist-get rec :address) rec (herdrel-state-terminals herdrel--state)))
    (cl-letf (((symbol-function 'herdrel-ensure-connected) #'ignore)
              ((symbol-function 'herdrel-create-terminal) #'list)
              ((symbol-function 'read-string)
               (lambda (prompt &rest _) (push prompt prompts) (if (cdr prompts) "" "claude"))))
      (with-temp-buffer
        (herdrel-agents-mode)
        (let ((inhibit-read-only t))
          (insert "Heading\n" (propertize "Remote" 'herdrel-address "box/t2")))
        (should (equal (call-interactively (key-binding (kbd "N")))
                       '(:on "box" :cwd "/app" :group "backend" :line "claude")))
        (should (string-match-p "box" (car prompts)))
        (goto-char (point-min))
        (should-error (herdrel-duplicate) :type 'user-error))
      (with-temp-buffer
        (setq-local herdrel-vt--address "t1")
        (should (equal (call-interactively #'herdrel-duplicate)
                       '(:on nil :cwd "/local" :group nil :line nil)))
        (dolist (address '("t3" "missing"))
          (setq-local herdrel-vt--address address)
          (should-error (herdrel-duplicate) :type 'user-error)))
      (should (length= prompts 2)))))

(ert-deftest herdrel-overview-dismiss-before-launch-prompts ()
  "Read launch defaults in the popup and prompt in the parent buffer."
  (let ((herdrel--state (herdrel-state-create))
        (herdrel--doc nil)
        (record '(:address "box/t2" :cwd "/app" :labels (:herdrel.group "dev"))))
    (puthash "box/t2" record (herdrel-state-terminals herdrel--state))
    (with-temp-buffer
      (setq default-directory "/tmp/parent/")
      (let ((parent (current-buffer)))
        (cl-letf (((symbol-function 'herdrel-ensure-connected) #'ignore)
                  ((symbol-function 'herdrel--dismiss-popup-frame)
                   (lambda () (set-buffer parent)))
                  ((symbol-function 'herdrel-list-templates)
                   (lambda () '((:name "demo" :command ["cmd" "arg"]))))
                  ((symbol-function 'completing-read)
                   (lambda (&rest _) (should (eq (current-buffer) parent)) "demo"))
                  ((symbol-function 'read-directory-name)
                   (lambda (_ dir &rest _)
                     (should (eq (current-buffer) parent))
                     (should (equal dir "/tmp/parent/"))
                     dir))
                  ((symbol-function 'herdrel-ui--read-run-machine)
                   (lambda () (should (eq (current-buffer) parent)) "lab"))
                  ((symbol-function 'herdrel-ui--prompt-group)
                   (lambda (_) (should (eq (current-buffer) parent)) "other"))
                  ((symbol-function 'read-string)
                   (lambda (&rest _) (should (eq (current-buffer) parent)) "codex"))
                  ((symbol-function 'herdrel-create-terminal) #'list))
          (cl-labels ((launch (view key &optional prefix)
                        (with-temp-buffer
                          (setq default-directory "/tmp/popup/")
                          (insert (propertize "row" 'herdrel-address "box/t2"))
                          (herdrel-agents-mode)
                          (setq herdrel-agents--sort view)
                          (let ((current-prefix-arg prefix))
                            (call-interactively (key-binding (kbd key)))))))
            (should (equal (launch 'group "n")
                           '(:on "lab" :cwd nil :line "codex" :group "dev")))
            (should (equal (launch 'machine "n")
                           '(:on "box" :cwd nil :line "codex" :group "other")))
            (should (equal (launch 'machine "n" '(4))
                           '(:on "lab" :cwd nil :line "codex" :group "other")))
            (should (equal (launch 'priority "t")
                           '(:argv ("cmd" "arg") :line nil :cwd "/tmp/parent/" :name "demo"
                             :task "codex" :group "other")))
            (should (equal (launch 'priority "N")
                           '(:on "box" :cwd "/app" :group "dev" :line "codex")))))))))

(ert-deftest herdrel-overview-stable-priority ()
  "Prefer urgency, then recent changes, then the original Core order."
  (let ((herdrel-agents--changed (make-hash-table :test 'equal))
        (items (list '((:address "z") . "idle")
                     '((:address "a") . "idle")
                     '((:address "b") . "idle")
                     '((:address "c") . "blocked"))))
    (puthash "z" '("idle" . 2.0) herdrel-agents--changed)
    (puthash "a" '("idle" . 2.0) herdrel-agents--changed)
    (puthash "b" '("idle" . 3.0) herdrel-agents--changed)
    (should (equal (mapcar (lambda (item) (plist-get (car item) :address))
                           (herdrel-agents--sort-by-priority items))
                   '("c" "b" "z" "a")))))

(ert-deftest herdrel-overview-run-at-point ()
  "Select a single launch default from a heading or terminal in each view."
  (let ((herdrel--state (herdrel-state-create))
        (herdrel--doc nil)
        (herdrel--conn nil)
        (herdrel--machines nil)
        (herdrel-agents--changed (make-hash-table :test 'equal))
        (herdrel-agents-columns '(program))
        (herdrel-agents-default-sort 'priority)
        (herdrel-agents-fold nil))
    (dolist (rec '((:address "t1" :state "live" :status "idle")
                   (:address "box/t2" :state "live" :status "working"
                    :labels (:herdrel.group "backend"))
                   (:address "box/t3" :parent "box/t2" :state "live" :status "idle")
                   (:address "lab/t4" :parent "box/t2" :state "live" :status "idle")
                   (:address "lab/t5" :state "live" :status "idle"
                    :labels (:herdr.pinned "1" :herdrel.group "ops"))))
      (puthash (plist-get rec :address) rec (herdrel-state-terminals herdrel--state)))
    (setf (herdrel-state-order herdrel--state) '("t1" "box/t2" "box/t3" "lab/t4" "lab/t5"))
    (with-temp-buffer
      (herdrel-agents-mode)
      (herdrel-agents--render)
      (should (eq (key-binding (kbd "n")) #'herdrel-agents-run))
      (cl-letf (((symbol-function 'herdrel-ensure-connected) #'ignore)
                ((symbol-function 'herdrel-ui--read-run-machine) (lambda () "chosen"))
                ((symbol-function 'herdrel-ui--prompt-group) (lambda (_) "entered"))
                ((symbol-function 'read-string) (lambda (&rest _) "codex"))
                ((symbol-function 'read-directory-name) (lambda (&rest _) "/tmp/"))
                ((symbol-function 'herdrel-create-terminal) #'list))
        (cl-labels ((launch (prop id &optional prefix)
                      (goto-char (herdrel-agents--find-prop prop id))
                      (end-of-line)
                      (let* ((current-prefix-arg prefix)
                             (args (call-interactively #'herdrel-agents-run)))
                        (list (plist-get args :on) (plist-get args :group)))))
          (should (equal (launch 'herdrel-address "box/t2") '("chosen" "entered")))
          (herdrel-agents-toggle-sort)
          (should (equal (launch 'herdrel-agents-section "group-backend") '("chosen" "backend")))
          (should (equal (launch 'herdrel-address "box/t2") '("chosen" "backend")))
          (should (equal (launch 'herdrel-address "lab/t5") '("chosen" "ops")))
          (should (equal (launch 'herdrel-address "box/t2" '(4)) '("chosen" "entered")))
          (should (equal (launch 'herdrel-agents-section "ungrouped") '("chosen" "entered")))
          (should (equal (launch 'herdrel-address "t1") '("chosen" "entered")))
          (herdrel-agents-toggle-sort)
          (should (string-match-p "By Machine" header-line-format))
          (should (equal (launch 'herdrel-agents-section "local") '(nil "entered")))
          (should (equal (launch 'herdrel-address "t1") '(nil "entered")))
          (should (equal (launch 'herdrel-agents-section "pinned") '("chosen" "entered")))
          (should (equal (launch 'herdrel-address "lab/t5") '("lab" "entered")))
          (should (equal (launch 'herdrel-address "box/t2" '(4)) '("chosen" "entered")))
          (should (equal (launch 'herdrel-address "box/t3") '("box" "entered")))
          (should (equal (launch 'herdrel-agents-section "machine-box") '("box" "entered")))
          (herdrel-agents-toggle-fold)
          (should-not (herdrel-agents--find-prop 'herdrel-address "box/t2"))
          (should (equal (launch 'herdrel-agents-section "machine-box") '("box" "entered")))
          (should (equal (launch 'herdrel-agents-section "machine-lab") '("lab" "entered")))
          (should (equal (launch 'herdrel-address "lab/t4") '("lab" "entered")))
          (herdrel-agents-toggle-sort)
          (should (eq herdrel-agents--sort 'priority)))))))

(ert-deftest herdrel-p1-terminal-exit-policy ()
  "Only a final Core exit can trigger automatic buffer cleanup."
  (let ((ok '(:reason "exited" :exit_code 0 :finished_ms 100))
        (failed '(:reason "exited" :exit_code 7 :finished_ms 101))
        (killed '(:reason "killed" :exit_code nil :finished_ms 102)))
    (let ((herdrel-kill-buffer-on-exit nil))
      (should-not (herdrel--kill-on-exit-p ok)))
    (let ((herdrel-kill-buffer-on-exit 'success))
      (should (herdrel--kill-on-exit-p ok))
      (should-not (herdrel--kill-on-exit-p failed))
      (should-not (herdrel--kill-on-exit-p killed)))
    (let ((herdrel-kill-buffer-on-exit t))
      (should (herdrel--kill-on-exit-p failed))
      (should (herdrel--kill-on-exit-p killed))
      (should-not (herdrel--kill-on-exit-p nil))
      (should-not (herdrel--kill-on-exit-p "invalid"))
      (should-not (herdrel--kill-on-exit-p '(:reason "size_control_lost")))
      (should-not (herdrel--kill-on-exit-p '(:reason "signaled" :finished_ms nil))))))

(ert-deftest herdrel-p1-terminal-exit-after-missed ()
  "A final CLOSE cancels recovery even when the user keeps the buffer."
  (let ((herdrel--conn 'test-connection)
        (herdrel-kill-buffer-on-exit t)
        timers)
    (with-temp-buffer
      (setq-local herdrel-vt--address "t1" herdrel-vt--conn herdrel--conn)
      (cl-letf (((symbol-function 'herdrel-connected-p) (lambda () t))
                ((symbol-function 'run-at-time)
                 (lambda (_time _repeat fn &rest _) (push fn timers))))
        (dolist (policy '(nil success t))
          (setq timers nil
                herdrel-kill-buffer-on-exit policy
                herdrel-vt--reattach-on-close herdrel--conn)
          (herdrel--on-vt-close (current-buffer)
                                '(:reason "exited" :exit_code 7 :finished_ms 100))
          (should-not herdrel-vt--reattach-on-close)
          (should (equal timers (when (eq policy t) '(herdrel--kill-exited-buffer)))))))))

(ert-deftest herdrel-p1-terminal-exit-without-connection ()
  "Two missing connections do not identify the same terminal."
  (let ((herdrel--buffers (make-hash-table :test 'equal))
        (herdrel--conn nil))
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (setq-local herdrel-vt--address "t1")
        (puthash "t1" buf herdrel--buffers)
        (herdrel--kill-exited-buffer buf nil "t1")
        (should (buffer-live-p buf))))))

(ert-deftest herdrel-p1-terminal-exit-preserves-reattached-buffer ()
  "A queued exit must not kill a buffer reused by a new attach."
  (let ((herdrel--buffers (make-hash-table :test 'equal))
        (herdrel--conn 'test-connection)
        (herdrel-kill-buffer-on-exit t)
        pending)
    (with-temp-buffer
      (setq-local herdrel-vt--address "t1" herdrel-vt--conn herdrel--conn)
      (puthash "t1" (current-buffer) herdrel--buffers)
      (cl-letf (((symbol-function 'run-at-time)
                 (lambda (_time _repeat fn &rest args)
                   (setq pending (lambda () (apply fn args))))))
        (herdrel--on-vt-close (current-buffer) '(:reason "exited" :finished_ms 1)))
      (let ((buf (current-buffer)))
        (setq herdrel-vt--channel 42)
        (funcall pending)
        (should (buffer-live-p buf))))))

(ert-deftest herdrel-p1-status-seen-pinned-and-tree-order ()
  "Verify OSC 7501 status rules, missing-seen semantics, pin sorting, and sub-agent nesting."
  (let ((r-blocked '(:address "t1" :state "live" :status (:state "blocked") :turn 2 :labels (:herdr.seen "2")))
        (r-working '(:address "t2" :state "live" :status (:state "working") :turn 1 :labels (:herdr.seen "0")))
        (r-done    '(:address "t3" :state "live" :status (:state "idle") :turn 3 :labels (:herdr.seen "2")))
        (r-idle    '(:address "t4" :state "live" :status (:state "idle") :turn 3 :labels (:herdr.seen "3")))
        (r-noseen  '(:address "t5" :state "live" :status (:state "idle") :turn 3 :labels nil))
        (r-pinned  '(:address "t6" :state "live" :status (:state "idle") :turn 1 :labels (:herdr.seen "1" :herdr.pinned "1")))
        (r-child   '(:address "t7" :state "live" :parent "t1" :status (:state "working") :turn 0 :labels nil)))
    ;; Status words per herdr-app/docs/labels.md
    (should (equal (herdrel-terminal-status-word r-blocked) "blocked"))
    (should (equal (herdrel-terminal-status-word r-working) "working"))
    (should (equal (herdrel-terminal-status-word r-done) "done"))
    (should (equal (herdrel-terminal-status-word r-idle) "idle"))
    ;; Missing herdr.seen is NOT 0 -> stays "idle", not "done".
    (should (equal (herdrel-terminal-status-word r-noseen) "idle"))
    (should (herdrel-terminal-unread-p r-done))
    (should-not (herdrel-terminal-unread-p r-noseen))
    (should (herdrel-terminal-pinned-p r-pinned))
    (should-not (herdrel-terminal-pinned-p r-idle))
    ;; Attention rank: blocked(0) < done(1), working/idle => nil.
    (should (eql (herdrel-terminal-attention-rank r-blocked) 0))
    (should (eql (herdrel-terminal-attention-rank r-done) 1))
    (should (null (herdrel-terminal-attention-rank r-working)))
    (should (null (herdrel-terminal-attention-rank r-idle)))

    ;; Tree ordering: pinned first, then blocked (with its child t7 at depth 1), then done, then working.
    (let ((herdrel--state (herdrel-state-create))
          (herdrel--doc nil)
          (herdrel--machines nil)
          (herdrel--conn nil))
      (herdrel-state-apply-snapshot
       herdrel--state
       (list :seq 1 :terminals (vector r-idle r-working r-child r-done r-blocked r-pinned)))
      (let* ((ordered (herdrel-ui-ordered-terminals t))
             (summary (mapcar (lambda (p) (cons (plist-get (car p) :address) (cdr p))) ordered)))
        (should (equal (nth 0 summary) '("t6" . 0))) ; pinned
        (should (equal (nth 1 summary) '("t1" . 0))) ; blocked root
        (should (equal (nth 2 summary) '("t7" . 1))) ; sub-agent of t1
        (should (equal (nth 3 summary) '("t3" . 0))) ; unread done
        (should (equal (nth 4 summary) '("t2" . 0))) ; working
        (should (equal (nth 5 summary) '("t4" . 0)))))))

(ert-deftest herdrel-p1-completion-metadata-category-and-grouping ()
  "Verify `completing-read' table exposes category, group-function, and affixation."
  (let* ((herdrel--doc '(:groups [(:name "backend" :terminals ["t1"])]))
         (r1 '(:address "t1" :state "live" :name "api" :cwd "/tmp"
                        :status (:state "working") :labels (:herdr.pinned "1")))
         (r2 '(:address "box/t2" :state "live" :title "remote" :cwd "/srv"
                        :status (:state "blocked") :labels nil))
         (tbl (herdrel-ui--completion-table (list (cons r1 0) (cons r2 0))))
         (meta (funcall tbl "" nil 'metadata))
         (group-fn (cdr (assq 'group-function (cdr meta))))
         (affix-fn (cdr (assq 'affixation-function (cdr meta)))))
    (should (eq (cdr (assq 'category (cdr meta))) 'herdrel-terminal))
    (should (equal (funcall group-fn "t1" nil) "backend"))
    (should (equal (funcall group-fn "box/t2" nil) "Machine: box"))
    (let ((affixed (funcall affix-fn '("t1" "box/t2"))))
      (should (= (length affixed) 2))
      (should (string-match-p "★" (nth 1 (car affixed))))
      (should (string-match-p "working" (nth 2 (car affixed))))
      (should (string-match-p "blocked" (nth 2 (cadr affixed)))))))

;;; =====================================================================
;;; Isolated Herdr Core E2E Test (Full P1 MVP Workflow)
;;; =====================================================================

(ert-deftest herdrel-int-p1-full-mvp-workflow ()
  "Verify full P1 MVP against isolated Core: groups, run, list, pin/unread, diff, file, reconnect."
  (let* ((tmp (format "/tmp/hp1-%d-%d" (emacs-pid) (random 10000)))
         (repo-dir (expand-file-name "repo" tmp))
         (hc (or (getenv "HERDREL_TEST_HC") (herdrel-transport-find-hc)))
         (process-environment
          (append (list (format "HC_SESSION=hp1-%d-%d" (emacs-pid) (random 10000))
                        (concat "XDG_STATE_HOME=" (expand-file-name "s" tmp))
                        (concat "XDG_CONFIG_HOME=" (expand-file-name "c" tmp))
                        (concat "XDG_RUNTIME_DIR=" (expand-file-name "r" tmp)))
                  process-environment))
         ;; Isolate global session vars for test cleanliness.
         (herdrel--conn nil)
         (herdrel--state nil)
         (herdrel--machines nil)
         (herdrel--doc nil)
         (herdrel--doc-version 0)
         (herdrel--buffers (make-hash-table :test 'equal))
         (herdrel--seen-written (make-hash-table :test 'equal))
         (herdrel--last-status (make-hash-table :test 'equal))
         (herdrel--reconnect-timer nil)
         (herdrel--reconnect-attempt 0)
         (herdrel--manual-disconnect nil)
         (herdrel-auto-reconnect nil)
         (herdrel-kill-buffer-on-exit nil)
         (addr nil)
         (vt-buf nil))
    (make-directory (expand-file-name "s" tmp) t)
    (make-directory (expand-file-name "c" tmp) t)
    (make-directory (expand-file-name "r" tmp) t)
    (make-directory repo-dir t)
    (unwind-protect
        (progn
          ;; Prepare tiny git repo with an unstaged change to test `herdrel-diff' & `file.read'.
          (let ((default-directory repo-dir))
            (call-process "git" nil nil nil "init" "-q")
            (call-process "git" nil nil nil "config" "user.email" "test@example.com")
            (call-process "git" nil nil nil "config" "user.name" "Test")
            (with-temp-file (expand-file-name "hello.txt" repo-dir)
              (insert "line1\n"))
            (call-process "git" nil nil nil "add" "hello.txt")
            (call-process "git" nil nil nil "commit" "-q" "-m" "init")
            (with-temp-file (expand-file-name "hello.txt" repo-dir)
              (insert "line1\nline2-modified\n")))

          ;; 1. Connect to isolated Core.
          (herdrel-connect (list hc "connect"))
          (should (herdrel-connected-p))

          ;; 2. Create & rename logical group in `herdrel' doc (never touching `herdr-app`).
          (herdrel-group-create "alpha")
          (should (member "alpha" (herdrel-group-names)))
          (herdrel-group-rename "alpha" "agents")
          (should (member "agents" (herdrel-group-names)))
          (should-not (member "alpha" (herdrel-group-names)))
          (let ((app-doc (herdrel-state-doc-get herdrel--conn "herdr-app")))
            (should (null (plist-get app-doc :value)))
            (should (= (plist-get app-doc :version) 0)))

          ;; 3. Create a live terminal in group "agents" that reports OSC 7501 working -> idle.
          (let* ((script "printf '\\033]7501;state=working\\007'; sleep 0.15; printf '\\033]7501;state=idle\\007READY-P1\\r\\n'; sleep 10")
                 (pair (herdrel-create-terminal
                        :argv (list "/bin/sh" "-c" script)
                        :cwd repo-dir
                        :name "demo-agent"
                        :group "agents")))
            (setq addr (car pair)
                  vt-buf (cdr pair))
            (should (stringp addr))
            (should (buffer-live-p vt-buf)))

          ;; Wait until turn=1 arrives via events channel.
          (should (herdrel-p1-test--wait-until
                   (lambda ()
                     (let ((rec (herdrel-state-terminal herdrel--state addr)))
                       (and rec (>= (or (plist-get rec :turn) 0) 1))))
                   5.0))

          ;; 4. Verify `herdrel-list' renders the unified overview with address, name & group filter.
          (herdrel-list :group "agents")
          (with-current-buffer "*herdrel-agents*"
            (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p addr txt))
              (should (string-match-p "demo-agent" txt))
              (should (string-match-p "g:agents" header-line-format))))

          ;; 5. Pin, mark unread, rename -> verify Core labels update via event stream.
          (herdrel-set-pinned addr t)
          (herdrel-mark-unread addr)
          (herdrel-rename-terminal addr "renamed-agent")
          (should (herdrel-p1-test--wait-until
                   (lambda ()
                     (let ((rec (herdrel-state-terminal herdrel--state addr)))
                       (and rec
                            (herdrel-terminal-pinned-p rec)
                            (herdrel-terminal-unread-p rec)
                            (equal (herdrel-terminal-display-name rec) "renamed-agent"))))
                   4.0))
          ;; Duplicate a pinned VT into a separate, unpinned Core terminal.
          (let* ((pair (with-current-buffer vt-buf
                         (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "sleep 5")))
                           (herdrel-duplicate))))
                 (copy (car pair)))
            (unwind-protect
                (progn
                  (should-not (equal copy addr))
                  (should (herdrel-p1-test--wait-until
                           (lambda ()
                             (let ((rec (herdrel-state-terminal herdrel--state copy)))
                               (and rec (equal (herdrel-terminal-group rec) "agents")
                                    (file-equal-p (plist-get rec :cwd) repo-dir)
                                    (not (herdrel-terminal-pinned-p rec))))))))
              (when (buffer-live-p (cdr pair)) (kill-buffer (cdr pair)))
              (ignore-errors (herdrel-kill-terminal copy))))
          ;; Unpin removes `herdr.pinned`.
          (herdrel-set-pinned addr nil)
          (should (herdrel-p1-test--wait-until
                   (lambda ()
                     (not (herdrel-terminal-pinned-p
                           (herdrel-state-terminal herdrel--state addr))))
                   4.0))

          ;; 6. Verify Core `file.read` & `herdrel-diff` (`machine.exec` + `diff-mode`).
          (let ((fres (herdrel-read-file-via-core "hello.txt" :cwd repo-dir)))
            (should (string-match-p "line2-modified" (plist-get fres :text))))
          (herdrel-diff addr)
          (let ((diff-buf (get-buffer (format "*herdrel-diff: %s*" addr))))
            (should (buffer-live-p diff-buf))
            (with-current-buffer diff-buf
              (should (derived-mode-p 'diff-mode))
              (should (string-match-p "\\+line2-modified"
                                      (buffer-substring-no-properties (point-min) (point-max)))))
            (kill-buffer diff-buf))

          ;; 7. Disconnect & reconnect: surviving terminal, group, and open buffer recover!
          (herdrel-disconnect)
          (should-not (herdrel-connected-p))
          (herdrel-connect (list hc "connect"))
          (should (herdrel-connected-p))
          (should (herdrel-state-terminal herdrel--state addr))
          (should (equal (herdrel-terminal-group (herdrel-state-terminal herdrel--state addr))
                         "agents"))
          ;; Open VT buffer was automatically reattached.
          (should (integerp (buffer-local-value 'herdrel-vt--channel vt-buf)))

          ;; 8. Explicit kill & rm clean up Core terminal record.
          (herdrel-kill-terminal addr)
          (should (herdrel-p1-test--wait-until
                   (lambda ()
                     (equal (plist-get (herdrel-state-terminal herdrel--state addr) :state)
                            "finished"))
                   4.0))
          (herdrel-remove-terminal addr)
          (should (herdrel-p1-test--wait-until
                   (lambda ()
                     (null (herdrel-state-terminal herdrel--state addr)))
                   4.0))
          (should (buffer-live-p vt-buf))
          (kill-buffer vt-buf)

          ;; 9. Only the parent shell's exit can close the buffer.
          (dolist (case '((nil 0 nil) (success 7 nil) (success 0 t) (t 7 t)))
            (ert-info ((format "Exit policy, code, expected cleanup: %S" case))
              (let* ((herdrel-kill-buffer-on-exit (car case))
                     (pair (herdrel-create-terminal :argv '("/bin/sh" "-s") :cwd repo-dir))
                     (final-output nil))
                (setq addr (car pair) vt-buf (cdr pair))
                (with-current-buffer vt-buf
                  (add-hook 'herdrel-vt-close-hook
                            (lambda (buf _)
                              (with-current-buffer buf
                                (ghostel-force-redraw)
                                (setq final-output (buffer-string))))
                            nil t)
                  (ghostel-send-string "sh -c 'exit 7'; echo CHILD-$?\n" t))
                (should (herdrel-p1-test--wait-until
                         (lambda ()
                           (with-current-buffer vt-buf
                             (ghostel-force-redraw)
                             (string-match-p "CHILD-7" (buffer-string))))))
                (with-current-buffer vt-buf
                  (ghostel-send-string (format "echo FINAL-$((2+3)); exit %d\n" (cadr case)) t))
                (should (herdrel-p1-test--wait-until (lambda () final-output)))
                (should (string-match-p "FINAL-5" final-output))
                (should (herdrel-p1-test--wait-until
                         (lambda ()
                           (equal (plist-get (herdrel-state-terminal herdrel--state addr) :state)
                                  "finished"))))
                (if (nth 2 case)
                    (progn
                      (should (herdrel-p1-test--wait-until
                               (lambda () (not (buffer-live-p vt-buf)))))
                      (should-not (gethash addr herdrel--buffers)))
                  (should (buffer-live-p vt-buf))
                  (kill-buffer vt-buf))))))
      ;; Guaranteed cleanup
      (when (get-buffer "*herdrel-agents*") (kill-buffer "*herdrel-agents*"))
      (when (get-buffer "*herdrel-machines*") (kill-buffer "*herdrel-machines*"))
      (when (buffer-live-p vt-buf) (kill-buffer vt-buf))
      (when (and addr (herdrel-connected-p))
        (ignore-errors (herdrel-kill-terminal addr)))
      (ignore-errors (herdrel-disconnect))
      (ignore-errors (call-process hc nil nil nil "server" "stop"))
      (ignore-errors (delete-directory tmp t)))))

(provide 'herdrel-p1-test)
;;; herdrel-p1-test.el ends here
