;;; herdrel-p0-integration-test.el --- Isolated Herdr Core E2E tests for P0.2 & P0.3 -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Runs live integration tests against a strictly isolated `HC_SESSION' with
;; temporary XDG_STATE_HOME / XDG_CONFIG_HOME / XDG_RUNTIME_DIR under /tmp.
;; Always stops the isolated Core and deletes its temp directory in unwind-protect.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'herdrel-transport)
(require 'herdrel-rpc)
(require 'herdrel-state)
(require 'herdrel-vt)
(require 'herdrel-core)

(defmacro herdrel-test-with-isolated-core (conn-var &rest body)
  "Start an isolated `hc connect' Core session, bind CONN-VAR, run BODY, clean up.
Honors `HERDREL_TEST_HC' env var when testing against a specific Core binary."
  (declare (indent 1) (debug (symbolp body)))
  (let ((tmp (gensym "tmp-"))
        (hc (gensym "hc-")))
    `(let* ((,tmp (format "/tmp/hp0i-%d-%d" (emacs-pid) (random 10000)))
            (,hc (or (getenv "HERDREL_TEST_HC") (herdrel-transport-find-hc)))
            (process-environment
             (append (list (format "HC_SESSION=hp0i-%d-%d" (emacs-pid) (random 10000))
                           (concat "XDG_STATE_HOME=" (expand-file-name "s" ,tmp))
                           (concat "XDG_CONFIG_HOME=" (expand-file-name "c" ,tmp))
                           (concat "XDG_RUNTIME_DIR=" (expand-file-name "r" ,tmp)))
                     process-environment))
            (,conn-var nil))
       (make-directory (expand-file-name "s" ,tmp) t)
       (make-directory (expand-file-name "c" ,tmp) t)
       (make-directory (expand-file-name "r" ,tmp) t)
       (unwind-protect
           (progn
             (setq ,conn-var (herdrel-rpc-connect :name "herdrel-int-test"
                                                  :command (list ,hc "connect")
                                                  :timeout 10))
             ,@body)
         (when ,conn-var
           (ignore-errors (jsonrpc-shutdown ,conn-var)))
         (ignore-errors (call-process ,hc nil nil nil "server" "stop"))
         (ignore-errors (delete-directory ,tmp t))))))

(defun herdrel-test--wait-until (pred &optional timeout)
  "Pump Emacs process I/O and timers until PRED returns non-nil or TIMEOUT expires."
  (let ((deadline (+ (float-time) (or timeout 5.0))))
    (while (and (< (float-time) deadline) (not (funcall pred)))
      (accept-process-output nil 0.02))
    (funcall pred)))

;;; =====================================================================
;;; P0.2 Live Integration: RPC + Independent Events Channel + Doc CAS
;;; =====================================================================

