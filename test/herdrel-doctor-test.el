;;; herdrel-doctor-test.el --- Read-only diagnostics -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Exercise offline diagnostics and simulated Core and release responses.

;;; Code:

(require 'ert)
(require 'herdrel)
(require 'herdrel-doctor)

(defvar ghostel--minimum-module-version)

(ert-deftest herdrel-doctor-offline-refresh-and-copy ()
  (let ((herdrel--conn nil)
        (herdrel--reconnect-timer nil)
        (process-environment (copy-sequence process-environment))
        copied)
    (setenv "HC_SESSION" "private-session")
    (setenv "HC_SOCKET" "/private/socket")
    (cl-letf (((symbol-function 'herdrel-connect)
               (lambda (&rest _) (ert-fail "Connected")))
              ((symbol-function 'ghostel-ensure-module)
               (lambda () (ert-fail "Installed")))
              ((symbol-function 'herdrel-transport-find-hc)
               (lambda () "/private/bin/hc"))
              ((symbol-function 'kill-new)
               (lambda (text &rest _) (setq copied text))))
      (with-temp-buffer
        (herdrel-doctor-mode)
        (herdrel-doctor--refresh)
        (should buffer-read-only)
        (should (string-match-p "private-session" (buffer-string)))
        (should (string-match-p "Size control +Unknown" (buffer-string)))
        (should (eq (key-binding "q") 'quit-window))
        (setenv "HC_SESSION" "private-new")
        (call-interactively (key-binding "g"))
        (should (string-match-p "private-new" (buffer-string)))
        (call-interactively (key-binding "w"))
        (should (string-match-p "Disconnected" copied))
        (should (string-match-p (regexp-quote (format "(%s)" system-type)) copied))
        (dolist (field '("hc executable" "HC_SESSION" "HC_SOCKET"))
          (should (string-match-p (concat "^  " field " +\\[redacted\\]$") copied)))
        (dolist (field '("Library" "Module file"))
          (when (string-match-p (concat "^  " field " +") (buffer-string))
            (should (string-match-p (concat "^  " field " +\\[redacted\\]$") copied))))
        (should-not (string-match-p "private" copied))))))

(ert-deftest herdrel-doctor-legacy-bridge-and-outdated-module ()
  (let ((ghostel--minimum-module-version "0.68.0"))
    (cl-letf (((symbol-function 'ghostel-make-terminal)
               (lambda (_target _rows _cols)))
              ((symbol-function 'ghostel--module-version) (lambda () "0.65.0")))
      (with-temp-buffer
        (herdrel-doctor--ghostel t t)
        (should (string-match-p "Bridge API +Incompatible" (buffer-string)))
        (should (string-match-p "Module check +Outdated" (buffer-string)))
        (should (string-match-p "restart Emacs" (buffer-string)))))))

(ert-deftest herdrel-doctor-missing-dependencies ()
  (let ((ghostel--minimum-module-version nil))
    (cl-letf (((symbol-function 'locate-library) (lambda (&rest _) nil))
              ((symbol-function 'herdrel-transport-find-hc)
               (lambda () (error "Private path"))))
      (with-temp-buffer
        (herdrel-doctor--environment)
        (herdrel-doctor--ghostel nil nil)
        (should (string-match-p "Package on disk +Missing" (buffer-string)))
        (should (string-match-p "Native module +Not loaded" (buffer-string)))
        (should (string-match-p "hc executable +Not found" (buffer-string)))
        (should (next-button (point-min)))))))

(ert-deftest herdrel-doctor-cached-snapshot ()
  (let ((herdrel--conn 'mock)
        (herdrel--connect-env '(("HC_SESSION" . "snapshot-session")))
        (herdrel--machines '((:name "private-machine")))
        (herdrel--state (herdrel-state-create))
        (herdrel-state-change-hook nil))
    (herdrel-state-apply-snapshot
     herdrel--state '(:terminals [(:address "t1" :state "live" :template "pi")
                                  (:address "t2" :state "live")
                                  (:address "t3" :state "finished"
                                            :template "pi")]))
    (setf (herdrel-state-channel herdrel--state) 42)
    (cl-letf (((symbol-function 'jsonrpc-running-p) (lambda (_) t))
              ((symbol-function 'herdrel-rpc-request)
               (lambda (&rest _) (ert-fail "RPC")))
              ((symbol-function 'herdrel-rpc-hello-result)
               (lambda (_) '(:version "0.1.23" :features ["automatic_input"]
                                      :methods ["machine.list"]))))
      (with-temp-buffer
        (herdrel-doctor--connection)
        (dolist (pattern '("snapshot-session" "Event subscription +Active"
                           "Automatic input +Supported"
                           "Size control +Not advertised"
                           "Remote machines +Supported" "Live terminals +2"
                           "Live agents +1" "Cached machines +1"))
          (should (string-match-p pattern (buffer-string))))
        (should-not (string-match-p "private-machine" (buffer-string)))))))

(ert-deftest herdrel-doctor-failure-and-recovery ()
  (let ((herdrel--conn nil) (herdrel--state nil) (herdrel--connect-env nil)
        (herdrel--connect-command nil) (herdrel--manual-disconnect nil)
        (herdrel--last-connection-error nil) (herdrel--hooks-installed t)
        (herdrel--core-id "test") (herdrel--reconnect-attempt 0)
        (herdrel--reconnect-timer nil) (herdrel-auto-reconnect nil)
        (herdrel-ui-refresh-hook nil)
        (fail t))
    (cl-letf (((symbol-function 'herdrel-rpc-connect)
               (lambda (&rest _)
                 (if fail (error "Refused: /private/secret") 'mock)))
              ((symbol-function 'herdrel-rpc-hello-result)
               (lambda (_) '(:core (:id "test"))))
              ((symbol-function 'herdrel-state-subscribe) #'ignore)
              ((symbol-function 'herdrel--on-state-change) #'ignore)
              ((symbol-function 'herdrel-refresh-machines) #'ignore)
              ((symbol-function 'herdrel-refresh-doc) #'ignore)
              ((symbol-function 'herdrel--reattach-open-buffers) #'ignore))
      (should-error (herdrel-connect))
      (with-temp-buffer
        (herdrel-doctor-mode)
        (herdrel-doctor--refresh)
        (should (string-match-p "/private/secret" (buffer-string)))
        (let ((report (apply #'concat (reverse herdrel-doctor--report))))
          (should (string-match-p "Connection failed" report))
          (should-not (string-match-p "secret" report))))
      (setq fail nil)
      (herdrel-connect)
      (should-not herdrel--last-connection-error)
      (herdrel--on-disconnect 'stale "old")
      (should-not herdrel--last-connection-error)
      (herdrel--on-disconnect 'mock "broken pipe")
      (should (equal (cdr herdrel--last-connection-error) "broken pipe")))))

(ert-deftest herdrel-doctor-local-settings-and-refresh ()
  (require 'winner)
  (let ((winner-mode t)
        (winner-mode-map (make-sparse-keymap))
        (herdrel--conn nil)
        (herdrel-vt-osc52-agents '("private-agent"))
        (ghostel-enable-osc52 t))
    (define-key winner-mode-map (kbd "C-c") (make-sparse-keymap))
    (should (eq (lookup-key herdrel-command-map "D") 'herdrel-doctor))
    (with-temp-buffer
      (herdrel-doctor-mode)
      (herdrel-doctor--refresh)
      (should (string-match-p "Herdrel +[0-9]" (buffer-string)))
      (should (string-match-p "May intercept SIGINT" (buffer-string)))
      (should (string-match-p "Agent allowlist" (buffer-string)))
      (let ((warnings herdrel-doctor--warnings)
            (unknown herdrel-doctor--unknown))
        (setq herdrel-vt-osc52-agents nil)
        (define-key winner-mode-map (kbd "C-c") nil)
        (herdrel-doctor--refresh)
        (should (equal (1- warnings) herdrel-doctor--warnings))
        (should (equal unknown herdrel-doctor--unknown))
        (should (string-match-p "Globally enabled" (buffer-string)))
        (should-not (string-match-p "May intercept SIGINT" (buffer-string)))))))

(ert-deftest herdrel-doctor-old-core-and-empty-agents ()
  (let ((herdrel--conn 'mock) (herdrel--state (herdrel-state-create))
        (herdrel--machines '((:name "private") (:name "other")))
        (herdrel-machine-tramp-alist '(("private" . "/ssh:private:")))
        (herdrel-state-change-hook nil)
        (herdrel--buffers (make-hash-table)))
    (herdrel-state-apply-snapshot herdrel--state
                                  '(:terminals [(:address "t1" :state "live")]))
    (setf (herdrel-state-channel herdrel--state) 10)
    (cl-letf (((symbol-function 'jsonrpc-running-p) (lambda (_) t))
              ((symbol-function 'herdrel-rpc-hello-result)
               (lambda (_) '(:version "0.1.21-dev"))))
      (with-temp-buffer
        (setq-local herdrel-vt--conn 'mock
                    herdrel-vt--channel 8 herdrel-vt--observe-p t)
        (puthash 'one (current-buffer) herdrel--buffers)
        (herdrel-doctor--connection)
        (should (string-match-p "Press a in Agents"
                                (apply #'concat herdrel-doctor--report)))
        (dolist (pattern '("Below the tested baseline" "Press a in Agents"
                           "1 mapped, 1 unmapped" "1 attached (1 observing)"))
          (should (string-match-p pattern (buffer-string))))))))

(ert-deftest herdrel-doctor-unloaded-ghostel ()
  (let* ((dir (make-temp-file "doctor-ghostel" t))
         (ghostel-module-directory dir)
         (ghostel--minimum-module-version nil)
         (load-path (cons dir load-path)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "ghostel.el" dir)
            (insert ";;; ghostel.el --- Testing\n"
                    ";; Package-Version: 20261206.1854\n"
                    "(cl-defun ghostel-make-terminal (buf &key "
                    "(size '(80 . 24)) send resize send-files))\n"
                    "(error \"Never load this file\")"))
          (with-temp-file (expand-file-name "ghostel-module-install.el" dir)
            (insert "(defconst ghostel--minimum-module-version \"0.67.0\")"))
          (with-temp-file
              (expand-file-name
               (concat "ghostel-module" module-file-suffix) dir))
          (with-temp-file (expand-file-name "ghostel-module.version" dir)
            (insert "0.66.0-dev\n"))
          (with-temp-buffer
            (herdrel-doctor--ghostel nil nil)
            (dolist (pattern '("Keyword signature on disk"
                               "On-disk version +0.66.0"
                               "Required module +0.67.0"
                               "Module check +Outdated"))
              (should (string-match-p pattern (buffer-string))))))
      (delete-directory dir t))))

(ert-deftest herdrel-doctor-dev-baseline ()
  (should-not (herdrel-doctor--older-p "0.68.0-dev" "0.68.0"))
  (should (herdrel-doctor--older-p "0.67.0" "0.68.0-dev"))
  (should-not (herdrel-doctor--older-p "0.1.24-dev" "0.1.23"))
  (should-not (herdrel-doctor--version "0.68.0-DEV")))

(ert-deftest herdrel-doctor-connect-protects-other-buffers ()
  (dolist (action '(switch close change-mode))
    (with-temp-buffer
      (insert "keep")
      (let ((other (current-buffer))
            (doctor (generate-new-buffer " *test-doctor*")))
        (unwind-protect
            (with-current-buffer doctor
              (herdrel-doctor-mode)
              (cl-letf (((symbol-function 'herdrel-connected-p) #'ignore)
                        ((symbol-function 'herdrel-connect)
                         (lambda ()
                           (pcase action
                             ('close (kill-buffer doctor))
                             ('change-mode (fundamental-mode)))
                           (set-buffer other)
                           (error "Expected connection error"))))
                (should-error (herdrel-doctor--connect))))
          (when (buffer-live-p doctor)
            (let ((report (buffer-local-value 'herdrel-doctor--report doctor)))
              (kill-buffer doctor)
              (if (eq action 'switch)
                  (should report)
                (should-not report)))))
        (should (equal (buffer-string) "keep"))))))

(ert-deftest herdrel-doctor-commands-outside-report ()
  (with-temp-buffer
    (insert "keep")
    (cl-letf (((symbol-function 'kill-new)
               (lambda (&rest _) (ert-fail "Clipboard changed"))))
      (should-error (herdrel-doctor-copy) :type 'user-error)
      (should-error (herdrel-doctor--refresh) :type 'user-error)
      (should (equal (buffer-string) "keep"))
      (herdrel-doctor-mode)
      (should-error (herdrel-doctor-copy) :type 'user-error))))

(ert-deftest herdrel-doctor-sound-warning-only-for-required-player ()
  (let ((herdrel-notify-mode t)
        (herdrel-notify-sound 'done)
        (herdrel-notify-sound-players nil)
        (process-environment (copy-sequence process-environment)))
    (setenv "HERDR_APP_NO_SOUND" nil)
    (dolist (sound '(bell "done.mp3"))
      (cl-letf (((symbol-function 'herdrel--resolve-sound)
                 (lambda (kind) (should (eq kind 'done)) sound)))
        (with-temp-buffer
          (herdrel-doctor--settings)
          (let ((hint "Configure herdrel-notify-sound-players"))
            (if (stringp sound)
                (should (string-match-p hint (buffer-string)))
              (should-not (string-match-p hint (buffer-string))))))))))

(ert-deftest herdrel-doctor-manual-disconnect-is-not-an-error ()
  (let ((herdrel--manual-disconnect t) (herdrel--conn 'mock)
        (herdrel--last-connection-error nil) (herdrel-ui-refresh-hook nil))
    (herdrel--on-disconnect 'mock "closed")
    (should-not herdrel--last-connection-error)))

(ert-deftest herdrel-doctor-compressed-source ()
  (let* ((dir (make-temp-file "doctor-source" t))
         (file (expand-file-name "sample.el" dir))
         (load-path (cons dir load-path)))
    (unwind-protect
        (progn
          (with-temp-file (concat file "c"))
          (with-temp-file (concat file ".gz")
            (insert ";;; sample.el --- Testing\n;; Version: 0.65.0\n"))
          (should (equal (herdrel-doctor--source "sample") (concat file ".gz")))
          (should (equal (herdrel-doctor--package-version "sample") "0.65.0")))
      (delete-directory dir t))))

(ert-deftest herdrel-doctor-release-manifest ()
  (let ((process-environment (copy-sequence process-environment)))
    (dolist (value '(nil ""))
      (setenv "HERDR_RELEASES_URL" value)
      (should (equal (herdrel-doctor--release-url)
                     "https://releases.herdr.dev/core/latest.json")))
    (setenv "HERDR_RELEASES_URL" "https://example.org/releases/")
    (should (equal (herdrel-doctor--release-url)
                   "https://example.org/releases/core/latest.json"))
    (setenv "HERDR_RELEASES_URL" "file:///tmp")
    (should-error (herdrel-doctor--release-url) :type 'user-error))
  (dolist (body '("{\"version\":\"invalid\",\"generation\":1}"
                  "{\"version\":\"1.2.3\"}"))
    (with-temp-buffer
      (setq-local url-http-response-status 200
                  url-http-end-of-headers (point-min))
      (insert body)
      (should-not (herdrel-doctor--read-release)))))

(ert-deftest herdrel-doctor-release-comparison ()
  (dolist (case '((nil nil "Connect to compare")
                  ("0.1.22" 1 "Run hc update")
                  ("0.1.23" 1 "No newer release")
                  ("0.1.24-dev" 1 "No newer release")
                  ("0.1.22" 2 "Check client compatibility")))
    (with-temp-buffer
      (setq herdrel-doctor--release '("0.1.23" . 1))
      (herdrel-doctor--update-row (nth 0 case) (nth 1 case))
      (should (string-match-p (nth 2 case) (buffer-string)))
      (when (equal (nth 1 case) 2)
        (should-not (string-match-p "hc update" (buffer-string)))))))

(ert-deftest herdrel-doctor-invalid-update-timeout ()
  (with-temp-buffer
    (herdrel-doctor-mode)
    (cl-letf (((symbol-function 'url-retrieve)
               (lambda (&rest _) (ert-fail "Unexpected request"))))
      (dolist (herdrel-doctor-update-timeout '(0 -1 nil "10"))
        (should-error (herdrel-doctor-check-update) :type 'user-error)
        (should-not herdrel-doctor--request)))))

(ert-deftest herdrel-doctor-without-session-predicate ()
  (let ((herdrel--conn 'mock))
    (cl-letf (((symbol-function 'jsonrpc-running-p) (lambda (_) t))
              ((symbol-function 'herdrel-rpc-hello-result) #'ignore)
              ((symbol-function 'herdrel-connected-p) nil))
      (with-temp-buffer
        (herdrel-doctor--connection)
        (should (string-match-p "Snapshot +Unavailable" (buffer-string)))))))

(ert-deftest herdrel-doctor-release-timeout-and-retry ()
  (let ((herdrel--conn nil) (herdrel-doctor-update-timeout 0.3)
        (requests 0) callback args response)
    (cl-letf (((symbol-function 'url-retrieve)
               (lambda (_url fn cbargs silent cookies)
                 (should (and silent cookies))
                 (cl-incf requests)
                 (setq callback fn args cbargs
                       response (generate-new-buffer " *check*")))))
      (with-temp-buffer
        (herdrel-doctor-mode)
        (herdrel-doctor--refresh)
        (should (zerop requests))
        (search-forward "Environment")
        (let ((before (point)))
          (call-interactively (key-binding "u"))
          (should (= before (point))))
        (should (string-match-p "Checking" (buffer-string)))
        (should-error (herdrel-doctor-check-update) :type 'user-error)
        (herdrel-doctor--refresh)
        (should (= requests 1))
        (let ((old args) (deadline (+ (float-time) 2)))
          (while (and herdrel-doctor--request (< (float-time) deadline))
            (accept-process-output nil 0.01))
          (should-not (buffer-live-p response))
          (should-not herdrel-doctor--request)
          (should (string-match-p "Timed out" (buffer-string)))
          (setq herdrel-doctor-update-timeout 10)
          (herdrel-doctor-check-update)
          (with-temp-buffer
            (apply callback '(:error (error "Secret")) old))
          (should herdrel-doctor--request)
          (search-forward "Ghostel")
          (let ((before (point)))
            (with-current-buffer response
              (setq-local url-http-response-status 200
                          url-http-end-of-headers (point-min))
              (insert "{\"version\":\"0.2.0\",\"generation\":1}")
              (apply callback nil args))
            (should (= before (point))))
          (should-not (buffer-live-p response))
          (should-not herdrel-doctor--request)
          (herdrel-doctor--refresh)
          (should (= requests 2))
          (should (string-match-p "Latest Core release +0.2.0"
                                  (buffer-string))))))))

(ert-deftest herdrel-doctor-release-cleanup ()
  (let (response)
    (cl-letf (((symbol-function 'url-retrieve)
               (lambda (&rest _)
                 (setq response (generate-new-buffer " *pending*")))))
      (with-current-buffer (generate-new-buffer " *doctor-cleanup*")
        (herdrel-doctor-mode)
        (herdrel-doctor-check-update)
        (fundamental-mode)
        (should-not (buffer-live-p response))
        (herdrel-doctor-mode)
        (herdrel-doctor-check-update)
        (kill-buffer (current-buffer)))
      (should-not (buffer-live-p response))))
  (with-temp-buffer
    (herdrel-doctor-mode)
    (cl-letf (((symbol-function 'url-retrieve)
               (lambda (&rest _) (error "Private address"))))
      (herdrel-doctor-check-update)
      (should-not herdrel-doctor--request)
      (should (string-match-p "Request failed" (buffer-string)))
      (should-not (string-match-p "private address" (buffer-string))))))

(provide 'herdrel-doctor-test)
;;; herdrel-doctor-test.el ends here
