;;; herdrel-review-fixes-test.el --- Regression tests for review fixes #1-#6 -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'herdrel)

;;; Helpers for in-memory fake transport/connection

(defun herdrel-rf--make-fake-conn (core-id)
  "Create a minimal in-memory `herdrel-rpc-connection' with framed transport."
  (let* ((tr (herdrel-transport-start :send-fn #'ignore :on-channel0 #'ignore))
         (conn (make-instance 'herdrel-rpc-connection
                              :name "rf-fake"
                              :transport tr)))
    (setf (herdrel-rpc-hello-result conn)
          (list :core (list :id core-id :name "local")
                :features ["automatic_input"
                           "resize_notifications"
                           "size_control"]))
    (herdrel-transport-set-framed tr)
    (list :conn conn :transport tr)))

(defun herdrel-rf--make-ndjson-event (seq type addr data)
  "Encode a single NDJSON `event' notification line as unibyte UTF-8."
  (encode-coding-string
   (concat (json-serialize
            (list :jsonrpc "2.0"
                  :method "event"
                  :params (list :seq seq :type type :terminal addr :data data)))
           "\n")
   'utf-8))

;;; =====================================================================
;;; Fix #1: Reconnect preserves COMMAND/env & guards against Core mismatch
;;; =====================================================================

(ert-deftest herdrel-fix-1-reconnect-preserves-command-and-guards-core-id ()
  "Reconnect reuses explicit COMMAND/env and refuses to reattach across different Core IDs."
  (let* ((herdrel--conn nil)
         (herdrel--state nil)
         (herdrel--core-id nil)
         (herdrel--connect-command nil)
         (herdrel--connect-env nil)
         (herdrel--buffers (make-hash-table :test 'equal))
         (herdrel--seen-written (make-hash-table :test 'equal))
         (herdrel--last-status (make-hash-table :test 'equal))
         (herdrel--manual-disconnect nil)
         (herdrel--reconnect-timer nil)
         (captured-cmd nil)
         (captured-session nil)
         (reattached nil)
         (buf-a (generate-new-buffer "*rf-core-a*")))
    (unwind-protect
        (progn
          ;; Simulate explicit connect command & HC_SESSION env captured on connect.
          (setq herdrel--connect-command '("/custom/hc" "connect" "--flag")
                herdrel--connect-env '(("HC_SESSION" . "custom-sess")
                                       ("HC_SOCKET" . nil)
                                       ("XDG_RUNTIME_DIR" . nil)
                                       ("XDG_STATE_HOME" . nil)
                                       ("XDG_CONFIG_HOME" . nil)))
          (cl-letf (((symbol-function 'herdrel-connect)
                     (lambda (&optional cmd)
                       (setq captured-cmd cmd
                             captured-session (getenv "HC_SESSION")))))
            (herdrel--attempt-reconnect))
          (should (equal captured-cmd '("/custom/hc" "connect" "--flag")))
          (should (equal captured-session "custom-sess"))

          ;; Buffer belongs to core-a (detached after disconnect).
          (with-current-buffer buf-a
            (setq-local herdrel-vt--core-id "core-a")
            (setq-local herdrel-vt--address "t1")
            (setq-local herdrel-vt--channel nil)
            (setq-local herdrel-vt--observe-p nil))
          (puthash "t1" buf-a herdrel--buffers)

          ;; Connected to core-b which also has a live "t1": MUST NOT reattach buf-a.
          (let* ((fake-b (herdrel-rf--make-fake-conn "core-b"))
                 (st-b (herdrel-state-create)))
            (herdrel-state-apply-snapshot
             st-b '(:seq 1 :terminals [(:address "t1" :state "live")]))
            (setq herdrel--conn (plist-get fake-b :conn)
                  herdrel--state st-b
                  herdrel--core-id "core-b")
            (should-not (herdrel--live-buffer "t1"))
            (cl-letf (((symbol-function 'herdrel-vt-attach)
                       (lambda (_conn addr &rest _args) (push addr reattached) buf-a)))
              (herdrel--reattach-open-buffers)
              (should (null reattached))))

          ;; Connected back to core-a: SHOULD reattach buf-a with :resumed t.
          (let* ((fake-a (herdrel-rf--make-fake-conn "core-a"))
                 (st-a (herdrel-state-create))
                 (got-resumed nil))
            (herdrel-state-apply-snapshot
             st-a '(:seq 2 :terminals [(:address "t1" :state "live")]))
            (setq herdrel--conn (plist-get fake-a :conn)
                  herdrel--state st-a
                  herdrel--core-id "core-a")
            (should (eq (herdrel--live-buffer "t1") buf-a))
            (cl-letf (((symbol-function 'herdrel-vt-attach)
                       (lambda (_conn addr &rest args)
                         (push addr reattached)
                         (setq got-resumed (plist-get args :resumed))
                         buf-a)))
              (herdrel--reattach-open-buffers)
              (should (equal reattached '("t1")))
              (should (eq got-resumed t)))))
      (when (buffer-live-p buf-a) (kill-buffer buf-a)))))

;;; =====================================================================
;;; Fix #2: Attach ownership isolates stale channel frames & CLOSE
;;; =====================================================================

(ert-deftest herdrel-fix-2-attach-ownership-isolates-stale-stream ()
  "Switching attach mode closes old channel and drops stale frames/CLOSE."
  (let* ((fake (herdrel-rf--make-fake-conn "core-1"))
         (conn (plist-get fake :conn))
         (tr (plist-get fake :transport))
         (sent nil)
         (vt-chunks nil)
         (close-events nil)
         (buf (herdrel-vt--make-terminal "*rf-attach-own*" 24 80)))
    (unwind-protect
        (cl-letf (((symbol-function 'herdrel-transport-live-p) (lambda (_tr) t))
                  ((symbol-function 'herdrel-transport-send-frame)
                   (lambda (_tr ch kind payload)
                     (push (list ch kind payload) sent)))
                  ((symbol-function 'herdrel-vt--feed-vt-chunk)
                   (lambda (chunk) (push chunk vt-chunks))))
          ;; First attach: interactive on channel 10.
          (herdrel-vt--configure-buffer
           buf conn "t1" 10
           :observe nil
           :on-close (lambda (_b r) (push r close-events)))
          (let ((old-aid (buffer-local-value 'herdrel-vt--attach-id buf)))
            (should (eql (buffer-local-value 'herdrel-vt--channel buf) 10))
            (should (integerp old-aid))

            ;; Switch same buffer to observe mode on channel 20.
            (herdrel-vt--configure-buffer
             buf conn "t1" 20
             :observe t
             :on-close (lambda (_b r) (push r close-events)))
            (let ((new-aid (buffer-local-value 'herdrel-vt--attach-id buf)))
              (should (eql (buffer-local-value 'herdrel-vt--channel buf) 20))
              (should (> new-aid old-aid))
              ;; Verify CLOSE was sent on old channel 10.
              (should (cl-some (lambda (f)
                                 (and (eql (nth 0 f) 10)
                                      (eql (nth 1 f) herdrel-frame-close)))
                               sent))

              ;; Late DATA and CLOSE arriving on old channel 10 must be discarded
              ;; cleanly without entering `early', touching VT, or clearing channel 20.
              (herdrel-transport-feed-bytes
               tr (herdrel-transport-encode-frame 10 herdrel-frame-data (unibyte-string ?O ?L ?D)))
              (should-not (gethash 10 (herdrel-transport-early tr)))
              (herdrel-transport-feed-bytes
               tr (herdrel-transport-encode-frame 10 herdrel-frame-close (unibyte-string)))
              (should-not (gethash 10 (herdrel-transport-channels tr)))

              ;; Even if a stale queued item from old-aid were present, drain drops it.
              (herdrel-vt--enqueue buf (list old-aid :close '(:reason "stale")))
              (herdrel-vt--enqueue buf (list old-aid :data (unibyte-string ?S ?T ?A ?L ?E)) 5)
              ;; Deliver real data on new channel 20.
              (herdrel-transport-feed-bytes
               tr (herdrel-transport-encode-frame 20 herdrel-frame-data (unibyte-string ?N ?E ?W)))
              (herdrel-vt--flush-queue buf)

              (should (eql (buffer-local-value 'herdrel-vt--channel buf) 20))
              (should (null close-events))
              (let ((fed (apply #'concat (nreverse vt-chunks))))
                (should (equal fed (unibyte-string ?N ?E ?W)))))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

;;; =====================================================================
;;; Fix #3: Atomic connect/subscribe + missed recovers detached buffers
;;; =====================================================================

(ert-deftest herdrel-fix-3-subscribe-failure-and-missed-reattach ()
  "Failed `events.subscribe' leaves disconnected state; `missed' recovers detached buffers."
  (let* ((herdrel--conn nil)
         (herdrel--state nil)
         (herdrel--core-id nil)
         (herdrel--buffers (make-hash-table :test 'equal))
         (herdrel--seen-written (make-hash-table :test 'equal))
         (herdrel--last-status (make-hash-table :test 'equal))
         (herdrel--manual-disconnect nil)
         (herdrel--reconnect-timer nil)
         (fake (herdrel-rf--make-fake-conn "core-3"))
         (conn (plist-get fake :conn))
         (shutdown-called nil))
    ;; Part A: subscribe fails -> conn is shut down and `herdrel-connected-p' stays nil.
    (cl-letf (((symbol-function 'herdrel-rpc-connect) (lambda (&rest _) conn))
              ((symbol-function 'herdrel-state-subscribe)
               (lambda (&rest _) (error "subscribe boom")))
              ((symbol-function 'jsonrpc-shutdown)
               (lambda (c) (when (eq c conn) (setq shutdown-called t))))
              ((symbol-function 'jsonrpc-running-p) (lambda (_) t)))
      (should-error (herdrel-connect))
      (should shutdown-called)
      (should-not (herdrel-connected-p))
      (should (null herdrel--conn))
      (should (null herdrel--state)))

    ;; Part B: `missed' reattaches detached live buffer t1 without churning attached t2.
    (let ((st (herdrel-state-create))
          (buf-t1 (generate-new-buffer "*rf-missed-t1*"))
          (buf-t2 (generate-new-buffer "*rf-missed-t2*"))
          (reattached nil))
      (unwind-protect
          (progn
            (setf (herdrel-state-channel st) 7
                  (herdrel-state-conn st) conn)
            (setq herdrel--conn conn
                  herdrel--state st
                  herdrel--core-id "core-3")
            (with-current-buffer buf-t1
              (setq-local herdrel-vt--core-id "core-3")
              (setq-local herdrel-vt--conn conn)
              (setq-local herdrel-vt--channel nil)
              (setq-local herdrel-vt--observe-p nil))
            (with-current-buffer buf-t2
              (setq-local herdrel-vt--core-id "core-3")
              (setq-local herdrel-vt--conn conn)
              (setq-local herdrel-vt--channel 99)
              (setq-local herdrel-vt--observe-p nil))
            (puthash "t1" buf-t1 herdrel--buffers)
            (puthash "t2" buf-t2 herdrel--buffers)
            (cl-letf (((symbol-function 'jsonrpc-running-p) (lambda (_) t))
                      ((symbol-function 'herdrel-refresh-doc) #'ignore)
                      ((symbol-function 'herdrel-refresh-machines) #'ignore)
                      ((symbol-function 'herdrel-vt-attach)
                       (lambda (_c addr &rest _args) (push addr reattached) buf-t1)))
              ;; `herdrel-state-apply-snapshot' with MISSED-P=t fires `herdrel-state-missed-hook'
              ;; which runs `herdrel--on-missed'.
              (herdrel-state-apply-snapshot
               st '(:seq 42 :terminals [(:address "t1" :state "live")
                                        (:address "t2" :state "live")])
               t)
              (sleep-for 0.05)
              (should (equal reattached '("t1")))))
        (when (buffer-live-p buf-t1) (kill-buffer buf-t1))
        (when (buffer-live-p buf-t2) (kill-buffer buf-t2))))))

;;; =====================================================================
;;; Fix #4: Public hooks run outside transport filter & CREDIT always returns
;;; =====================================================================

(ert-deftest herdrel-fix-4-deferred-hooks-no-deadlock-and-guaranteed-credit ()
  "Event hooks run outside `in-filter' so sync RPC cannot deadlock, and CREDIT always returns."
  (let* ((fake (herdrel-rf--make-fake-conn "core-4"))
         (conn (plist-get fake :conn))
         (tr (plist-get fake :transport))
         (st (herdrel-state-create))
         (sent-credits nil)
         (hook-in-filter :not-run)
         (hook-second-ran nil)
         (herdrel-state-credit-threshold 16)
         (herdrel-state-change-hook nil))
    (cl-letf (((symbol-function 'herdrel-transport-live-p) (lambda (_tr) t))
              ((symbol-function 'herdrel-transport-send-frame)
               (lambda (_tr ch kind payload)
                 (when (eql kind herdrel-frame-credit)
                   (push (cons ch (herdrel-transport-decode-u32-le payload 0)) sent-credits))))
              ((symbol-function 'herdrel-rpc-request)
               (lambda (_conn method _params)
                 (if (eq method 'events.subscribe)
                     '(:channel 5 :seq 1 :terminals [(:address "t1" :state "live")])
                   (error "unexpected rpc %S" method)))))
      (herdrel-state-subscribe st conn)
      (setq sent-credits nil)
      ;; Install a throwing hook first, plus a second hook inspecting `in-filter'.
      (add-hook 'herdrel-state-change-hook
                (lambda (_s _r _d) (error "user hook boom")))
      (add-hook 'herdrel-state-change-hook
                (lambda (_s reason _d)
                  (when (eq reason 'event)
                    (setq hook-in-filter (herdrel-transport-in-filter tr)
                          hook-second-ran t)))
                t)

      ;; Feed an event frame (> 16 bytes) through the transport filter.
      (let* ((ev (herdrel-rf--make-ndjson-event 2 "title" "t1" '(:title "hello-world")))
             (frame (herdrel-transport-encode-frame 5 herdrel-frame-data ev)))
        (herdrel-transport-feed-bytes tr frame)
        ;; Immediately after `feed-bytes':
        ;; 1. State was updated in-filter.
        (should (equal (plist-get (herdrel-state-terminal st "t1") :title) "hello-world"))
        ;; 2. Public hook was NOT invoked synchronously inside the filter.
        (should (eq hook-in-filter :not-run))
        ;; 3. CREDIT was already returned despite hooks being deferred/throwing.
        (should (cl-some (lambda (c) (and (eql (car c) 5) (>= (cdr c) (string-bytes ev))))
                         sent-credits))

        ;; Flush deferred hooks (outside process filter): second hook runs even though first threw.
        (herdrel-state--flush-hooks st)
        (should-not hook-in-filter)
        (should hook-second-ran)))))

;;; =====================================================================
;;; Fix #5: Passive `:resumed t' display does not send FOCUS=1
;;; =====================================================================

(ert-deftest herdrel-fix-5-passive-resumed-focus-no-early-claim ()
  "Opening a buffer with `:resumed t' records initial focus without sending FOCUS=1."
  (let* ((fake (herdrel-rf--make-fake-conn "core-5"))
         (conn (plist-get fake :conn))
         (focus-frames nil)
         (buf (herdrel-vt--make-terminal "*rf-passive-focus*" 24 80))
         (sim-focused t))
    (unwind-protect
        (cl-letf (((symbol-function 'herdrel-transport-live-p) (lambda (_tr) t))
                  ((symbol-function 'herdrel-transport-send-frame)
                   (lambda (_tr ch kind payload)
                     (when (eql kind herdrel-frame-focus)
                       (push (cons ch (aref payload 0)) focus-frames))))
                  ((symbol-function 'herdrel-vt-buffer-focused-p)
                   (lambda (_b) sim-focused)))
          (herdrel-vt--configure-buffer buf conn "t1" 33 :observe nil :resumed t)
          (should (buffer-local-value 'herdrel-vt--passive-focus-pending buf))

          ;; Initial display calls `herdrel-vt-sync-focus': MUST NOT send FOCUS=1.
          (herdrel-vt-sync-focus buf)
          (should (null focus-frames))
          (should (eq (buffer-local-value 'herdrel-vt--focus-state buf) t))
          (should-not (buffer-local-value 'herdrel-vt--passive-focus-pending buf))

          ;; Subsequent real focus loss -> sends FOCUS=0.
          (setq sim-focused nil)
          (herdrel-vt-sync-focus buf)
          (should (equal focus-frames '((33 . 0))))

          ;; Subsequent real focus gain -> sends FOCUS=1.
          (setq sim-focused t)
          (herdrel-vt-sync-focus buf)
          (should (equal focus-frames '((33 . 1) (33 . 0)))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

;;; =====================================================================
;;; Fix #6 (P2): Authoritative `herdrel' doc for groups & write ordering
;;; =====================================================================

(ert-deftest herdrel-fix-6-authoritative-group-doc-over-stale-label ()
  "Document membership wins; otherwise labels supply externally created groups."
  ;; Part A: Read priority prefers loaded document membership, then the group label.
  (let ((rec '(:address "t1" :state "live" :labels (:herdrel.group "stale-lbl"))))
    (let ((herdrel--doc '(:groups [(:name "doc-grp" :terminals ["t1"])])))
      (should (equal (herdrel-terminal-group rec) "doc-grp")))
    (let ((herdrel--doc '(:groups [])))
      (should (equal (herdrel-terminal-group rec) "stale-lbl")))
    (let ((herdrel--doc nil))
      (should (equal (herdrel-terminal-group rec) "stale-lbl")))
    (let ((herdrel--doc '(:groups [])))
      (should-not (herdrel-terminal-group '(:address "t1" :labels nil)))
      (should-not (herdrel-terminal-group
                   '(:address "t1" :labels (:herdrel.group ""))))))

  ;; Part B: Failed `doc.set' must NEVER write `terminal.label'; success writes doc first.
  (let* ((fake (herdrel-rf--make-fake-conn "core-6"))
         (herdrel--conn (plist-get fake :conn))
         (herdrel--doc '(:groups []))
         (herdrel--doc-version 1)
         (calls nil))
    ;; Case 1: doc CAS fails -> label is not touched.
    (cl-letf (((symbol-function 'herdrel-ensure-connected) (lambda () herdrel--conn))
              ((symbol-function 'herdrel-state-doc-cas-update)
               (lambda (&rest _) (push 'doc-fail calls) (error "CAS failed")))
              ((symbol-function 'herdrel-rpc-async-request)
               (lambda (_c method &rest _) (push method calls))))
      (should-error (herdrel-terminal-set-group "t1" "new-grp"))
      (should (equal calls '(doc-fail))))

    ;; Case 2: Group an App terminal without writing its layout or labels.
    (setq calls nil)
    (cl-letf (((symbol-function 'herdrel-ensure-connected) (lambda () herdrel--conn))
              ((symbol-function 'herdrel-state-doc-cas-update)
               (lambda (_c name fn &rest _)
                 (push name calls)
                 (list :value (funcall fn herdrel--doc) :version 2)))
              ((symbol-function 'herdrel-rpc-async-request)
               (lambda (_c method params &rest _) (push (list method params) calls))))
      (let ((herdrel-document-name "herdr-app"))
        (should-error (herdrel-terminal-set-group "t1" "new-grp") :type 'user-error)
        (should-not calls))
      (let ((herdrel-document-name "herdrel")
            (rec '(:address "t1" :labels (:where "Backend / API" :herdr.space "s1"
                                          :herdr.tab "tb1"))))
        (should-not (herdrel-terminal-group rec))
        (herdrel-terminal-set-field "t1" 'group "new-grp")
        (should (equal (nreverse calls)
                       '("herdrel" (terminal.label (:terminal "t1" :labels
                                                    (:herdrel.group "new-grp"))))))
        (should (equal (herdrel-terminal-group rec) "new-grp"))
        (herdrel-terminal-set-field "t1" 'group nil)
        (should-not (herdrel-terminal-group rec))))))

;;; =====================================================================
;;; Follow-up Fixes: Per-event snapshots, channel CLOSE recovery,
;;; doc cache reset across Cores, and current-buffer / timer Core guards
;;; =====================================================================

(ert-deftest herdrel-fix-7-deferred-hooks-preserve-per-event-turns-and-status ()
  "Batched events in one read preserve every turn number and intermediate status transition."
  (let* ((fake (herdrel-rf--make-fake-conn "core-7"))
         (conn (plist-get fake :conn))
         (tr (plist-get fake :transport))
         (st (herdrel-state-create))
         (herdrel--conn conn)
         (herdrel--state st)
         (herdrel--core-id "core-7")
         (herdrel--buffers (make-hash-table :test 'equal))
         (herdrel--last-status (make-hash-table :test 'equal))
         (herdrel--seen-written (make-hash-table :test 'equal))
         (seen-turns nil)
         (seen-statuses nil)
         (herdrel-turn-finished-hook
          (list (lambda (_addr turn _rec) (push turn seen-turns))))
         (herdrel-status-change-hook
          (list (lambda (_addr _prev cur _rec) (push cur seen-statuses)))))
    (herdrel--install-hooks)
    (cl-letf (((symbol-function 'herdrel-transport-live-p) (lambda (_tr) t))
              ((symbol-function 'herdrel-transport-send-frame) #'ignore)
              ((symbol-function 'herdrel-rpc-request)
               (lambda (_c method _p)
                 (if (eq method 'events.subscribe)
                     '(:channel 9 :seq 1 :terminals [(:address "t1" :state "live" :turn 0)])
                   (error "unexpected rpc %S" method)))))
      (herdrel-state-subscribe st conn)
      ;; Deliver 5 rapid events in a single transport read:
      ;; working -> blocked -> working, and turn=1 -> turn=2.
      (let* ((batch
              (concat
               (herdrel-rf--make-ndjson-event 2 "status" "t1" '(:status (:state "working")))
               (herdrel-rf--make-ndjson-event 3 "status" "t1" '(:status (:state "blocked")))
               (herdrel-rf--make-ndjson-event 4 "status" "t1" '(:status (:state "working")))
               (herdrel-rf--make-ndjson-event 5 "turn" "t1" '(:turn 1))
               (herdrel-rf--make-ndjson-event 6 "turn" "t1" '(:turn 2))))
             (frame (herdrel-transport-encode-frame 9 herdrel-frame-data batch)))
        (herdrel-transport-feed-bytes tr frame)
        (herdrel-state--flush-hooks st)
        (should (equal (nreverse seen-turns) '(1 2)))
        (should (equal (nreverse seen-statuses) '("working" "blocked" "working")))))))

(ert-deftest herdrel-fix-8-event-channel-close-reconnects-and-ensure-preserves-target ()
  "Event channel CLOSE schedules reconnect; `herdrel-ensure-connected' preserves saved target."
  (let* ((fake (herdrel-rf--make-fake-conn "core-8"))
         (conn (plist-get fake :conn))
         (st (herdrel-state-create))
         (herdrel--conn conn)
         (herdrel--state st)
         (herdrel--core-id "core-8")
         (herdrel--connect-command '("/opt/hc" "connect"))
         (herdrel--connect-env '(("HC_SESSION" . "saved-s8")
                                 ("HC_SOCKET" . nil)
                                 ("XDG_RUNTIME_DIR" . nil)
                                 ("XDG_STATE_HOME" . nil)
                                 ("XDG_CONFIG_HOME" . nil)))
         (herdrel--manual-disconnect nil)
         (herdrel--reconnect-timer nil)
         (herdrel--reconnect-attempt 0)
         (herdrel-auto-reconnect t)
         (shutdown-called nil)
         (captured-cmd nil)
         (captured-sess nil))
    (unwind-protect
        (progn
          ;; Event channel closes while pipe is still alive -> tears down conn & schedules reconnect.
          (cl-letf (((symbol-function 'jsonrpc-shutdown)
                     (lambda (c) (when (eq c conn) (setq shutdown-called t)))))
            (herdrel--on-state-change st 'closed nil))
          (should shutdown-called)
          (should (null herdrel--conn))
          (should (timerp herdrel--reconnect-timer))

          ;; Before timer fires, an on-demand `herdrel-ensure-connected' reuses saved command & env.
          (herdrel--cancel-reconnect)
          (cl-letf (((symbol-function 'herdrel-connect)
                     (lambda (&optional cmd)
                       (setq captured-cmd cmd
                             captured-sess (getenv "HC_SESSION")))))
            (herdrel-ensure-connected))
          (should (equal captured-cmd '("/opt/hc" "connect")))
          (should (equal captured-sess "saved-s8")))
      (herdrel--cancel-reconnect))))

(ert-deftest herdrel-fix-9-core-switch-resets-doc-cache-and-version ()
  "Switching to a different Core resets cached doc/version so stale groups & version filters clear."
  (let* ((fake-b (herdrel-rf--make-fake-conn "core-b"))
         (conn-b (plist-get fake-b :conn))
         (herdrel--conn nil)
         (herdrel--state nil)
         (herdrel--core-id "core-a")
         (herdrel--doc '(:groups [(:name "from-a" :terminals ["t1"])]))
         (herdrel--doc-version 100)
         (herdrel--machines '((:name "old-box")))
         (herdrel--buffers (make-hash-table :test 'equal))
         (herdrel--seen-written (make-hash-table :test 'equal))
         (herdrel--last-status (make-hash-table :test 'equal))
         (herdrel--manual-disconnect nil)
         (herdrel--reconnect-timer nil)
         (doc-get-called nil))
    (cl-letf (((symbol-function 'herdrel-rpc-connect) (lambda (&rest _) conn-b))
              ((symbol-function 'herdrel-state-subscribe)
               (lambda (st c &rest _)
                 (setf (herdrel-state-channel st) 3 (herdrel-state-conn st) c)
                 (herdrel-state-apply-snapshot
                  st '(:seq 1 :terminals [(:address "t1" :state "live")]))
                 3))
              ((symbol-function 'jsonrpc-running-p) (lambda (_) t))
              ((symbol-function 'herdrel-refresh-machines) #'ignore)
              ;; Simulate initial `doc.get' failing on Core B.
              ((symbol-function 'herdrel-refresh-doc) (lambda () (error "doc.get failed"))))
      (herdrel-connect)
      ;; Stale Core A doc & version MUST be cleared.
      (should (null herdrel--doc))
      (should (= herdrel--doc-version 0))
      (should (null herdrel--machines))
      (should (null (herdrel-terminal-group '(:address "t1" :labels nil))))
      ;; Core B's version=2 doc event MUST NOT be filtered by Core A's old version=100.
      (cl-letf (((symbol-function 'herdrel-rpc-async-request)
                 (lambda (_c method _p &rest _)
                   (when (eq method 'doc.get) (setq doc-get-called t)))))
        (herdrel--on-doc-change herdrel--state herdrel-document-name 2 nil)
        (should doc-get-called)))))

(ert-deftest herdrel-fix-10-current-buffer-command-and-restarted-timer-guard-core ()
  "Current-buffer commands refuse Core mismatch; stale `restarted' timer does not attach to new Core."
  (let* ((fake-a (herdrel-rf--make-fake-conn "core-a"))
         (fake-b (herdrel-rf--make-fake-conn "core-b"))
         (st-a (herdrel-state-create))
         (st-b (herdrel-state-create))
         (herdrel--conn (plist-get fake-a :conn))
         (herdrel--state st-a)
         (herdrel--core-id "core-a")
         (herdrel--buffers (make-hash-table :test 'equal))
         (buf-a (generate-new-buffer "*rf-guard-a*"))
         (reattached nil))
    (unwind-protect
        (progn
          (setf (herdrel-state-channel st-a) 4 (herdrel-state-conn st-a) (plist-get fake-a :conn))
          (setf (herdrel-state-channel st-b) 5 (herdrel-state-conn st-b) (plist-get fake-b :conn))
          (with-current-buffer buf-a
            (setq-local herdrel-vt--core-id "core-a")
            (setq-local herdrel-vt--address "t1")
            (setq-local herdrel-vt--observe-p nil))
          (puthash "t1" buf-a herdrel--buffers)

          ;; Queue a `restarted' timer while on Core A, then immediately switch to Core B.
          (cl-letf (((symbol-function 'jsonrpc-running-p) (lambda (_) t))
                    ((symbol-function 'herdrel-vt-attach)
                     (lambda (_c addr &rest _) (push addr reattached) buf-a)))
            (herdrel--on-terminal-restarted st-a "t1" '(:address "t1" :state "live"))
            (setq herdrel--conn (plist-get fake-b :conn)
                  herdrel--state st-b
                  herdrel--core-id "core-b")
            (sleep-for 0.05)
            ;; Timer from Core A MUST NOT reattach `buf-a' onto Core B!
            (should (null reattached)))

          ;; Running a current-buffer command inside `buf-a' while connected to Core B MUST error.
          (with-current-buffer buf-a
            (should-error (herdrel--current-or-read-terminal "Send: " t)
                          :type 'user-error)))
      (when (buffer-live-p buf-a) (kill-buffer buf-a)))))

(ert-deftest herdrel-fix-11-desktop-fallback-delegates-non-herdrel-ghostel ()
  "Non-herdrel `ghostel-mode' desktop records delegate to `ghostel-desktop-restore-buffer'."
  (let ((delegated nil))
    (cl-letf (((symbol-function 'ghostel-desktop-restore-buffer)
               (lambda (fn bn data)
                 (setq delegated (list fn bn data))
                 'plain-ghostel-buf)))
      (should (eq (herdrel-desktop-restore-buffer nil "*ghostel*" '(:dir "/tmp"))
                  'plain-ghostel-buf))
      (should (equal delegated '(nil "*ghostel*" (:dir "/tmp")))))))

(ert-deftest herdrel-fix-12-minimum-contrast-adapts-light-theme-colors ()
  "WCAG `herdrel-vt-minimum-contrast' darkens unreadable colors on light bg and preserves high-contrast ones."
  ;; 1. Pure WCAG math checks on white #ffffff background:
  (let ((white-adj (herdrel-color-ensure-contrast "#ffffff" "#ffffff" 4.5))
        (pale-adj (herdrel-color-ensure-contrast "#f0f0f0" "#ffffff" 4.5))
        (yellow-adj (herdrel-color-ensure-contrast "#ffff00" "#ffffff" 4.5))
        (black-adj (herdrel-color-ensure-contrast "#000000" "#ffffff" 4.5))
        (darkbox-adj (herdrel-color-ensure-contrast "#000000" "#1e2028" 4.5)))
    ;; Already high-contrast black-on-white stays untouched.
    (should (equal black-adj "#000000"))
    ;; Unreadable light colors on white are darkened to >= 4.5 contrast.
    (dolist (hex (list white-adj pale-adj yellow-adj))
      (should-not (equal hex "#ffffff"))
      (should (>= (herdrel-color-contrast-ratio
                   (herdrel-color-relative-luminance (herdrel-color-hex-to-rgb hex))
                   1.0)
                  4.5)))
    ;; Dark text on dark box is lightened to >= 4.5 contrast.
    (should (>= (herdrel-color-contrast-ratio
                 (herdrel-color-relative-luminance (herdrel-color-hex-to-rgb darkbox-adj))
                 (herdrel-color-relative-luminance (herdrel-color-hex-to-rgb "#1e2028")))
                4.5)))

  ;; 2. Real ghostel buffer pass with white/pale ANSI & 24-bit RGB on #ffffff background:
  (let ((buf (herdrel-vt--make-terminal "*rf-contrast*" 5 40))
        (herdrel-vt-minimum-contrast 4.5))
    (unwind-protect
        (cl-letf (((symbol-function 'herdrel-vt--default-colors)
                   (lambda (&optional _fr) (cons "#000000" "#ffffff"))))
          (with-current-buffer buf
            (ghostel-write-output
             (concat (unibyte-string 27 ?\[ ?9 ?7 ?m ?W 27 ?\[ ?0 ?m)
                     (unibyte-string 27 ?\[ ?3 ?8 ?\; ?2 ?\; ?2 ?4 ?0 ?\; ?2 ?4 ?0 ?\; ?2 ?4 ?0 ?m ?P 27 ?\[ ?0 ?m)
                     (unibyte-string 27 ?\[ ?4 ?8 ?\; ?2 ?\; ?3 ?0 ?\; ?3 ?2 ?\; ?4 ?0 ?m ?D 27 ?\[ ?0 ?m)))
            (ghostel--commit-frame buf)
            (herdrel-vt--apply-contrast buf :start (point-min) :end (+ (point-min) 3))
            (let* ((f-w (get-text-property (point-min) 'face))
                   (f-p (get-text-property (1+ (point-min)) 'face))
                   (f-d (get-text-property (+ 2 (point-min)) 'face))
                   (fg-w (car (herdrel-color-extract-face-colors f-w nil)))
                   (fg-p (car (herdrel-color-extract-face-colors f-p nil)))
                   (fg-d (car (herdrel-color-extract-face-colors f-d nil))))
              (should fg-w)
              (should-not (equal fg-w "#ffffff"))
              (should fg-p)
              (should-not (equal fg-p "#f0f0f0"))
              (should fg-d)
              (should-not (equal fg-d "#000000")))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest herdrel-fix-13-buffer-name-includes-agent-and-respects-manual-rename ()
  "Buffer names include agent/custom names, update dynamically, and respect manual renames."
  ;; Format cases:
  (should (equal (herdrel-vt-format-buffer-name "t1" nil)
                 "*herdrel: t1*"))
  (should (equal (herdrel-vt-format-buffer-name
                  "t1" '(:address "t1" :foreground (:name "zsh")))
                 "*herdrel: zsh (t1)*"))
  (should (equal (herdrel-vt-format-buffer-name
                  "t1" '(:address "t1" :status (:state "working" :app "claude")
                                  :foreground (:name "node")))
                 "*herdrel: Claude Code (t1)*"))
  (should (equal (herdrel-vt-format-buffer-name
                  "t1" '(:address "t1" :argv ["codex"] :labels (:herdrel.name "backend")))
                 "*herdrel: backend · Codex (t1)*"))
  (should (equal (herdrel-vt-format-buffer-name
                  "t1" '(:address "t1" :status (:state "idle" :app "claude")
                                  :labels (:herdrel.name "Claude Code")))
                 "*herdrel: Claude Code (t1)*"))

  ;; Dynamic rename + manual rename preservation:
  (let ((buf (generate-new-buffer "*herdrel: t9*")))
    (unwind-protect
        (with-current-buffer buf
          (setq-local herdrel-vt--address "t9")
          (setq-local herdrel-vt--managed-buffer-name (buffer-name buf))
          (herdrel-vt-sync-buffer-name
           buf '(:address "t9" :status (:state "working" :app "agy")))
          (should (equal (buffer-name buf) "*herdrel: Antigravity (t9)*"))
          ;; User renames manually -> subsequent Core events must not clobber it.
          (rename-buffer "*my-custom-agent*" t)
          (herdrel-vt-sync-buffer-name
           buf '(:address "t9" :status (:state "working" :app "claude")))
          (should (equal (buffer-name buf) "*my-custom-agent*")))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest herdrel-fix-14-main-screen-rows-only-resize-policy ()
  "Main-screen `grow-only' skips shrinks, allows growth, and syncs on alt-screen entry."
  (let* ((fake (herdrel-rf--make-fake-conn "core-14"))
         (conn (plist-get fake :conn))
         (sent-resizes nil)
         (buf (herdrel-vt--make-terminal "*rf-resize-pol*" 24 80))
         (win (selected-window))
         (herdrel-vt-resize-debounce 0)
         (herdrel-vt-main-screen-rows-resize 'grow-only))
    (unwind-protect
        (cl-letf (((symbol-function 'herdrel-transport-live-p) (lambda (_tr) t))
                  ((symbol-function 'herdrel-transport-send-frame)
                   (lambda (_tr _ch kind payload)
                     (when (eql kind herdrel-frame-resize)
                       (push (herdrel-transport-decode-resize payload) sent-resizes)))))
          (set-window-buffer win buf)
          (herdrel-vt--configure-buffer buf conn "t1" 44)
          ;; 1. Initial size seeded from ghostel: requesting same 80x24 sends nothing.
          (should (equal (buffer-local-value 'herdrel-vt--last-sent-size buf) '(80 . 24)))
          (herdrel-vt-request-resize buf win 80 24 t)
          (should (null sent-resizes))

          ;; 2. Main screen + `grow-only': shrink (80x16) is skipped, restore (80x24) is no-op.
          (herdrel-vt-request-resize buf win 80 16 t)
          (herdrel-vt-request-resize buf win 80 24 t)
          (should (null sent-resizes))

          ;; 3. Main screen + `grow-only': real height growth (80x40, e.g. C-x 1) IS sent.
          (herdrel-vt-request-resize buf win 80 40 t)
          (should (equal sent-resizes '((80 . 40))))

          ;; 4. Width change (100x40) IS sent.
          (herdrel-vt-request-resize buf win 100 40 t)
          (should (equal sent-resizes '((100 . 40) (80 . 40))))

          ;; 5. Entering alt-screen (e.g. vim) auto-syncs true leader window size.
          (setq sent-resizes nil)
          (cl-letf (((symbol-function 'herdrel-vt-window-grid-size)
                     (lambda (_w) '(100 . 20))))
            (with-current-buffer buf
              (herdrel-vt--feed-vt-chunk (unibyte-string 27 ?\[ ?? ?1 ?0 ?4 ?9 ?h))))
          (should (equal sent-resizes '((100 . 20))))

          ;; 6. Exit alt-screen + numeric settle delay: popup shrink then restore cancels timer.
          (with-current-buffer buf
            (herdrel-vt--feed-vt-chunk (unibyte-string 27 ?\[ ?? ?1 ?0 ?4 ?9 ?l)))
          (let ((herdrel-vt-main-screen-rows-resize 0.2))
            (setq sent-resizes nil)
            (herdrel-vt-request-resize buf win 100 12)
            (should (timerp (buffer-local-value 'herdrel-vt--resize-timer buf)))
            (herdrel-vt-request-resize buf win 100 20)
            (should (null (buffer-local-value 'herdrel-vt--resize-timer buf)))
            (should (null sent-resizes))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest herdrel-fix-15-streaming-hides-cursor-and-evil-respects-it ()
  "Streaming output hides the Emacs cursor, resists Evil refresh, and restores when idle or typing."
  (let* ((fake (herdrel-rf--make-fake-conn "core-15"))
         (conn (plist-get fake :conn))
         (buf (herdrel-vt--make-terminal "*rf-stream-cursor*" 10 40))
         (herdrel-vt-hide-cursor-while-streaming 0.05))
    (unwind-protect
        (cl-letf (((symbol-function 'herdrel-transport-live-p) (lambda (_tr) t))
                  ((symbol-function 'herdrel-transport-send-frame) (lambda (&rest _) nil)))
          (herdrel-vt--configure-buffer buf conn "t1" 45)
          (with-current-buffer buf
            (setq-local ghostel--cursor-style 1)
            (setq cursor-type 'box)
            ;; 1. Streaming chunk hides cursor & blocks ghostel cursor changes.
            (herdrel-vt--feed-vt-chunk (unibyte-string ?h ?e ?l ?l ?o))
            (should herdrel-vt--streaming-cursor-hidden)
            (should (null cursor-type))
            (should ghostel-ignore-cursor-change)
            (should (timerp herdrel-vt--cursor-restore-timer))

            ;; 2. Evil cursor refresh in emacs-state must NOT resurrect box cursor.
            (when (require 'evil nil t)
              (evil-local-mode 1)
              (evil-emacs-state)
              (herdrel-vt--install-evil-cursor-guard)
              (evil-refresh-cursor)
              (should (null cursor-type)))

            ;; 3. After quiet period, cursor restores to ghostel's style (box).
            (sleep-for 0.08)
            (should-not herdrel-vt--streaming-cursor-hidden)
            (should-not ghostel-ignore-cursor-change)
            (should (eq cursor-type 'box))

            ;; 4. When terminal hides cursor (style nil), Evil refresh keeps it nil.
            (setq-local ghostel--cursor-style nil)
            (ghostel--apply-cursor-style)
            (should (null cursor-type))
            (when (featurep 'evil)
              (evil-refresh-cursor)
              (should (null cursor-type)))

            ;; 5. User keystroke restores cursor immediately and suppresses hiding for echo.
            (setq-local ghostel--cursor-style 1)
            (herdrel-vt--feed-vt-chunk (unibyte-string ?x))
            (should herdrel-vt--streaming-cursor-hidden)
            (ghostel-send-string "a" t)
            (should-not herdrel-vt--streaming-cursor-hidden)
            (should (eq cursor-type 'box))
            ;; Immediate echo right after typing keeps cursor visible.
            (herdrel-vt--feed-vt-chunk (unibyte-string ?a))
            (should-not herdrel-vt--streaming-cursor-hidden)
            (should (eq cursor-type 'box))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest herdrel-fix-15b-streaming-restores-cursor-when-ignore-cursor-change ()
  "Streaming restores the editor cursor when `ghostel-ignore-cursor-change' is non-nil."
  (let* ((fake (herdrel-rf--make-fake-conn "core-15b"))
         (conn (plist-get fake :conn))
         (buf (herdrel-vt--make-terminal "*rf-stream-cursor-ignore*" 10 40))
         (ghostel-ignore-cursor-change t)
         (herdrel-vt-hide-cursor-while-streaming 0.05))
    (unwind-protect
        (cl-letf (((symbol-function 'herdrel-transport-live-p) (lambda (_tr) t))
                  ((symbol-function 'herdrel-transport-send-frame) (lambda (&rest _) nil)))
          (herdrel-vt--configure-buffer buf conn "t1b" 46)
          (with-current-buffer buf
            (setq-local ghostel--cursor-style 1)
            (setq cursor-type 'box)
            (herdrel-vt--feed-vt-chunk (unibyte-string ?h ?e ?l ?l ?o))
            (should herdrel-vt--streaming-cursor-hidden)
            (should (null cursor-type))
            (sleep-for 0.08)
            (should-not herdrel-vt--streaming-cursor-hidden)
            (should ghostel-ignore-cursor-change)
            (should (eq cursor-type 'box))
            ;; Typing during a later burst restores the saved cursor too.
            (herdrel-vt--feed-vt-chunk (unibyte-string ?x))
            (should herdrel-vt--streaming-cursor-hidden)
            (should (null cursor-type))
            (ghostel-send-string "a" t)
            (should-not herdrel-vt--streaming-cursor-hidden)
            (should (eq cursor-type 'box))
            ;; Entering and leaving readonly mode during a burst must not
            ;; leave `cursor-type' stuck at nil or poison later restores.
            (setq herdrel-vt--last-user-input-time nil
                  cursor-type '(bar . 2))
            (herdrel-vt--feed-vt-chunk (unibyte-string ?y))
            (should herdrel-vt--streaming-cursor-hidden)
            (should (null cursor-type))
            (let ((inhibit-message t))
              (ghostel-emacs-mode))
            (should-not herdrel-vt--streaming-cursor-hidden)
            (let ((inhibit-message t))
              (ghostel-emacs-mode))
            (should (equal cursor-type '(bar . 2)))
            (herdrel-vt--feed-vt-chunk (unibyte-string ?z))
            (should herdrel-vt--streaming-cursor-hidden)
            (should (null cursor-type))
            (sleep-for 0.08)
            (should-not herdrel-vt--streaming-cursor-hidden)
            (should (equal cursor-type '(bar . 2)))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest herdrel-fix-16-unified-list-parameters-and-finished-filter ()
  "`herdrel-list' and `herdrel-agents' share `*herdrel-agents*' with distinct defaults & filters."
  (let* ((st (herdrel-state-create))
         (herdrel--state st)
         (herdrel--doc nil)
         (herdrel--conn nil)
         (herdrel-agents-default-sort 'priority)
         (herdrel-agents-columns '(agent group name address status))
         (herdrel-agents-fold nil)
         (herdrel-agents-include-non-agents nil)
         (herdrel-agents--changed (make-hash-table :test 'equal)))
    (unwind-protect
        (cl-letf (((symbol-function 'herdrel-ensure-connected) (lambda () nil))
                  ((symbol-function 'herdrel-ui--display-buffer) (lambda (_buf) nil)))
          (puthash "t1"
                   (list :address "t1" :state "live" :turn 3
                         :name "api" :cwd "/tmp/work"
                         :status (list :state "working" :app "agy")
                         :labels (list :herdrel.group "ops"
                                       :where "MySpace / Tab1"))
                   (herdrel-state-terminals st))
          (puthash "t2"
                   (list :address "t2" :state "live" :turn 0
                         :name "plain-cli" :cwd "/tmp/plain-cli"
                         :foreground (list :name "zsh")
                         :labels (list :herdrel.group "other"))
                   (herdrel-state-terminals st))
          (puthash "t3"
                   (list :address "t3" :state "finished" :reason "exit" :turn 1
                         :name "done-job" :cwd "/tmp/fin-job"
                         :foreground (list :name "sh")
                         :labels (list :herdrel.group "ops"))
                   (herdrel-state-terminals st))
          (setf (herdrel-state-order st) '("t1" "t2" "t3"))

          ;; 1. Show addresses in both views.  List includes shells and hides finished rows.
          (herdrel-list)
          (with-current-buffer "*herdrel-agents*"
            (should herdrel-agents--show-all)
            (should-not herdrel-agents--show-finished)
            (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "agy" txt))
              (should (string-match-p "ops +│ +api" txt))
              (should-not (string-match-p "MySpace\\|Tab1" txt))
              (should (string-match-p "plain-cli" txt))
              (should (string-match-p "\\bt1\\b" txt))
              (should (string-match-p "\\bt2\\b" txt))
              (should-not (string-match-p "done-job" txt)))

            ;; 2. Toggle finished (`f') -> Finished section appears with t3.
            (herdrel-ui--agents-toggle-finished)
            (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "Finished" txt))
              (should (string-match-p "done-job" txt))
              (should (string-match-p "\\bt3\\b" txt)))

            ;; 3. Filter by group (`G') -> keeps ops (t1, t3), hides other (t2).
            (herdrel-ui--agents-filter-group "ops")
            (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "g:ops" (car header-line-format)))
              (should (string-match-p "agy" txt))
              (should (string-match-p "done-job" txt))
              (should-not (string-match-p "plain-cli" txt))))

          ;; 4. Agents restores the filters and keeps the configured address field.
          (herdrel-agents)
          (with-current-buffer "*herdrel-agents*"
            (should-not herdrel-agents--show-all)
            (should-not herdrel-agents--show-finished)
            (should-not herdrel-agents--group-filter)
            (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "agy" txt))
              (should-not (string-match-p "plain-cli" txt))
              (should-not (string-match-p "done-job" txt))
              (should (string-match-p "\\bt1\\b" txt)))))
      (when (get-buffer "*herdrel-agents*") (kill-buffer "*herdrel-agents*")))))

(ert-deftest herdrel-agents-expanded-trees-and-section-defaults ()
  "Keep manual folds across refreshes and apply defaults to new overviews."
  (let* ((herdrel--state (herdrel-state-create))
         (herdrel--doc nil)
         (herdrel-agents--changed (make-hash-table :test 'equal))
         (herdrel-agents-default-sort 'priority)
         (herdrel-agents-fold nil))
    (dolist (rec '((:address "a" :state "live" :status (:state "idle" :app "claude"))
                   (:address "b" :state "live" :parent "a" :status (:state "idle" :app "codex"))
                   (:address "c" :state "live" :turn 1 :labels (:herdr.seen "0")
                    :status (:state "done" :app "codex"))))
      (puthash (plist-get rec :address) rec (herdrel-state-terminals herdrel--state)))
    (setf (herdrel-state-order herdrel--state) '("a" "b" "c"))
    (with-temp-buffer
      (herdrel-agents-mode)
      (herdrel-agents--render)
      (should (herdrel-agents--find-prop 'herdrel-agents-section "status-done"))
      (should (herdrel-agents--find-prop 'herdrel-address "b"))
      (goto-char (herdrel-agents--find-prop 'herdrel-address "a"))
      (herdrel-ui--agents-toggle-fold)
      (herdrel-agents--render)
      (should-not (herdrel-agents--find-prop 'herdrel-address "b")))
    (let ((herdrel-agents-fold t))
      (with-temp-buffer
        (herdrel-agents-mode)
        (herdrel-agents--render)
        (should-not (herdrel-agents--find-prop 'herdrel-address "a"))
        (should-not (herdrel-agents--find-prop 'herdrel-address "c"))
        (goto-char (herdrel-agents--find-prop 'herdrel-agents-section "status-idle"))
        (herdrel-ui--agents-toggle-fold)
        (herdrel-agents--render)
        (should-not (herdrel-agents--find-prop 'herdrel-address "b"))
        (goto-char (herdrel-agents--find-prop 'herdrel-address "a"))
        (herdrel-ui--agents-toggle-fold)
        (should (herdrel-agents--find-prop 'herdrel-address "b"))
        (should-not (herdrel-agents--find-prop 'herdrel-address "c"))
        (herdrel-ui--agents-toggle-sort)
        (should (herdrel-agents--find-prop 'herdrel-agents-section "ungrouped"))
        (should-not (herdrel-agents--find-prop 'herdrel-address "a"))))))

(ert-deftest herdrel-fix-17-agents-view-priority-group-folding-and-bubbling ()
  "Check priority, logical groups and helper bubbling."
  (let* ((st (herdrel-state-create))
         (herdrel--state st)
         (herdrel--doc nil)
         (herdrel--conn nil)
         (herdrel-agents-default-sort 'priority)
         (herdrel-agents-fold nil)
         (herdrel-agents-include-non-agents nil)
         (herdrel-agents--changed (make-hash-table :test 'equal))
         (buf (get-buffer-create "*herdrel-agents*")))
    (unwind-protect
        (progn
          ;; t1: pinned idle agent in group Alpha
          (puthash "t1"
                   (list :address "t1" :state "live" :turn 2
                         :status (list :state "idle" :app "claude")
                         :labels (list :herdr.pinned "1" :herdr.seen "2"
                                       :herdrel.group "Alpha"))
                   (herdrel-state-terminals st))
          ;; t2: working parent agent in group Beta with blocked helper t2b
          (puthash "t2"
                   (list :address "t2" :state "live" :turn 1
                         :status (list :state "working" :app "agy")
                         :labels (list :herdr.seen "0" :herdrel.group "Beta"
                                       :herdrel.name "Refactor" :where "Other / AppTab"))
                   (herdrel-state-terminals st))
          (puthash "t2b"
                   (list :address "t2b" :state "live" :parent "t2" :turn 1
                         :name "helper-blocked"
                         :status (list :state "blocked" :app "codex")
                         :labels (list :herdrel.group "Beta"))
                   (herdrel-state-terminals st))
          ;; t3: idle agent in group Alpha
          (puthash "t3"
                   (list :address "t3" :state "live" :turn 1
                         :status (list :state "idle" :app "gemini")
                         :labels (list :herdr.seen "1" :herdrel.group "Alpha"))
                   (herdrel-state-terminals st))
          ;; t4: plain shell (no status/template) -> hidden until `a' toggle
          (puthash "t4"
                   (list :address "t4" :state "live" :turn 0
                         :cwd "/tmp/plain-shell" :labels (list :where "Other / Shell")
                         :foreground (list :name "zsh"))
                   (herdrel-state-terminals st))
          (setf (herdrel-state-order st) '("t1" "t2" "t2b" "t3" "t4"))

          (with-current-buffer buf
            (herdrel-agents-mode)
            ;; A blocked helper must override a previous manual fold.
            (puthash "t2" t herdrel-agents--helper-folds)
            (herdrel-agents--render)
            (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
              ;; Pinned section on top; t2 bubbled up to "Needs you" because helper t2b is blocked;
              ;; blocked helper t2b is forced expanded; Idle starts open; plain shell hidden.
              (should (string-match-p "Pinned" txt))
              (should (string-match-p "Needs you" txt))
              (should (string-match-p "Beta +│ +Refactor" txt))
              (should (string-match-p "helper-blocked" txt))
              (should (string-match-p "▾ Idle (1)" txt))
              (should (string-match-p "gemini" txt))
              (should-not (string-match-p "plain-shell" txt)))

            ;; Fold Idle to hide gemini.
            (goto-char (herdrel-agents--find-prop 'herdrel-agents-section "status-idle"))
            (herdrel-ui--agents-toggle-fold)
            (should-not (string-match-p "gemini" (buffer-string)))

            ;; Group by Herdrel membership even when the App supplied a different label.
            (herdrel-ui--agents-toggle-sort)
            (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "▾ Beta" txt))
              (should-not (string-match-p "AppTab" txt))
              (should-not (string-match-p "▾ Other" txt))
              (should (string-match-p "▾ Alpha" txt)))

            ;; The directory is a row hint, never a group.
            (herdrel-ui--agents-toggle-all)
            (should (string-match-p "▾ Ungrouped" (buffer-string)))
            (should-not (string-match-p "▾ Other" (buffer-string)))
            (should-not (string-match-p "▾ plain-shell" (buffer-string)))
            (should (string-match-p "plain-shell"
                                    (buffer-substring-no-properties (point-min) (point-max))))

            ;; `herdrel--current-or-read-terminal' picks agent under point.
            (goto-char (herdrel-agents--find-prop 'herdrel-address "t2"))
            (should (equal (herdrel--current-or-read-terminal) "t2"))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest herdrel-fix-18-notify-sound-options-and-fallback ()
  "Optional `herdrel-notify-sound' plays bundled/custom sounds cleanly per mode and visibility."
  (let ((played nil)
        (herdrel--buffers (make-hash-table :test 'equal))
        (herdrel-notify-sound-done 'bundled)
        (herdrel-notify-sound-blocked 'bundled)
        (herdrel-notify-sound-when-visible nil))
    ;; Bundled Herdr App assets exist and resolve cleanly.
    (should (string-suffix-p "done.mp3" (herdrel--resolve-sound 'done)))
    (should (string-suffix-p "request.mp3" (herdrel--resolve-sound 'blocked)))
    ;; Missing custom file falls back to bundled Herdr App sound.
    (let ((herdrel-notify-sound-done "/nonexistent/herdrel-missing-sound.mp3"))
      (should (string-suffix-p "done.mp3" (herdrel--resolve-sound 'done))))
    ;; Bell option resolves to `bell'.
    (let ((herdrel-notify-sound-done 'bell))
      (should (eq (herdrel--resolve-sound 'done) 'bell)))

    (cl-letf (((symbol-function 'notifications-notify) (lambda (&rest _) nil))
              ((symbol-function 'herdrel--play-sound-file)
               (lambda (file) (push (file-name-nondirectory file) played)))
              ((symbol-function 'herdrel--buffer-visible-in-focused-frame-p)
               (lambda (_b) nil)))
      ;; 1. Default nil: silent on both done and blocked.
      (let ((herdrel-notify-sound nil))
        (herdrel--notify-on-turn "t1" 1 '(:address "t1" :name "agy"))
        (herdrel--notify-on-status "t1" "working" "blocked" '(:address "t1" :name "agy"))
        (should (null played)))

      ;; 2. `done': plays only done.mp3, not request.mp3.
      (let ((herdrel-notify-sound 'done))
        (herdrel--notify-on-turn "t1" 2 '(:address "t1" :name "agy"))
        (herdrel--notify-on-status "t1" "working" "blocked" '(:address "t1" :name "agy"))
        (should (equal played '("done.mp3"))))

      ;; 3. t: plays both done.mp3 and request.mp3.
      (setq played nil)
      (let ((herdrel-notify-sound t))
        (herdrel--notify-on-turn "t1" 3 '(:address "t1" :name "agy"))
        (herdrel--notify-on-status "t1" "working" "blocked" '(:address "t1" :name "agy"))
        (should (equal played '("request.mp3" "done.mp3"))))

      ;; 4. Focused terminal suppressed unless `herdrel-notify-sound-when-visible' is t.
      (setq played nil)
      (puthash "t1" (current-buffer) herdrel--buffers)
      (cl-letf (((symbol-function 'herdrel--buffer-visible-in-focused-frame-p)
                 (lambda (_b) t)))
        (let ((herdrel-notify-sound t)
              (herdrel-notify-sound-when-visible nil))
          (herdrel--notify-on-turn "t1" 4 '(:address "t1" :name "agy"))
          (should (null played)))
        (let ((herdrel-notify-sound t)
              (herdrel-notify-sound-when-visible t))
          (herdrel--notify-on-turn "t1" 5 '(:address "t1" :name "agy"))
          (should (equal played '("done.mp3"))))))))

(ert-deftest herdrel-fix-19-child-frame-popup-option-and-same-window-open ()
  "Optional `herdrel-ui-popup-child-frame' uses built-in child-frame and dismisses on open."
  (let ((buf (generate-new-buffer "*rf-cf-test*"))
        (captured-action nil)
        (pop-called nil)
        (deleted-frame nil)
        (focused-frame nil))
    (unwind-protect
        (progn
          ;; 1. Default nil -> uses standard `pop-to-buffer'.
          (let ((herdrel-ui-popup-child-frame nil))
            (cl-letf (((symbol-function 'pop-to-buffer)
                       (lambda (b &rest _) (setq pop-called b))))
              (herdrel-ui--display-buffer buf)
              (should (eq pop-called buf))))

          ;; 2. Non-nil on GUI -> invokes `display-buffer' with `display-buffer-in-child-frame'.
          (let ((herdrel-ui-popup-child-frame t)
                (noninteractive nil))
            (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
                      ((symbol-function 'herdrel-ui--popup-frame-p) (lambda (&optional _) nil))
                      ((symbol-function 'herdrel-ui--find-popup-frame) (lambda () nil))
                      ((symbol-function 'display-buffer)
                       (lambda (_b action)
                         (setq captured-action action)
                         nil)))
              (herdrel-ui--display-buffer buf)
              (should (equal (car captured-action)
                             '(herdrel-ui--reuse-popup display-buffer-in-child-frame)))
              (let ((params (alist-get 'child-frame-parameters (cdr captured-action))))
                (should (eq (alist-get 'herdrel-popup params) t)))))

          ;; 3. `herdrel--dismiss-popup-frame' deletes popup child-frame and refocuses parent.
          (cl-letf (((symbol-function 'selected-frame) (lambda () 'fake-child))
                    ((symbol-function 'frame-live-p) (lambda (f) (memq f '(fake-child fake-parent))))
                    ((symbol-function 'frame-parameter)
                     (lambda (f p) (and (eq f 'fake-child) (eq p 'herdrel-popup))))
                    ((symbol-function 'frame-parent)
                     (lambda (f) (when (eq f 'fake-child) 'fake-parent)))
                    ((symbol-function 'delete-frame)
                     (lambda (f &optional _) (setq deleted-frame f)))
                    ((symbol-function 'select-frame-set-input-focus)
                     (lambda (f &optional _) (setq focused-frame f))))
            (should (herdrel--dismiss-popup-frame))
            (should (eq deleted-frame 'fake-child))
            (should (eq focused-frame 'fake-parent)))

          ;; 4. `herdrel-open-terminal-display': `same-window', `fullscreen', and reuse.
          (let* ((fake (herdrel-rf--make-fake-conn "core-19"))
                 (herdrel--conn (plist-get fake :conn))
                 (herdrel--state (herdrel-state-create))
                 (herdrel--buffers (make-hash-table :test 'equal))
                 (other (generate-new-buffer "*rf-other*")))
            (unwind-protect
                (cl-letf (((symbol-function 'herdrel-ensure-connected) (lambda () herdrel--conn))
                          ((symbol-function 'herdrel--dismiss-popup-frame)
                           (lambda () (ert-fail "Session code dismissed a UI popup")))
                          ((symbol-function 'herdrel-vt-sync-focus) (lambda (&rest _) nil))
                          ((symbol-function 'herdrel-maybe-mark-seen) (lambda (&rest _) nil)))
                  (with-current-buffer buf
                    (setq-local herdrel-vt--channel 99)
                    (setq-local herdrel-vt--conn herdrel--conn)
                    (setq-local herdrel-vt--observe-p nil))
                  (puthash "t1" buf herdrel--buffers)
                  ;; a) `same-window' (default): switches in current window without breaking splits.
                  (delete-other-windows)
                  (switch-to-buffer other)
                  (split-window-below)
                  (should (= (length (window-list)) 2))
                  (let ((herdrel-open-terminal-display 'same-window))
                    (herdrel-open-terminal "t1")
                    (should (= (length (window-list)) 2))
                    (should (eq (window-buffer (selected-window)) buf)))
                  ;; b) `fullscreen' when hidden -> takes full frame.
                  (delete-other-windows)
                  (switch-to-buffer other)
                  (split-window-below)
                  (let ((herdrel-open-terminal-display 'fullscreen))
                    (herdrel-open-terminal "t1")
                    (should (= (length (window-list)) 1))
                    (should (eq (window-buffer (selected-window)) buf)))
                  ;; c) `fullscreen' when already visible -> reuses window & preserves split!
                  (let ((w2 (split-window-below)))
                    (set-window-buffer w2 other)
                    (select-window w2)
                    (should (= (length (window-list)) 2))
                    (let ((herdrel-open-terminal-display 'fullscreen))
                      (herdrel-open-terminal "t1")
                      (should (= (length (window-list)) 2))
                      (should (eq (window-buffer (selected-window)) buf)))))
              (delete-other-windows)
              (when (buffer-live-p other) (kill-buffer other)))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest herdrel-fix-20-scroll-and-unanchored-redraw-contrast ()
  "Mouse scrolling and un-anchored redraws never leave raw low-contrast faces."
  (let* ((buf (generate-new-buffer "*rf-scroll-contrast*"))
         (herdrel-vt-minimum-contrast 4.5)
         (herdrel-vt--contrast-tail-chars 64)
         (scan-calls 0)
         (orig-apply (symbol-function 'herdrel-color-apply-region-contrast)))
    (unwind-protect
        (cl-letf (((symbol-function 'herdrel-vt--default-colors)
                   (lambda (&optional _fr) (cons "#111111" "#ffffff")))
                  ((symbol-function 'herdrel-color-apply-region-contrast)
                   (lambda (&rest args)
                     (setq scan-calls (1+ scan-calls))
                     (apply orig-apply args))))
          (with-current-buffer buf
            ;; 1. Build a buffer > tail-chars with raw low-contrast gray everywhere.
            (let ((inhibit-read-only t))
              (dotimes (i 12)
                (insert (propertize (format "line-%02d-content\n" i)
                                    'face '(:foreground "#cccccc")))))
            ;; Cold-start anchored redraw adapts only the trailing 64 chars.
            (herdrel-vt--apply-contrast buf :incremental t)
            (let ((top-fg (plist-get (get-text-property (point-min) 'face) :foreground))
                  (bot-fg (plist-get (get-text-property (1- (point-max)) 'face) :foreground)))
              (should (equal top-fg "#cccccc"))
              (should-not (equal bot-fg "#cccccc")))

            ;; 2. Scroll up to top -> pre-redisplay adapts top span; repeat is O(1) no-op.
            (setq scan-calls 0)
            (herdrel-vt--apply-contrast buf :start (point-min) :end (+ (point-min) 64))
            (should (= scan-calls 1))
            (should-not (equal (plist-get (get-text-property (point-min) 'face) :foreground)
                               "#cccccc"))
            (herdrel-vt--apply-contrast buf :start (point-min) :end (+ (point-min) 64))
            (should (= scan-calls 1))

            ;; 3. Simulate un-anchored redraw while user is scrolled up (new raw text at bottom,
            ;;    `post-redraw-contrast' never ran).
            (let ((new-start (point-max))
                  (inhibit-read-only t))
              (save-excursion
                (goto-char (point-max))
                (insert (propertize "fresh-unanchored-output\n"
                                    'face '(:foreground "#dddddd"))))
              ;; Pre-redisplay runs while still scrolled up at top -> resets coverage to top.
              (herdrel-vt--apply-contrast buf :start (point-min) :end (+ (point-min) 64))
              ;; User scrolls back down to bottom -> pre-redisplay adapts fresh bottom text!
              (herdrel-vt--apply-contrast buf :start new-start :end (point-max))
              (let ((fg (plist-get (get-text-property new-start 'face) :foreground)))
                (should-not (equal fg "#dddddd"))
                (should (>= (herdrel-color-contrast-ratio
                             (herdrel-color-relative-luminance (herdrel-color-hex-to-rgb fg))
                             1.0)
                            4.5)))

              ;; 4. Multi-window coverage (top + bottom) merges without rescanning either.
              (setq scan-calls 0)
              (herdrel-vt--apply-contrast buf :start (point-min) :end (+ (point-min) 64))
              (herdrel-vt--apply-contrast buf :start new-start :end (point-max))
              (should (= scan-calls 0)))

            ;; 5. Buffer shrink (e.g. `clear`) clamps intervals cleanly before subsequent growth.
            (let ((inhibit-read-only t))
              (erase-buffer)
              (insert (propertize "short\n" 'face '(:foreground "#dddddd"))))
            (herdrel-vt--apply-contrast buf :incremental t)
            (should-not (equal (plist-get (get-text-property (point-min) 'face) :foreground)
                               "#dddddd"))
            (let ((pos (point-max))
                  (inhibit-read-only t))
              (save-excursion
                (goto-char (point-max))
                (insert (propertize "after-shrink\n" 'face '(:foreground "#dddddd"))))
              (herdrel-vt--apply-contrast buf :start pos :end (point-max))
              (should-not (equal (plist-get (get-text-property pos 'face) :foreground)
                                 "#dddddd")))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest herdrel-fix-21-core-identity-guards-compose-bookmark-desktop-dnd ()
  "Compose, bookmark, desktop restore, and drag-and-drop refuse cross-Core mismatches."
  (let* ((herdrel--core-id "core-a")
         (sent nil)
         (opened nil)
         (uploaded nil)
         (vt-buf (generate-new-buffer "*rf-core-a-vt*"))
         (tmp-file (make-temp-file "herdrel-dnd-")))
    (unwind-protect
        (cl-letf (((symbol-function 'herdrel-ensure-connected) (lambda () t))
                  ((symbol-function 'herdrel-send-text)
                   (lambda (addr text) (push (list herdrel--core-id addr text) sent)))
                  ((symbol-function 'herdrel-open-terminal)
                   (lambda (addr &rest _) (push (list herdrel--core-id addr) opened) vt-buf))
                  ((symbol-function 'herdrel-put-local-file)
                   (lambda (addr f) (push (list herdrel--core-id addr f) uploaded)
                     (list :path "/remote/x")))
                  ((symbol-function 'pop-to-buffer) (lambda (b &rest _) b)))
          ;; 1. Compose created on Core A, then Core switches to Core B -> must refuse send.
          (herdrel-compose "t1")
          (with-current-buffer "*herdrel-compose: t1*"
            (insert "secret prompt for A")
            (let ((herdrel--core-id "core-b"))
              (should-error (herdrel-compose-send) :type 'user-error)
              (should (null sent))
              ;; Rebinding on Core B allows send explicitly.
              (herdrel-compose-change-target "t1")
              (herdrel-compose-send)
              (should (equal sent '(("core-b" "t1" "secret prompt for A"))))))

          ;; 2. Bookmark & desktop record from Core A refused on Core B, accepted on Core A.
          (with-current-buffer vt-buf
            (setq-local herdrel-vt--address "t1")
            (setq-local herdrel-vt--core-id "core-a")
            (setq-local herdrel-vt--observe-p nil)
            (let ((bm (herdrel-bookmark-make-record))
                  (dt (herdrel-desktop-save-buffer "/tmp")))
              (let ((herdrel--core-id "core-b"))
                (should-error (herdrel-bookmark-jump bm) :type 'user-error)
                (should-not (herdrel-desktop-restore-buffer nil "*vt*" dt))
                (should (null opened)))
              ;; Matching Core A succeeds.
              (herdrel-bookmark-jump bm)
              (should (equal opened '(("core-a" "t1"))))))

          ;; 3. Drag-and-drop into Core A VT buffer after switching to Core B must refuse upload.
          (with-current-buffer vt-buf
            (let ((herdrel--core-id "core-b"))
              (should-error (herdrel--handle-dropped-files (list tmp-file)) :type 'user-error)
              (should (null uploaded)))))
      (when (get-buffer "*herdrel-compose: t1*") (kill-buffer "*herdrel-compose: t1*"))
      (when (buffer-live-p vt-buf) (kill-buffer vt-buf))
      (ignore-errors (delete-file tmp-file)))))

(ert-deftest herdrel-fix-22-missed-late-normal-close-reattaches ()
  "Late normal CLOSE arriving after `missed' snapshot still reattaches live buffer."
  (let* ((fake (herdrel-rf--make-fake-conn "core-22"))
         (conn (plist-get fake :conn))
         (tr (plist-get fake :transport))
         (herdrel--conn conn)
         (herdrel--core-id "core-22")
         (herdrel--state (herdrel-state-create))
         (herdrel--buffers (make-hash-table :test 'equal))
         (reattaches nil)
         (buf (herdrel-vt--make-terminal "*rf-missed-close*" 24 80)))
    (setf (herdrel-state-channel herdrel--state) 1)
    (unwind-protect
        (cl-letf (((symbol-function 'herdrel-refresh-doc) (lambda () nil))
                  ((symbol-function 'herdrel-refresh-machines) (lambda () nil))
                  ((symbol-function 'herdrel--reattach-buffer)
                   (lambda (addr b resumed)
                     (push (list addr b resumed) reattaches)
                     (with-current-buffer b (setq herdrel-vt--channel 20)))))
          (herdrel-vt--configure-buffer buf conn "t1" 10 :on-close #'herdrel--on-vt-close)
          (puthash "t1" buf herdrel--buffers)
          (herdrel-state-apply-snapshot
           herdrel--state
           '(:seq 2 :terminals [(:address "t1" :state "live")]))

          ;; 1. `missed' arrives while old attach channel 10 is still open.
          (herdrel--on-missed herdrel--state 2)
          (accept-process-output nil 0.03)
          ;; Still attached on old channel 10 -> not prematurely torn down yet.
          (should (null reattaches))
          (should (eq (buffer-local-value 'herdrel-vt--reattach-on-close buf) conn))

          ;; 2. Old channel 10 finishes draining and receives normal empty CLOSE.
          (herdrel-transport-feed-bytes
           tr (herdrel-transport-encode-frame 10 herdrel-frame-close (unibyte-string)))
          (herdrel-vt--flush-queue buf)
          (accept-process-output nil 0.03)
          (should (= (length reattaches) 1))
          (should (eql (buffer-local-value 'herdrel-vt--channel buf) 20))

          ;; 3. Normal exit (finished) clears flag and does NOT reattach on CLOSE.
          (setq reattaches nil)
          (herdrel-vt--configure-buffer buf conn "t1" 20 :on-close #'herdrel--on-vt-close)
          (herdrel--on-missed herdrel--state 3)
          (herdrel-state-apply-snapshot
           herdrel--state
           '(:seq 4 :terminals [(:address "t1" :state "finished" :reason "exit")]))
          (herdrel-transport-feed-bytes
           tr (herdrel-transport-encode-frame 20 herdrel-frame-close (unibyte-string)))
          (herdrel-vt--flush-queue buf)
          (accept-process-output nil 0.03)
          (should (null reattaches)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest herdrel-fix-23-contrast-preserves-original-colors-across-themes ()
  "Theme switch from light to dark restores Ghostel's exact original foreground color."
  (with-temp-buffer
    (insert (propertize "light-text" 'face '(:foreground "#eeeeee")))
    ;; 1. Light theme (#ffffff): #eeeeee gets darkened to meet 4.5:1.
    (herdrel-color-apply-region-contrast (point-min) (point-max) "#111111" "#ffffff" 4.5)
    (let ((fg-light (plist-get (get-text-property (point-min) 'face) :foreground)))
      (should-not (equal fg-light "#eeeeee"))
      (should (get-text-property (point-min) 'herdrel-contrast-orig)))

    ;; 2. Switch to dark theme (#000000): original #eeeeee is restored losslessly!
    (herdrel-color-apply-region-contrast (point-min) (point-max) "#eeeeee" "#000000" 4.5)
    (should (equal (plist-get (get-text-property (point-min) 'face) :foreground) "#eeeeee"))
    (should-not (get-text-property (point-min) 'herdrel-contrast-orig))

    ;; 3. Ghostel repainting a new face invalidates stale `herdrel-contrast-orig'.
    (herdrel-color-apply-region-contrast (point-min) (point-max) "#111111" "#ffffff" 4.5)
    (put-text-property (point-min) (point-max) 'face '(:foreground "#228822"))
    (herdrel-color-apply-region-contrast (point-min) (point-max) "#eeeeee" "#000000" 4.5)
    (should (equal (plist-get (get-text-property (point-min) 'face) :foreground) "#228822"))))

(ert-deftest herdrel-fix-24-transport-chunked-large-frame-and-multi-frame ()
  "Chunked large binary frames and glued multi-frame reads decode losslessly in O(N)."
  (let* ((ch0-msgs nil)
         (stream-msgs nil)
         (tr (herdrel-transport-start
              :send-fn #'ignore
              :on-channel0 (lambda (p) (push p ch0-msgs)))))
    (herdrel-transport-set-framed tr)
    (herdrel-transport-register-channel
     tr 7 (lambda (k p) (push (cons k p) stream-msgs)))
    ;; 1. Large 256 KiB payload delivered in 8 KiB chunks.
    (let* ((big (make-string (* 256 1024) ?A))
           (wire (herdrel-transport-encode-frame 0 herdrel-frame-data big))
           (len (string-bytes wire))
           (pos 0))
      (while (< pos len)
        (let ((end (min len (+ pos 8192))))
          (herdrel-transport-feed-bytes tr (substring wire pos end))
          (setq pos end)))
      (should (= (length ch0-msgs) 1))
      (should (equal (car ch0-msgs) big))
      (should (= (herdrel-transport-rx-bytes tr) 0)))
    ;; 2. Multiple frames glued together with header split across 1-byte boundaries.
    (let* ((f1 (herdrel-transport-encode-frame 7 herdrel-frame-data (unibyte-string ?h ?i)))
           (f2 (herdrel-transport-encode-frame 7 herdrel-frame-data (unibyte-string ?o ?k)))
           (both (concat f1 f2)))
      (herdrel-transport-feed-bytes tr (substring both 0 4))
      (herdrel-transport-feed-bytes tr (substring both 4))
      (should (equal (nreverse stream-msgs)
                     (list (cons herdrel-frame-data (unibyte-string ?h ?i))
                           (cons herdrel-frame-data (unibyte-string ?o ?k)))))
      (should (= (herdrel-transport-rx-bytes tr) 0)))))

(ert-deftest herdrel-fix-25-overview-linear-grouping-and-hidden-refresh-defer ()
  "Overview preserves order in linear time and defers hidden refreshes until redisplay."
  (let* ((st (herdrel-state-create))
         (herdrel--state st)
         (herdrel--doc nil)
         (herdrel--conn nil)
         (herdrel-agents--changed (make-hash-table :test 'equal))
         (recs nil))
    (dotimes (i 100)
      (let* ((addr (format "t%03d" i))
             (rec (list :address addr :state "live" :turn 1
                        :status (list :state "working" :app "agy")
                        :labels (list :herdrel.group "Mono"))))
        (puthash addr rec (herdrel-state-terminals st))
        (push rec recs)))
    (setq recs (nreverse recs))
    (setf (herdrel-state-order st) (mapcar (lambda (r) (plist-get r :address)) recs))
    ;; Logical grouping preserves exact insertion order across 100 items.
    (let* ((model (herdrel-agents--build-groups recs 1000.0 :grouping 'group :include-all t))
           (members (plist-get (car (plist-get model :groups)) :members)))
      (should (= (length members) 100))
      (should (equal (plist-get (caar members) :address) "t000"))
      (should (equal (plist-get (car (nth 99 members)) :address) "t099")))

    ;; Hidden buffer skips automatic refresh and flushes on pre-redisplay.
    (let ((buf (get-buffer-create "*herdrel-agents*"))
          (renders 0)
          (orig-render (symbol-function 'herdrel-agents--render)))
      (unwind-protect
          (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) nil))
                    ((symbol-function 'herdrel-agents--render)
                     (lambda ()
                       (setq renders (1+ renders))
                       (funcall orig-render))))
            (with-current-buffer buf
              (herdrel-agents-mode)
              (herdrel-ui--agents-refresh)
              (should (= renders 0))
              (should herdrel-agents--dirty)
              (herdrel-agents--on-pre-redisplay nil)
              (should (= renders 1))
              (should-not herdrel-agents--dirty)))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest herdrel-agents-refresh-timer-lifetime ()
  "Cancel each refresh timer on mode reinitialization, mode change or kill."
  (let ((buf (generate-new-buffer " *herdrel-agents-timer*"))
        timers)
    (unwind-protect
        (with-current-buffer buf
          (dolist (exit '(herdrel-agents-mode fundamental-mode kill-buffer))
            (unless (derived-mode-p 'herdrel-agents-mode)
              (herdrel-agents-mode))
            (push herdrel-agents--age-timer timers)
            (should (memq (car timers) timer-list))
            (funcall exit)
            (should-not (memq (car timers) timer-list))))
      (when (buffer-live-p buf) (kill-buffer buf))
      (mapc #'cancel-timer timers))))

(ert-deftest herdrel-fix-26-per-agent-osc52-allowlist ()
  "`herdrel-vt-osc52-agents' enables `ghostel-enable-osc52' only for allowlisted agents."
  (let* ((orig-global ghostel-enable-osc52)
         (kill-ring nil)
         (herdrel-vt-osc52-agents '("codex" "claude"))
         (b-codex (herdrel-vt--make-terminal "*rf-osc52-codex*" 10 40))
         (b-shell (herdrel-vt--make-terminal "*rf-osc52-shell*" 10 40))
         (seq (unibyte-string 27 ?\] ?5 ?2 ?\; ?c ?\; ?a ?G ?V ?s ?b ?G ?8 ?= 7)))
    (unwind-protect
        (progn
          (setq ghostel-enable-osc52 nil)
          (herdrel-vt-sync-osc52 b-shell '(:foreground (:name "zsh")))
          (herdrel-vt-sync-osc52 b-codex '(:status (:app "Codex")))
          (should-not (buffer-local-value 'ghostel-enable-osc52 b-shell))
          (should (buffer-local-value 'ghostel-enable-osc52 b-codex))
          ;; Disallowed shell OSC 52 is ignored; allowed Codex OSC 52 writes kill-ring.
          (with-current-buffer b-shell
            (ghostel-write-output seq))
          (accept-process-output nil 0.05)
          (should (null kill-ring))
          (with-current-buffer b-codex
            (ghostel-write-output seq))
          (accept-process-output nil 0.05)
          (should (equal (car kill-ring) "hello"))
          ;; Transitioning away from allowlisted agent revokes OSC 52 on that buffer.
          (herdrel-vt-sync-osc52 b-codex '(:foreground (:name "bash")))
          (should-not (buffer-local-value 'ghostel-enable-osc52 b-codex)))
      (setq ghostel-enable-osc52 orig-global)
      (when (buffer-live-p b-codex) (kill-buffer b-codex))
      (when (buffer-live-p b-shell) (kill-buffer b-shell)))))

(ert-deftest herdrel-fix-27-ghostel-keyword-attach ()
  "Exercise the reported 13 by 144 attach with a real Ghostel terminal."
  (let ((fake (herdrel-rf--make-fake-conn "core-27"))
        buf replies inputs)
    (unwind-protect
        (cl-letf (((symbol-function 'herdrel-rpc-request)
                   (lambda (_conn _method _params)
                     '(:channel 42 :automatic_input t
                       :terminal (:address "t7" :rows 13 :cols 144))))
                  ((symbol-function 'herdrel-transport-send-automatic-input)
                   (lambda (_tr ch bytes) (push (cons ch bytes) replies)))
                  ((symbol-function 'herdrel-transport-send-data)
                   (lambda (_tr ch bytes) (push (cons ch bytes) inputs))))
          (setq buf (herdrel-vt-attach (plist-get fake :conn) "t7"))
          (with-current-buffer buf
            (should (equal (ghostel-terminal-size) '(144 . 13)))
            (should-not buffer-read-only)
            (herdrel-vt--apply-local-size 30 120)
            (should (equal (ghostel-terminal-size) '(120 . 30)))
            (herdrel-vt--feed-vt-chunk "\e[6n")
            (should (equal replies '((42 . "\e[1;1R"))))
            ;; Nested output processing for another buffer must not
            ;; reclassify this terminal's keystrokes as automatic replies.
            (let ((herdrel-vt--reply-buffer (get-buffer "*scratch*")))
              (ghostel-send-string "a" t))
            (should (equal inputs '((42 . "a"))))
            (herdrel-vt-detach)
            (should buffer-read-only)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest herdrel-ghostel-accept-advised-bridge ()
  "Allow transparent advice on both Ghostel bridge entry points."
  (let ((wrapper (lambda (original &rest args) (apply original args)))
        buf)
    (unwind-protect
        (progn
          (advice-add 'ghostel-make-terminal :around wrapper)
          (advice-add 'ghostel-set-size :around wrapper)
          (herdrel-vt-ensure-ghostel)
          (setq buf (herdrel-vt--make-terminal "*rf-advised*" 13 144))
          (with-current-buffer buf
            (should (equal (ghostel-terminal-size) '(144 . 13)))
            (herdrel-vt--apply-local-size 30 120)
            (should (equal (ghostel-terminal-size) '(120 . 30)))))
      (advice-remove 'ghostel-make-terminal wrapper)
      (advice-remove 'ghostel-set-size wrapper)
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest herdrel-ghostel-reject-positional-api-before-core ()
  "Reject an old bridge before Core opens a channel or starts a process."
  (cl-letf (((symbol-function 'ghostel-make-terminal)
             (lambda (_target &optional _rows _cols))))
    (should-error (herdrel-vt-ensure-ghostel) :type 'user-error))
  (cl-letf (((symbol-function 'ghostel-set-size) (lambda (_rows _cols)))
            ((symbol-function 'herdrel-ensure-connected)
             (lambda () (ert-fail "Unexpected connection")))
            ((symbol-function 'herdrel-rpc-request)
             (lambda (&rest _) (ert-fail "Unexpected RPC"))))
    (should-error (herdrel-create-terminal) :type 'user-error)
    (let ((err (should-error (herdrel-vt-attach nil "t7") :type 'user-error)))
      (should (string-match-p "Ghostel 0\\.65" (error-message-string err))))))

(provide 'herdrel-review-fixes-test)
;;; herdrel-review-fixes-test.el ends here