(ert-deftest herdrel-int-p02-rpc-events-and-doc-cas ()
  "Verify framed RPC, independent `events.subscribe` channel, OSC 7501 status, and doc CAS."
  (herdrel-test-with-isolated-core conn
    (should (herdrel-transport-framed (herdrel-rpc--transport conn)))
    (should (herdrel-rpc-feature-p conn "framed"))
    (should (herdrel-rpc-feature-p conn "events"))

    ;; Subscribe to events on independent non-zero channel.
    (let* ((st (herdrel-state-create))
           (doc-notified nil)
           (herdrel-state-doc-change-hook
            (list (lambda (_s name ver _m) (push (cons name ver) doc-notified))))
           (ev-ch (herdrel-state-subscribe st conn)))
      (should (> ev-ch 0))

      ;; 1. Test document CAS + real `conflict` retry + `doc` event delivery.
      (let* ((w1 (herdrel-state-doc-cas-update
                  conn "herdrel"
                  (lambda (cur)
                    (should (null cur))
                    '(:groups [(:name "work" :terminals [])]))))
             (ver1 (plist-get w1 :version)))
        (should (= ver1 1))
        ;; Force a real stale write conflict with version 0 -> expect jsonrpc-error conflict.
        (let ((got-conflict nil))
          (condition-case err
              (herdrel-rpc-request conn 'doc.set
                                   (list :name "herdrel" :value '(:stale t) :version 0))
            (jsonrpc-error
             (let ((data (alist-get 'jsonrpc-error-data (cdr err))))
               (setq got-conflict (equal (plist-get data :kind) "conflict")))))
          (should got-conflict))
        ;; CAS update succeeds cleanly on version 1 -> version 2.
        (let ((w2 (herdrel-state-doc-cas-update
                   conn "herdrel"
                   (lambda (cur)
                     (should cur)
                     '(:groups [(:name "work" :terminals ["t1"])])))))
          (should (= (plist-get w2 :version) 2)))
        (should (herdrel-test--wait-until
                 (lambda () (member '("herdrel" . 2) doc-notified)) 3.0)))

      ;; 2. Run a terminal that emits OSC 7501 status + title, verify events channel receives them.
      (let* ((script "printf '\\033]2;my-agent\\007\\033]7501;state=working\\007'; sleep 0.3; printf '\\033]7501;state=idle\\007'")
             (run-res (herdrel-rpc-request
                       conn 'terminal.run
                       (list :argv (vector "/bin/sh" "-c" script)
                             :size (list :cols 80 :rows 24)
                             :labels (list :herdrel.group "work" :herdr.seen "0"))))
             (addr (plist-get run-res :address)))
        (should (stringp addr))
        ;; Wait for `created`, `title`, and `finished` events on independent events channel.
        (should (herdrel-test--wait-until
                 (lambda ()
                   (let ((rec (herdrel-state-terminal st addr)))
                     (and rec
                          (equal (plist-get rec :title) "my-agent")
                          (equal (plist-get rec :state) "finished"))))
                 5.0))
        (let ((rec (herdrel-state-terminal st addr)))
          (should (equal (herdrel-state-label rec "herdrel.group") "work"))
          (should (equal (herdrel-state-label rec "herdr.seen") "0"))
          (should (eq (plist-get rec :reported) t))))

      (herdrel-state-unsubscribe st))))

(ert-deftest herdrel-int-group-removal-by-another-client ()
  "Reconcile online and offline removals against the persisted document."
  (herdrel-test-with-isolated-core other
    (let* ((command (list (or (getenv "HERDREL_TEST_HC") (herdrel-transport-find-hc))
                          "connect"))
           (herdrel--conn nil) (herdrel--state nil) (herdrel--core-id nil)
           (herdrel--doc nil) (herdrel--doc-version 0)
           (herdrel--manual-disconnect nil) (herdrel--removed-members nil)
           (herdrel--machines nil) (herdrel--connect-command nil) (herdrel--connect-env nil)
           (herdrel--seen-written (make-hash-table :test 'equal))
           (herdrel--last-status (make-hash-table :test 'equal))
           (herdrel--buffers (make-hash-table :test 'equal))
           (herdrel-auto-reconnect nil)
           (addresses
            (cl-loop repeat 2 collect
                     (plist-get (herdrel-rpc-request
                                 other 'terminal.run
                                 '(:argv ["/bin/sh" "-c" "exit 0"] :size (:cols 80 :rows 24)))
                                :address))))
      (unwind-protect
          (progn
            (herdrel-state-doc-cas-update
             other "herdrel"
             (lambda (_)
               (list :groups (vector (list :name "work" :terminals (vconcat addresses))))))
            (herdrel-connect command)
            (should (herdrel-test--wait-until
                     (lambda ()
                       (seq-every-p
                        (lambda (addr)
                          (equal (plist-get (herdrel-state-terminal herdrel--state addr) :state)
                                 "finished"))
                        addresses))))
            (dolist (addr addresses)
              (let* ((offline (equal addr (cadr addresses)))
                     (remaining (if offline [] (vector (cadr addresses)))))
                (when offline (herdrel-disconnect))
                (herdrel-rpc-request other 'terminal.rm (list :terminal addr))
                (when offline (herdrel-connect command))
                (should (herdrel-test--wait-until
                         (lambda ()
                           (let ((group (elt (plist-get herdrel--doc :groups) 0)))
                             (and (equal (plist-get group :name) "work")
                                  (equal (plist-get group :terminals) remaining))))))
                (should (equal herdrel--doc
                               (plist-get (herdrel-state-doc-get other "herdrel") :value))))))
        (herdrel-disconnect)))))

(ert-deftest herdrel-int-label-reader-two-clients ()
  "Use two clients to verify read-only discovery, assignment, rename and clear."
  (herdrel-test-with-isolated-core herdrel--conn
    (let* ((herdrel--state (herdrel-state-create))
           (herdrel--doc nil) (herdrel--doc-version 0)
           (herdrel--buffers (make-hash-table :test 'equal))
           (herdrel-ui-refresh-hook nil)
           (herdrel-label-reader-function
            (lambda (rec) (list :group (herdrel-terminal-label rec "example.team"))))
           (herdrel-label-filter-function
            (lambda (_action _addr labels)
              (plist-put labels :example.team (plist-get labels :herdrel.group))))
           (hc (or (getenv "HERDREL_TEST_HC") (herdrel-transport-find-hc)))
           (other (herdrel-rpc-connect :name "other" :command (list hc "connect"))))
      (unwind-protect
          (cl-labels
              ((launch ()
                 (plist-get (herdrel-rpc-request
                             other 'terminal.run
                             '(:argv ["/bin/sh" "-c" "sleep 30"] :size (:cols 80 :rows 24)
                               :labels (:example.team "Backend"))) :address))
               (team (addr)
                 (herdrel-terminal-label (herdrel-state-terminal herdrel--state addr)
                                         "example.team"))
               (membership ()
                 (plist-get (herdrel-state-doc-get other "herdrel") :value)))
            (let ((a (launch)) (b (launch)))
              (herdrel-state-subscribe herdrel--state herdrel--conn)
              (should (equal (herdrel-group-names) '("Backend")))
              (should-not (membership))
              (herdrel-terminal-set-group a "Frontend")
              (should (herdrel-test--wait-until (lambda () (equal (team a) "Frontend"))))
              (should (equal (plist-get (aref (plist-get (membership) :groups) 0) :terminals)
                             (vector a)))
              (herdrel-group-rename "Backend" "API")
              (should (herdrel-test--wait-until (lambda () (equal (team b) "API"))))
              (should (equal (team a) "Frontend"))
              (should (equal (plist-get (aref (plist-get (membership) :groups) 1) :terminals)
                             (vector b)))
              (herdrel-terminal-set-group b nil)
              (should (herdrel-test--wait-until (lambda () (null (team b)))))
              (should (equal (herdrel-group-names) '("Frontend" "API")))
              (should (equal (plist-get (aref (plist-get (membership) :groups) 1) :terminals) []))
              (should (= (plist-get (herdrel-state-doc-get other "herdr-app") :version) 0))))
        (jsonrpc-shutdown other)))))

;;; =====================================================================
;;; P0.3 Live Integration: VT Attach, AUTOMATIC_INPUT, Flood Backpressure, Observe, Detach
;;; =====================================================================

(ert-deftest herdrel-int-p03-attach-auto-input-observe-and-detach ()
  "Verify live `herdrel-vt-attach` on `ghostel`, AUTOMATIC_INPUT, observe mode, and clean detach."
  (herdrel-test-with-isolated-core conn
    (let* ((script "import sys, termios, tty; fd=sys.stdin.fileno(); old=termios.tcgetattr(fd); tty.setraw(fd); sys.stdout.write('\\x1b[38;2;80;200;120mREADY 中文宽字符\\x1b[0m\\r\\n\\x1b[?2048h'); sys.stdout.flush(); buf=b''; \nwhile not buf.endswith(b'X'): buf+=sys.stdin.buffer.read(1)\nsys.stdout.write('ECHO:' + repr(buf) + '\\r\\n'); sys.stdout.flush(); termios.tcsetattr(fd, termios.TCSADRAIN, old); import time; time.sleep(5)")
           (run-res (herdrel-rpc-request
                     conn 'terminal.run
                     (list :argv (vector "python3" "-c" script)
                           :size (list :cols 80 :rows 24)
                           :env (list :TERM "xterm-ghostty" :COLORTERM "truecolor"))))
           (addr (plist-get run-res :address))
           (vt-buf nil)
           (obs-buf nil))
      (unwind-protect
          (progn
            ;; Attach normal viewer.
            (setq vt-buf (herdrel-vt-attach conn addr :cols 80 :rows 24))
            ;; Attach read-only observer simultaneously.
            (setq obs-buf (herdrel-vt-attach conn addr :observe t))
            (should (herdrel-test--wait-until
                     (lambda ()
                       (with-current-buffer vt-buf
                         (let ((inhibit-read-only t) (inhibit-modification-hooks t))
                           (ghostel--redraw ghostel--term nil t))
                         (string-match-p "READY 中文宽字符"
                                         (buffer-substring-no-properties (point-min) (point-max)))))
                     4.0))
            ;; Send user keys from viewer -> Core PTY receives AUTOMATIC_INPUT (2048) + user DATA ("okX").
            (with-current-buffer vt-buf
              (ghostel--send-encoded "o" "" "o")
              (ghostel--send-encoded "k" "" "k")
              (ghostel--send-encoded "x" "shift" "X"))
            (should (herdrel-test--wait-until
                     (lambda ()
                       (with-current-buffer vt-buf
                         (let ((inhibit-read-only t) (inhibit-modification-hooks t))
                           (ghostel--redraw ghostel--term nil t))
                         (string-match-p "ECHO:"
                                         (buffer-substring-no-properties (point-min) (point-max)))))
                     4.0))
            (with-current-buffer vt-buf
              (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
                (should (string-match-p "48;24;80" txt))
                (should (string-match-p "okX" txt))))
            ;; Observer also received the output and stayed strictly read-only.
            (should (herdrel-test--wait-until
                     (lambda ()
                       (with-current-buffer obs-buf
                         (let ((inhibit-read-only t) (inhibit-modification-hooks t))
                           (ghostel--redraw ghostel--term nil t))
                         (string-match-p "ECHO:"
                                         (buffer-substring-no-properties (point-min) (point-max)))))
                     4.0))
            ;; Killing both buffers detaches cleanly without killing the Core terminal!
            (kill-buffer obs-buf)
            (setq obs-buf nil)
            (kill-buffer vt-buf)
            (setq vt-buf nil)
            (let ((term-info (herdrel-rpc-request conn 'terminal.get (list :terminal addr))))
              (should (equal (plist-get term-info :state) "live"))))
        (when (buffer-live-p obs-buf) (kill-buffer obs-buf))
        (when (buffer-live-p vt-buf) (kill-buffer vt-buf))
        (ignore-errors (herdrel-rpc-request conn 'terminal.kill (list :terminal addr)))))))

(ert-deftest herdrel-int-p03-high-throughput-backpressure-flood ()
  "Verify 3 MiB rapid output drains via chunked slices + CREDIT without starving Emacs timers."
  (herdrel-test-with-isolated-core conn
    (let* ((script (concat "import sys\n"
                           "input()\n"
                           "line = '[flood] ' + '0123456789abcdef' * 3 + '\\n'\n"
                           "sys.stdout.write(line * 48000)\n"
                           "print('FLOOD-END-MARKER', flush=True)"))
           (run-res (herdrel-rpc-request
                     conn 'terminal.run
                     (list :argv (vector "python3" "-c" script)
                           :size (list :cols 120 :rows 40))))
           (addr (plist-get run-res :address))
           (vt-buf nil)
           (timer-ticks 0)
           (heartbeat-timer nil))
      (unwind-protect
          (progn
            (setq vt-buf (herdrel-vt-attach conn addr :cols 120 :rows 40))
            ;; Run a periodic 5ms timer while draining ~3 MiB to prove Emacs stays responsive.
            (setq heartbeat-timer
                  (run-with-timer 0.005 0.005 (lambda () (setq timer-ticks (1+ timer-ticks)))))
            ;; Release the writer only after the viewer and timer are ready.
            (with-current-buffer vt-buf
              (herdrel-vt--send "\n"))
            (should (herdrel-test--wait-until
                     (lambda ()
                       (with-current-buffer vt-buf
                         (let ((inhibit-read-only t) (inhibit-modification-hooks t))
                           (ghostel--redraw ghostel--term nil t))
                         (string-match-p "FLOOD-END-MARKER"
                                         (buffer-substring-no-properties (point-min) (point-max)))))
                     10.0))
            (should (> timer-ticks 0)))
        (when heartbeat-timer (cancel-timer heartbeat-timer))
        (when (buffer-live-p vt-buf) (kill-buffer vt-buf))
        (ignore-errors (herdrel-rpc-request conn 'terminal.kill (list :terminal addr)))))))

(ert-deftest herdrel-int-p03-vim-less-altscreen-cjk-and-reattach ()
  "Verify real `vim' and `less': first paint, alt screen, CJK, TrueColor, and reattach recovery."
  (skip-unless (and (executable-find "vim") (executable-find "less")))
  (herdrel-test-with-isolated-core conn
    (let* ((tmp-dir (make-temp-file "hp0-vl-" t))
           (vim-file (expand-file-name "sample.txt" tmp-dir))
           (less-file (expand-file-name "paged.txt" tmp-dir))
           (vim-addr nil)
           (less-addr nil)
           (buf1 nil)
           (buf2 nil)
           (lbuf nil))
      (unwind-protect
          (progn
            ;; Prepare UTF-8 CJK file for vim and TrueColor + CJK multi-page file for less.
            (with-temp-file vim-file
              (set-buffer-file-coding-system 'utf-8-unix)
              (insert "第一行：中文宽字符测试\n第二行：光标与重连恢复\n"))
            (with-temp-file less-file
              (set-buffer-file-coding-system 'utf-8-unix)
              (dotimes (i 80)
                (insert (format "\e[38;2;100;180;255mLINE-%03d\e[0m 中文翻页内容测试\n" (1+ i)))))

            ;; 1. Real `vim': enter alt screen, verify CJK, detach & reattach (first paint), quit cleanly.
            ;; Note: use TERM=xterm-256color (same as Herdr App) since system /usr/bin/vim
            ;; lacks xterm-ghostty terminfo; set encoding=utf-8 since `-u NONE` defaults to latin1.
            (let ((run-res (herdrel-rpc-request
                            conn 'terminal.run
                            (list :argv (vector "vim" "-Nu" "NONE" "-i" "NONE"
                                                "--cmd" "set nocompatible encoding=utf-8"
                                                vim-file)
                                  :size (list :cols 80 :rows 24)
                                  :env (list :TERM "xterm-256color" :COLORTERM "truecolor" :LANG "en_US.UTF-8")))))
              (setq vim-addr (plist-get run-res :address)))
            (setq buf1 (herdrel-vt-attach conn vim-addr :cols 80 :rows 24))
            (should (herdrel-test--wait-until
                     (lambda ()
                       (with-current-buffer buf1
                         (let ((inhibit-read-only t) (inhibit-modification-hooks t))
                           (ghostel--redraw ghostel--term nil t))
                         (and (ghostel--alt-screen-p ghostel--term)
                              (string-match-p "第一行：中文宽字符测试"
                                              (buffer-substring-no-properties (point-min) (point-max))))))
                     5.0))
            ;; Detach via kill-buffer while vim keeps running, then reattach to verify first-paint recovery!
            (kill-buffer buf1)
            (setq buf1 nil)
            (setq buf2 (herdrel-vt-attach conn vim-addr :cols 80 :rows 24))
            (should (herdrel-test--wait-until
                     (lambda ()
                       (with-current-buffer buf2
                         (let ((inhibit-read-only t) (inhibit-modification-hooks t))
                           (ghostel--redraw ghostel--term nil t))
                         (and (ghostel--alt-screen-p ghostel--term)
                              (string-match-p "第一行：中文宽字符测试"
                                              (buffer-substring-no-properties (point-min) (point-max))))))
                     5.0))
            ;; Quit vim via `:q!` and verify alt-screen exits cleanly.
            (with-current-buffer buf2
              (ghostel--send-string "\e:q!\r"))
            (should (herdrel-test--wait-until
                     (lambda ()
                       (equal (plist-get (herdrel-rpc-request conn 'terminal.get (list :terminal vim-addr)) :state)
                              "finished"))
                     5.0))
            (kill-buffer buf2)
            (setq buf2 nil)

            ;; 2. Real `less -R': verify TrueColor + CJK first page, jump to end (`G`), quit (`q`).
            (let ((run-res (herdrel-rpc-request
                            conn 'terminal.run
                            (list :argv (vector "less" "-R" less-file)
                                  :size (list :cols 80 :rows 24)
                                  :env (list :TERM "xterm-256color" :COLORTERM "truecolor" :LANG "en_US.UTF-8")))))
              (setq less-addr (plist-get run-res :address)))
            (setq lbuf (herdrel-vt-attach conn less-addr :cols 80 :rows 24))
            (should (herdrel-test--wait-until
                     (lambda ()
                       (with-current-buffer lbuf
                         (let ((inhibit-read-only t) (inhibit-modification-hooks t))
                           (ghostel--redraw ghostel--term nil t))
                         (and (ghostel--alt-screen-p ghostel--term)
                              (string-match-p "LINE-001 中文翻页内容测试"
                                              (buffer-substring-no-properties (point-min) (point-max))))))
                     5.0))
            ;; Check TrueColor face rendered on "LINE-001".
            (with-current-buffer lbuf
              (goto-char (point-min))
              (should (search-forward "LINE-001" nil t))
              (should (equal (get-text-property (match-beginning 0) 'face)
                             '(:foreground "#64b4ff")))
              ;; Jump to bottom of paged file.
              (ghostel--send-string "G"))
            (should (herdrel-test--wait-until
                     (lambda ()
                       (with-current-buffer lbuf
                         (let ((inhibit-read-only t) (inhibit-modification-hooks t))
                           (ghostel--redraw ghostel--term nil t))
                         (string-match-p "LINE-080 中文翻页内容测试"
                                         (buffer-substring-no-properties (point-min) (point-max)))))
                     5.0))
            (with-current-buffer lbuf
              (ghostel--send-string "q"))
            (should (herdrel-test--wait-until
                     (lambda ()
                       (equal (plist-get (herdrel-rpc-request conn 'terminal.get (list :terminal less-addr)) :state)
                              "finished"))
                     5.0)))
        (when (buffer-live-p buf1) (kill-buffer buf1))
        (when (buffer-live-p buf2) (kill-buffer buf2))
        (when (buffer-live-p lbuf) (kill-buffer lbuf))
        (when vim-addr (ignore-errors (herdrel-rpc-request conn 'terminal.kill (list :terminal vim-addr))))
        (when less-addr (ignore-errors (herdrel-rpc-request conn 'terminal.kill (list :terminal less-addr))))
        (ignore-errors (delete-directory tmp-dir t))))))

(ert-deftest herdrel-int-p03-size-control-dual-viewer-handoff ()
  "Verify `size_control: true`, `resumed: true`, `FACTS.size`, and dual-viewer leader handoff."
  (herdrel-test-with-isolated-core conn-app
    (skip-unless (herdrel-rpc-feature-p conn-app "size_control"))
    (let* ((hc (or (getenv "HERDREL_TEST_HC") (herdrel-transport-find-hc)))
           (conn-emacs (herdrel-rpc-connect :name "herdrel-int-emacs"
                                            :command (list hc "connect")
                                            :timeout 10))
           (run-res (herdrel-rpc-request
                     conn-app 'terminal.run
                     (list :argv (vector "/bin/sh" "-c" "sleep 10")
                           :size (list :cols 100 :rows 30))))
           (addr (plist-get run-res :address))
           (buf-app nil)
           (buf-emacs nil)
           (app-sc nil)
           (emacs-sc nil)
           (herdrel-vt-resize-debounce 0)
           (herdrel-vt-size-control-hook
            (list (lambda (b c r l)
                    (cond ((eq b buf-app) (push (list c r l) app-sc))
                          ((eq b buf-emacs) (push (list c r l) emacs-sc)))))))
      (unwind-protect
          (progn
            ;; 1. App viewer attaches actively at 100x30 -> becomes leader.
            (setq buf-app (herdrel-vt-attach conn-app addr :cols 100 :rows 30))
            (should (herdrel-test--wait-until
                     (lambda ()
                       (with-current-buffer buf-app
                         (and herdrel-vt--size-control-p
                              herdrel-vt--leads-p
                              (equal (ghostel-terminal-size) '(100 . 30)))))
                     4.0))

            ;; 2. Emacs viewer attaches passively (`:resumed t`) at 80x24 -> MUST NOT steal size!
            (setq buf-emacs (herdrel-vt-attach conn-emacs addr :cols 80 :rows 24 :resumed t))
            (should (herdrel-test--wait-until
                     (lambda ()
                       (with-current-buffer buf-emacs
                         (and herdrel-vt--size-control-p
                              (not herdrel-vt--leads-p)
                              (equal (ghostel-terminal-size) '(100 . 30)))))
                     4.0))
            ;; App must still lead at 100x30.
            (with-current-buffer buf-app
              (should herdrel-vt--leads-p))

            ;; 3. Emacs sends passive FACTS.size preference (90x28) while not leading -> App still leads!
            (herdrel-vt-send-facts buf-emacs 90 28 t)
            (accept-process-output nil 0.15)
            (with-current-buffer buf-app
              (should herdrel-vt--leads-p)
              (should (equal (ghostel-terminal-size) '(100 . 30))))

            ;; 4. Emacs explicitly claims control via RESIZE (90x28) -> handoff occurs cleanly!
            (let ((tr-e (herdrel-rpc--transport conn-emacs)))
              (with-current-buffer buf-emacs
                (herdrel-transport-send-resize tr-e herdrel-vt--channel 90 28)))
            (should (herdrel-test--wait-until
                     (lambda ()
                       (and (with-current-buffer buf-emacs
                              (and herdrel-vt--leads-p
                                   (equal (ghostel-terminal-size) '(90 . 28))))
                            (with-current-buffer buf-app
                              (and (not herdrel-vt--leads-p)
                                   (equal (ghostel-terminal-size) '(90 . 28))))))
                     4.0)))
        (when (buffer-live-p buf-emacs) (kill-buffer buf-emacs))
        (when (buffer-live-p buf-app) (kill-buffer buf-app))
        (ignore-errors (herdrel-rpc-request conn-app 'terminal.kill (list :terminal addr)))
        (ignore-errors (jsonrpc-shutdown conn-emacs))))))

(provide 'herdrel-p0-integration-test)
;;; herdrel-p0-integration-test.el ends here
