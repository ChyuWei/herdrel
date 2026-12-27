;;; herdrel-p2-test.el --- Unit and isolated Core E2E tests for P2 extras -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'repeat)
(require 'herdrel)

;;; =====================================================================
;;; Pure Unit Tests (P2.1 - P2.6)
;;; =====================================================================

(ert-deftest herdrel-navigation-repeat-opt-in ()
  "Leave repeat mode and unrelated commands alone."
  (let ((was-enabled (bound-and-true-p repeat-mode))
        (previous (get 'herdrel-prev 'repeat-map)))
    (should-not herdrel-navigation-repeat-mode)
    (unwind-protect
        (progn
          (put 'herdrel-prev 'repeat-map 'custom-repeat-map)
          (herdrel-navigation-repeat-mode 1)
          (should (eq was-enabled (bound-and-true-p repeat-mode)))
          (should (eq (get 'herdrel-prev 'repeat-map) 'custom-repeat-map))
          (dolist (command '(herdrel-next herdrel-next-attention))
            (should (eq (get command 'repeat-map)
                        'herdrel-navigation-repeat-map)))
          (dolist (key '("s" "j" "r" "k"))
            (should-not (lookup-key herdrel-navigation-repeat-map key)))
          (herdrel-navigation-repeat-mode -1)
          (should (eq (get 'herdrel-prev 'repeat-map) 'custom-repeat-map))
          (should-not (get 'herdrel-next 'repeat-map)))
      (herdrel-navigation-repeat-mode -1)
      (put 'herdrel-prev 'repeat-map previous))))

(ert-deftest herdrel-navigation-repeat-terminal-input ()
  "Repeat across Ghostel buffers and exit before typing a prompt."
  (let* ((was-enabled repeat-mode)
         (one (herdrel-vt--make-terminal "*repeat-one*" 24 80))
         (two (herdrel-vt--make-terminal "*repeat-two*" 24 80))
         (targets (list (cons "t1" one) (cons "t2" two)))
         (pairs '(((:address "t1" :state "live"
                    :status (:state "blocked")) . 0)
                  ((:address "t2" :state "live"
                    :status (:state "blocked")) . 0)))
         opened sent)
    (unwind-protect
        (save-window-excursion
          (repeat-mode 1)
          (herdrel-navigation-repeat-mode 1)
          (dolist (target targets)
            (with-current-buffer (cdr target)
              (setq-local herdrel-vt--address (car target))
              (use-local-map (copy-keymap (current-local-map)))
              (local-set-key (kbd "C-x j") herdrel-command-map)))
          (switch-to-buffer one)
          (cl-letf (((symbol-function 'herdrel-ensure-connected) #'ignore)
                    ((symbol-function 'herdrel--ordered-terminals)
                     (lambda (&rest _) pairs))
                    ((symbol-function 'herdrel-open-terminal)
                     (lambda (address)
                       (push address opened)
                       (switch-to-buffer (cdr (assoc address targets)))))
                    ((symbol-function 'herdrel-vt--send)
                     (lambda (bytes) (push bytes sent))))
            (execute-kbd-macro (kbd "C-x j n n p a a RET a d d"))
            (should (equal (reverse opened) '("t2" "t1" "t2" "t1" "t2")))
            (should (equal (apply #'concat (reverse sent)) "add"))
            (should-not repeat-in-progress)
            (setq sent nil)
            (execute-kbd-macro (kbd "C-x j a x n"))
            (should (equal (apply #'concat (reverse sent)) "xn"))
            (herdrel-navigation-repeat-mode -1)
            (setq sent nil)
            (execute-kbd-macro (kbd "C-x j n a"))
            (should (equal sent '("a")))))
      (herdrel-navigation-repeat-mode -1)
      (unless was-enabled (repeat-mode -1))
      (kill-buffer one)
      (kill-buffer two))))

(ert-deftest herdrel-p2-region-context-and-compose ()
  "Verify `herdrel-format-region-context' and `herdrel-compose' send flow."
  (let ((sent nil))
    (cl-letf (((symbol-function 'herdrel-send-text)
               (lambda (addr text &optional _force)
                 (push (cons addr text) sent))))
      (with-temp-buffer
        (emacs-lisp-mode)
        (insert "(defun foo ()\n  (+ 1 2))\n")
        (let ((ctx (herdrel-format-region-context (point-min) (point-max) "Please refactor:")))
          (should (string-prefix-p "Please refactor:\n\n" ctx))
          (should (string-match-p ":L1-L2`" ctx))
          (should (string-match-p "```elisp\n(defun foo ()" ctx)))
        ;; Test compose buffer with active region
        (set-mark (point-min))
        (goto-char (point-max))
        (activate-mark)
        (let ((cbuf (herdrel-compose "t7")))
          (should (buffer-live-p cbuf))
          (with-current-buffer cbuf
            (should (derived-mode-p 'herdrel-compose-mode))
            (should (equal herdrel-compose--target "t7"))
            (should (string-match-p "```elisp" (buffer-string)))
            (goto-char (point-max))
            (insert "Add docstring.")
            (herdrel-compose-send))
          (should-not (buffer-live-p cbuf))
          (should (= (length sent) 1))
          (should (equal (caar sent) "t7"))
          (should (string-match-p "Add docstring\\." (cdar sent))))))))

(ert-deftest herdrel-compose-explicit-draft ()
  "Prefer explicit text over the region and preserve unsent drafts."
  (save-window-excursion
    (let ((address (make-temp-name "draft-")) first second)
      (unwind-protect
          (cl-letf (((symbol-function 'herdrel-send-text)
                     (lambda (&rest _) (ert-fail "Unexpected send"))))
            (with-temp-buffer
              (let ((transient-mark-mode t))
                (insert "Ignore this selection")
                (set-mark (point-min))
                (activate-mark)
                (setq first (herdrel-compose address (propertize "Review\n" 'read-only t)))
                (should (equal (buffer-string) "Review\n"))
                (should (equal herdrel-compose--target address))
                (insert "later")
                (setq second (herdrel-compose address "Another prompt"))
                (should-not (eq first second))
                (should (equal (buffer-string) "Another prompt"))
                (should (equal (with-current-buffer first (buffer-string)) "Review\nlater")))))
        (dolist (buf (list first second))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest herdrel-project-launch-uses-project-root-machine ()
  "Resolve the project root independently of the calling buffer's machine."
  (let ((root "/ssh:dev:/work/app/")
        (herdrel-machine-tramp-alist '(("box" . "/ssh:dev:/")))
        (herdrel-project-auto-group t)
        (herdrel-agent-command "claude")
        (current-prefix-arg nil)
        prompts)
    (cl-letf (((symbol-function 'herdrel-project-root) (lambda () root))
              ((symbol-function 'herdrel-ensure-connected) #'ignore)
              ((symbol-function 'herdrel-create-terminal) #'list)
              ((symbol-function 'herdrel-read-machine)
               (lambda (_ remote-only) (should remote-only) (push 'machine prompts) "lab"))
              ((symbol-function 'read-string)
               (lambda (&rest _) (push 'line prompts) "codex")))
      (should (equal (herdrel-project-run "")
                     '(:on "box" :cwd "/work/app/" :line nil :group "app")))
      (should (equal (herdrel-project-run-agent)
                     '(:on "box" :cwd "/work/app/" :line "claude" :group "app")))
      (should-not prompts)
      (let ((herdrel-agent-command '("codex" "--no-daemon")))
        (should (equal (herdrel-project-run-agent)
                       '(:on "box" :cwd "/work/app/"
                         :argv ("codex" "--no-daemon") :group "app"))))
      (let ((herdrel-agent-command nil))
        (should (equal (herdrel-project-run-agent)
                       '(:on "box" :cwd "/work/app/" :group "app"))))
      (dolist (herdrel-machine-tramp-alist
               '(nil (("box" . "/ssh:dev:") ("other" . "/ssh:dev:"))))
        (setq prompts nil)
        (let ((current-prefix-arg '(4)))
          (should (equal (herdrel-project-run-agent)
                         '(:on "lab" :cwd "/work/app/" :line "codex" :group "app")))
          (should (equal (reverse prompts) '(machine line)))))
      (setq root "/work/local/" prompts nil)
      (let ((default-directory "/ssh:dev:/work/")
            (herdrel-project-auto-group nil))
        (should (equal (herdrel-project-run "sh")
                       '(:on nil :cwd "/work/local/" :line "sh" :group nil)))
        (should-not prompts)))))

(ert-deftest herdrel-p2-project-filtering-and-tramp-sync ()
  "Verify project terminal filtering and optional TRAMP `default-directory' mapping."
  (let ((herdrel--state (herdrel-state-create))
        (herdrel--doc nil)
        (herdrel--machines nil)
        (herdrel--conn nil))
    (herdrel-state-apply-snapshot
     herdrel--state
     '(:seq 1 :terminals
            [(:address "t1" :state "live" :cwd "/tmp/proj-a/src" :labels nil)
             (:address "t2" :state "live" :cwd "/tmp/proj-b" :labels nil)
             (:address "box/t3" :state "live" :cwd "/tmp/proj-a" :labels nil)]))
    (let* ((matches (herdrel-project-terminals "/tmp/proj-a" t))
           (addrs (mapcar (lambda (p) (plist-get (car p) :address)) matches)))
      (should (equal addrs '("t1")))))

  ;; TRAMP mapping
  (let ((herdrel-machine-tramp-alist '(("box" . "/ssh:box:")))
        (buf (generate-new-buffer "*herdrel-tramp-test*")))
    (unwind-protect
        (progn
          (should (equal (herdrel-tramp-path "box" "/srv/app") "/ssh:box:/srv/app"))
          (should (null (herdrel-tramp-path "other" "/srv/app")))
          (with-current-buffer buf
            (setq-local default-directory "/tmp/")
            (herdrel-vt-sync-cwd buf "/srv/app" "other")
            (should (equal default-directory "/tmp/"))
            (herdrel-vt-sync-cwd buf "/srv/app" "box")
            (should (equal default-directory "/ssh:box:/srv/app/"))))
      (kill-buffer buf))))

(ert-deftest herdrel-p2-tramp-before-extras ()
  "Honor TRAMP mappings when the UI is loaded directly in a fresh Emacs."
  (with-temp-buffer
    (let ((status
           (call-process
            (expand-file-name invocation-name invocation-directory) nil t nil
            "-Q" "--batch" "--eval" (prin1-to-string `(setq load-path ',load-path))
            "-l" "herdrel-ui" "--eval"
            (prin1-to-string
             '(let ((herdrel-machine-tramp-alist '(("box" . "/ssh:box:"))))
                (require 'ert)
                (should-not (featurep 'herdrel-extras))
                (with-temp-buffer
                  (herdrel-vt-sync-cwd (current-buffer) "/srv/app" "box")
                  (should (equal default-directory "/ssh:box:/srv/app/")))
                (cl-letf (((symbol-function 'herdrel-ensure-connected) #'ignore)
                          ((symbol-function 'find-file)
                           (lambda (path) path))
                          ((symbol-function 'read-string)
                           (lambda (&rest _) (error "Unexpected Core fallback"))))
                  (should (equal (herdrel-find-file "box/t7" "file") "/ssh:box:/file"))))))))
      (unless (zerop status) (ert-fail (buffer-string))))))

(ert-deftest herdrel-p2-mode-line-counts-and-toggle ()
  "Verify `herdrel-mode-line-format' counts and minor mode registration."
  (let ((herdrel--state (herdrel-state-create)))
    (herdrel-state-apply-snapshot
     herdrel--state
     '(:seq 1 :terminals
            [(:address "t1" :state "live" :status (:state "blocked") :turn 1 :labels (:herdr.seen "1"))
             (:address "t2" :state "live" :status (:state "idle") :turn 3 :labels (:herdr.seen "2"))
             (:address "t3" :state "live" :status (:state "working") :turn 0 :labels (:herdr.seen "0"))]))
    (cl-letf (((symbol-function 'herdrel-connected-p) (lambda () t)))
      (let ((txt (herdrel-mode-line-format herdrel--state)))
        (should (string-match-p "1!" txt))
        (should (string-match-p "1✓" txt))
        (should (string-match-p "1…" txt)))
      (unwind-protect
          (progn
            (herdrel-mode-line-mode 1)
            (should (member '("" herdrel-mode-line-string) global-mode-string))
            (should (string-match-p "1!" herdrel-mode-line-string)))
        (herdrel-mode-line-mode -1)
        (should-not (member '("" herdrel-mode-line-string) global-mode-string))))))

(ert-deftest herdrel-p2-bookmark-and-desktop-record ()
  "Verify `bookmark.el' and `desktop.el' record generation on VT buffers."
  (let ((buf (generate-new-buffer "*herdrel-bm-test*"))
        (herdrel--state (herdrel-state-create))
        (herdrel--doc '(:groups [(:name "ops" :terminals ["t9"])])))
    (herdrel-state-apply-snapshot
     herdrel--state
     '(:seq 1 :terminals [(:address "t9" :state "live" :labels (:herdrel.group "ops"))]))
    (unwind-protect
        (with-current-buffer buf
          (setq-local herdrel-vt--address "t9")
          (setq-local herdrel-vt--core-id "core-p2")
          (setq-local herdrel-vt--observe-p nil)
          (let ((bm (herdrel-bookmark-make-record))
                (dt (herdrel-desktop-save-buffer "/tmp")))
            (should (equal (bookmark-prop-get bm 'herdrel-address) "t9"))
            (should (equal (bookmark-prop-get bm 'herdrel-core-id) "core-p2"))
            (should (eq (bookmark-prop-get bm 'handler) 'herdrel-bookmark-jump))
            (should (equal (bookmark-prop-get bm 'herdrel-group) "ops"))
            (should (equal dt '(:address "t9" :observe nil :core-id "core-p2")))))
      (kill-buffer buf))))

(ert-deftest herdrel-overview-key-hints-follow-evil-state ()
  "Show the active menu shortcut and leave Evil backward search available."
  (skip-unless (require 'evil nil t))
  (dolist (mode '(herdrel-agents-mode herdrel-machines-mode))
    (with-temp-buffer
      (funcall mode)
      (let ((menu (if (eq mode 'herdrel-machines-mode)
                      #'herdrel-ui--machines-menu #'herdrel-ui--agents-menu)))
        (evil-local-mode 1)
        (dolist (state '(normal motion))
          (evil-change-state state)
          (should (eq (key-binding "?") #'evil-search-backward))
          (should (eq (key-binding "g?") menu))
          (should (eq (key-binding "n") #'herdrel-run))
          (should (eq (key-binding "x") (if (eq mode 'herdrel-machines-mode)
                                           #'herdrel-machine-rm #'herdrel-rm)))
          (should-not (eq (key-binding "D") #'herdrel-machine-rm))
          (should (eq (key-binding "H") menu))
          (let ((hints (herdrel-ui--key-hints)))
            (should (string-prefix-p "g?:menu  q:quit" hints))
            (should (string-search (if (eq mode 'herdrel-machines-mode)
                                       "n:new  a:add  c:connect  x:forget  gr:refresh"
                                     "n:new  N:dup  x:remove")
                                   hints))))
        (evil-change-state 'emacs)
        (should (eq (key-binding "?") menu))
        (should (string-prefix-p "?:menu  q:quit  n:new" (herdrel-ui--key-hints)))))))

(ert-deftest herdrel-p2-evil-adaptation-non-conflicting ()
  "When `evil' is available, verify `herdrel--setup-evil' preserves `k'/`G' and binds `D'/`g?'."
  (skip-unless (require 'evil nil t))
  (herdrel--setup-evil)
  (should (eq herdrel-list-mode-map herdrel-agents-mode-map))
  (let ((normal-map (evil-get-auxiliary-keymap herdrel-agents-mode-map 'normal)))
    (should normal-map)
    (should (eq (lookup-key normal-map (kbd "D")) #'herdrel-kill))
    (should (eq (lookup-key normal-map (kbd "n")) #'herdrel-run))
    (should (eq (lookup-key normal-map (kbd "o")) #'herdrel-observe))
    (should (eq (lookup-key normal-map (kbd "q")) #'herdrel-ui--quit-window))
    (should (eq (lookup-key normal-map (kbd "N")) #'herdrel-duplicate))
    (should (eq (lookup-key normal-map (kbd "a")) #'herdrel-ui--agents-toggle-all))
    (should (eq (lookup-key normal-map (kbd "f")) #'herdrel-ui--agents-toggle-finished))
    (should (eq (lookup-key normal-map (kbd "gG")) #'herdrel-ui--agents-filter-group))
    (should (eq (lookup-key normal-map (kbd "g?")) #'herdrel-ui--agents-menu))
    (should (eq (lookup-key normal-map (kbd "gr")) #'herdrel-ui--agents-refresh))
    ;; `k' and `G' must NOT be overridden in Evil normal state so Vim motions stay intact!
    (should-not (eq (lookup-key normal-map (kbd "k")) #'herdrel-kill))
    (should-not (eq (lookup-key normal-map (kbd "G")) #'herdrel-ui--agents-filter-group)))
  (let ((machines (evil-get-auxiliary-keymap herdrel-machines-mode-map 'normal)))
    (should (eq (lookup-key machines (kbd "N")) #'herdrel-run))
    (should (eq (lookup-key machines (kbd "gr")) #'herdrel-refresh-machines))
    (should (eq (lookup-key machines (kbd "q")) #'herdrel-ui--quit-window)))
  (should (eq (evil-initial-state 'herdrel-compose-mode) 'insert)))

;;; =====================================================================
;;; Isolated Herdr Core E2E Test (Chunked `terminal.put_*` & Bookmark Restore)
;;; =====================================================================

(ert-deftest herdrel-int-p2-chunked-upload-and-bookmark-jump ()
  "Verify chunked `terminal.put_begin/chunk/finish' and `herdrel-bookmark-jump' on live Core."
  (let* ((tmp (format "/tmp/hp2-%d-%d" (emacs-pid) (random 10000)))
         (hc (or (getenv "HERDREL_TEST_HC") (herdrel-transport-find-hc)))
         (process-environment
          (append (list (format "HC_SESSION=hp2-%d-%d" (emacs-pid) (random 10000))
                        (concat "XDG_STATE_HOME=" (expand-file-name "s" tmp))
                        (concat "XDG_CONFIG_HOME=" (expand-file-name "c" tmp))
                        (concat "XDG_RUNTIME_DIR=" (expand-file-name "r" tmp)))
                  process-environment))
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
         ;; Force multiple chunks (3 chunks for ~10 KiB payload).
         (herdrel-put-chunk-size 4096)
         (addr nil)
         (vt-buf nil)
         (restored-buf nil))
    (make-directory (expand-file-name "s" tmp) t)
    (make-directory (expand-file-name "c" tmp) t)
    (make-directory (expand-file-name "r" tmp) t)
    (unwind-protect
        (progn
          (herdrel-connect (list hc "connect"))
          (let ((pair (herdrel-create-terminal :argv (list "/bin/sh" "-c" "sleep 10"))))
            (setq addr (car pair)
                  vt-buf (cdr pair)))

          ;; 1. Chunked file upload via `terminal.put_begin/chunk/finish'
          (let* ((src (expand-file-name "payload.bin" tmp))
                 (expected (apply #'unibyte-string
                                  (cl-loop for i below 10000 collect (mod i 256)))))
            (with-temp-file src
              (set-buffer-multibyte nil)
              (insert expected))
            (let* ((res (herdrel-put-local-file addr src))
                   (uploaded-path (plist-get res :path)))
              (should (stringp uploaded-path))
              (should (= (plist-get res :bytes) 10000))
              (should (file-readable-p uploaded-path))
              (let ((actual (with-temp-buffer
                              (set-buffer-multibyte nil)
                              (insert-file-contents-literally uploaded-path)
                              (buffer-string))))
                (should (equal actual expected)))))

          ;; 2. Bookmark record -> kill buffer (detach) -> `herdrel-bookmark-jump' reattaches!
          (let ((bm (with-current-buffer vt-buf
                      (herdrel-bookmark-make-record))))
            (kill-buffer vt-buf)
            (setq vt-buf nil)
            (setq restored-buf (herdrel-bookmark-jump bm))
            (should (buffer-live-p restored-buf))
            (should (equal (buffer-local-value 'herdrel-vt--address restored-buf) addr))
            (should (integerp (buffer-local-value 'herdrel-vt--channel restored-buf)))))
      (when (buffer-live-p restored-buf) (kill-buffer restored-buf))
      (when (buffer-live-p vt-buf) (kill-buffer vt-buf))
      (when (and addr (herdrel-connected-p))
        (ignore-errors (herdrel-kill-terminal addr)))
      (ignore-errors (herdrel-disconnect))
      (ignore-errors (call-process hc nil nil nil "server" "stop"))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest herdrel-p2-readonly-goto-address-lifecycle ()
  "Enable `goto-address-mode' only while read-only, tearing down `jit-lock-mode'."
  (let ((buf (herdrel-vt--make-terminal "*herdrel-goto-address*" 24 80)))
    (unwind-protect
        (with-current-buffer buf
          (should-not (memq #'herdrel-vt--setup-readonly-navigation
                            (default-value 'ghostel-readonly-enter-hook)))
          (should-not (memq #'herdrel-vt--teardown-readonly-navigation
                            (default-value 'ghostel-readonly-change-hook)))
          (setq-local herdrel-vt--address "t1")
          (let ((herdrel-vt-readonly-goto-address t))
            ;; Live input mode starts without goto-address or jit-lock.
            (should-not (bound-and-true-p goto-address-mode))
            (should-not (bound-and-true-p jit-lock-mode))
            ;; Entering copy mode enables managed goto-address-mode.
            (ghostel-copy-mode)
            (should (bound-and-true-p goto-address-mode))
            (should herdrel-vt--managed-goto-address)
            ;; Leaving copy mode disables goto-address-mode and jit-lock-mode.
            (ghostel-readonly-exit)
            (should-not (bound-and-true-p goto-address-mode))
            (should-not (bound-and-true-p jit-lock-mode))
            (should-not herdrel-vt--managed-goto-address)
            ;; User-enabled goto-address-mode is preserved across readonly exit.
            (goto-address-mode 1)
            (ghostel-copy-mode)
            (should-not herdrel-vt--managed-goto-address)
            (ghostel-readonly-exit)
            (should (bound-and-true-p goto-address-mode))
            (goto-address-mode -1))
          ;; Disabled option leaves goto-address-mode off in copy mode.
          (let ((herdrel-vt-readonly-goto-address nil))
            (ghostel-copy-mode)
            (should-not (bound-and-true-p goto-address-mode))
            (ghostel-readonly-exit)))
      (kill-buffer buf))))

(provide 'herdrel-p2-test)
;;; herdrel-p2-test.el ends here
