;;; herdrel-p0-unit-test.el --- Pure ERT unit tests for P0.2 & P0.3 -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'herdrel-transport)
(require 'herdrel-rpc)
(require 'herdrel-state)
(require 'herdrel-vt)

;;; =====================================================================
;;; Transport tests (P0.2)
;;; =====================================================================

(ert-deftest herdrel-transport-glued-hello-and-1byte-splits ()
  "Plain `hello' reply glued to binary frames parses cleanly even 1 byte at a time."
  (let* ((ch0-msgs nil)
         (stream-items nil)
         (tr nil))
    (setq tr (herdrel-transport-start
              :send-fn #'ignore
              :on-channel0
              (lambda (raw)
                (push (decode-coding-string raw 'utf-8) ch0-msgs)
                ;; Switch to framed immediately upon receiving hello reply.
                (when (string-match-p "\"framed\":true" (car ch0-msgs))
                  (herdrel-transport-set-framed tr)))))
    (let* ((hello-line "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"framed\":true}}\n")
           (f1 (herdrel-transport-encode-frame 7 herdrel-frame-data (unibyte-string ?A ?B ?C)))
           (f2 (herdrel-transport-encode-frame 0 herdrel-frame-data "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}"))
           (f3 (herdrel-transport-encode-frame 7 herdrel-frame-size-control
                                               (concat (herdrel-transport-encode-u16-le 100)
                                                       (herdrel-transport-encode-u16-le 35)
                                                       (unibyte-string 1))))
           (wire (concat (encode-coding-string hello-line 'utf-8) f1 f2 f3)))
      ;; Feed 1 byte at a time to stress every partial boundary.
      (dotimes (i (string-bytes wire))
        (herdrel-transport-feed-bytes tr (substring wire i (1+ i))))
      (should (herdrel-transport-framed tr))
      (should (= (length ch0-msgs) 2))
      ;; Channel 7 was unclaimed when f1 and f3 arrived -> must replay from `early' in order.
      (herdrel-transport-register-channel
       tr 7 (lambda (kind payload) (push (cons kind payload) stream-items)))
      (setq stream-items (nreverse stream-items))
      (should (= (length stream-items) 2))
      (should (eql (caar stream-items) herdrel-frame-data))
      (should (equal (cdar stream-items) (unibyte-string ?A ?B ?C)))
      (should (eql (car (nth 1 stream-items)) herdrel-frame-size-control))
      (should (equal (herdrel-transport-decode-size-control (cdr (nth 1 stream-items)))
                     '(:cols 100 :rows 35 :leads t))))))

(ert-deftest herdrel-transport-reentrant-feed-and-disconnect ()
  "Reentrant `feed-bytes' inside a callback preserves FIFO order; disconnect notifies streams."
  (let* ((seen nil)
         (lost-called nil)
         (tr nil))
    (setq tr (herdrel-transport-start
              :send-fn #'ignore
              :on-channel0 #'ignore))
    (herdrel-transport-set-framed tr)
    (herdrel-transport-register-channel
     tr 3 (lambda (kind payload)
            (if (eq kind :lost)
                (setq lost-called payload)
              (push payload seen)
              (when (equal payload "first")
                (herdrel-transport-feed-bytes
                 tr (herdrel-transport-encode-frame 3 herdrel-frame-data "second"))
                (push :first-done seen)))))
    (herdrel-transport-feed-bytes
     tr (herdrel-transport-encode-frame 3 herdrel-frame-data "first"))
    (should (equal (nreverse seen) '("first" :first-done "second")))
    (herdrel-transport-close tr "eof")
    (should (equal lost-called "eof"))
    (should-not (herdrel-transport-live-p tr))))

(ert-deftest herdrel-transport-partial-frame-before-complete-looking-payload ()
  "A payload that looks like a frame still belongs to its buffered header."
  (let* (seen
         (tr (herdrel-transport-start :send-fn #'ignore
                                      :on-channel0 (lambda (data) (push data seen))))
         (inner (herdrel-transport-encode-frame 0 herdrel-frame-data "inner"))
         (outer (herdrel-transport-encode-frame 0 herdrel-frame-data inner)))
    (herdrel-transport-set-framed tr)
    (herdrel-transport-feed-bytes tr (substring outer 0 herdrel-frame-header-size))
    (herdrel-transport-feed-bytes tr inner)
    (should (equal seen (list inner)))
    (herdrel-transport-close tr)))

(ert-deftest herdrel-transport-glued-frames-before-reentrant-input ()
  "Finish the current chunk before processing input queued by its callback."
  (let (seen tr)
    (cl-flet ((frame (s) (herdrel-transport-encode-frame 0 herdrel-frame-data s)))
      (setq tr (herdrel-transport-start
                :send-fn #'ignore
                :on-channel0 (lambda (s)
                               (push s seen)
                               (when (equal s "A")
                                 (herdrel-transport-feed-bytes tr (frame "C"))
                                 (push :done seen)))))
      (herdrel-transport-set-framed tr)
      (herdrel-transport-feed-bytes tr (concat (frame "A") (frame "B")))
      (should (equal (nreverse seen) '("A" :done "B" "C")))
      (herdrel-transport-close tr))))

;;; =====================================================================
;;; RPC (`jsonrpc-connection' subclass) tests (P0.2)
;;; =====================================================================

(ert-deftest herdrel-rpc-events-buffer-visibility ()
  "Keep RPC logs hidden, bounded and accessible after disconnect."
  (let* ((name (make-temp-name "herdrel-log-"))
         (visible (format "*%s events*" name))
         (hidden (concat " " visible)))
    (dolist (herdrel-rpc-log-size '(0 512))
      (let ((conn (herdrel-rpc-make-connection :name name :send-fn #'ignore)))
        (unwind-protect
            (progn
              (dotimes (_ 2)
                (jsonrpc-notify conn 'test nil)
                (should-not (get-buffer visible))
                (should (get-buffer hidden))
                (kill-buffer hidden))
              (dotimes (_ 20) (jsonrpc-notify conn 'test nil))
              (jsonrpc-shutdown conn)
              (with-current-buffer hidden
                (should buffer-read-only)
                (should (<= (buffer-size) herdrel-rpc-log-size))
                (cl-letf (((symbol-function 'herdrel-rpc--events-buffer-name)
                           (lambda (_) hidden))
                          ((symbol-function 'pop-to-buffer) #'identity))
                  (if (zerop herdrel-rpc-log-size)
                      (should-error (herdrel-show-events) :type 'user-error)
                    (should (eq (herdrel-show-events) (current-buffer)))))))
          (when (jsonrpc-running-p conn) (jsonrpc-shutdown conn))
          (when (get-buffer hidden) (kill-buffer hidden)))))))

(ert-deftest herdrel-rpc-subclass-empty-object-and-disconnect-cleanup ()
  "Verify `jsonrpc-connection' subclass, empty `{}` params, and immediate disconnect failure."
  (let* ((sent-wire nil)
         (disconnected nil)
         (conn (herdrel-rpc-make-connection
                :name "herdrel-unit-rpc"
                :send-fn (lambda (raw) (push raw sent-wire))
                :on-disconnect (lambda (_c ev) (setq disconnected ev)))))
    ;; Subclass of `jsonrpc-connection', NOT `jsonrpc-process-connection'.
    (should (object-of-class-p conn 'jsonrpc-connection))
    (should-not (object-of-class-p conn 'jsonrpc-process-connection))
    (should (jsonrpc-running-p conn))

    ;; Send an async request with empty params -> must serialize `"params":{}` (not null).
    (let ((err-received nil))
      (herdrel-rpc-async-request
       conn 'terminal.list nil
       :timeout 30
       :error-fn (lambda (e) (setq err-received e)))
      (should (= (length sent-wire) 1))
      (let ((wire-str (decode-coding-string (car sent-wire) 'utf-8)))
        (should (string-match-p "\"params\":{}" wire-str))
        (should (string-suffix-p "\n" wire-str)))
      ;; Close transport -> pending continuation must fail immediately without waiting 30s!
      (jsonrpc-shutdown conn)
      (should-not (jsonrpc-running-p conn))
      (should (equal disconnected "shutdown"))
      (should err-received)
      (should (eql (plist-get err-received :code) -1))
      (should (= (jsonrpc-continuation-count conn) 0)))))

(ert-deftest herdrel-rpc-hello-switches-framed-and-feature-gates ()
  "Handshake switches to framed mode and exposes `hello.features' / `hello.methods'."
  (let* ((tr nil)
         (conn nil)
         (sent nil))
    (setq conn (herdrel-rpc-make-connection
                :name "herdrel-unit-hello"
                :send-fn (lambda (raw)
                           (push raw sent)
                           (let ((s (decode-coding-string raw 'utf-8)))
                             (when (string-match-p "\"method\":\"hello\"" s)
                               (herdrel-transport-feed-bytes
                                tr (concat
                                    "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{"
                                    "\"generation\":1,\"version\":\"0.9.0\",\"framed\":true,"
                                    "\"core\":{\"id\":\"c1\",\"name\":\"box\"},"
                                    "\"methods\":[\"hello\",\"terminal.list\"],"
                                    "\"features\":[\"framed\",\"automatic_input\",\"size_control\"]}}\n")))))))
    (setq tr (herdrel-rpc--transport conn))
    (let ((res (herdrel-rpc-hello conn 2)))
      (should (eq (plist-get res :framed) t))
      (should (herdrel-transport-framed tr))
      (should (herdrel-rpc-feature-p conn "size_control"))
      (should (herdrel-rpc-feature-p conn "automatic_input"))
      (should-not (herdrel-rpc-feature-p conn "nonexistent"))
      (should (herdrel-rpc-method-p conn "terminal.list")))
    (jsonrpc-shutdown conn)))

;;; =====================================================================
;;; State (`events.subscribe` independent channel NDJSON) tests (P0.2)
;;; =====================================================================

(ert-deftest herdrel-state-snapshot-order-and-incremental-create ()
  "Keep first positions, latest records, and append new terminals after resync."
  (let ((state (herdrel-state-create))
        (snapshot '(:seq 5 :terminals [(:address "t2") (:address "box/t1")
                                     (:address "t2" :title "latest")])))
    (herdrel-state-apply-snapshot state snapshot t)
    (should (equal (herdrel-state-order state) '("t2" "box/t1")))
    (should (equal (plist-get (herdrel-state-terminal state "t2") :title) "latest"))
    (herdrel-state--apply-event
     state '(:type "created" :terminal "t3" :data (:address "t3")))
    (should (equal (herdrel-state-order state) '("t2" "box/t1" "t3")))))

(ert-deftest herdrel-state-cross-frame-ndjson-and-events ()
  "NDJSON event lines survive arbitrary byte splits; all event types update snapshot."
  (let* ((st (herdrel-state-create))
         (doc-events nil)
         (missed-seqs nil)
         (lost-addrs nil)
         (restarted-addrs nil)
         (herdrel-state-doc-change-hook
          (list (lambda (_s name ver mach) (push (list name ver mach) doc-events))))
         (herdrel-state-missed-hook
          (list (lambda (_s seq) (push seq missed-seqs))))
         (herdrel-state-terminal-lost-hook
          (list (lambda (_s addr _rec) (push addr lost-addrs))))
         (herdrel-state-terminal-restarted-hook
          (list (lambda (_s addr _rec) (push addr restarted-addrs)))))
    ;; Apply initial snapshot at seq=5.
    (herdrel-state-apply-snapshot
     st '(:seq 5 :terminals [(:address "t1" :state "live" :title "" :labels nil :status nil :cols 80 :rows 24)]))
    (should (= (herdrel-state-seq st) 5))
    (should (= (length (herdrel-state-terminals-list st t)) 1))

    ;; Stale event seq=5 must be ignored.
    (let ((stale "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":5,\"type\":\"title\",\"terminal\":\"t1\",\"data\":{\"title\":\"stale\"}}}\n"))
      (herdrel-state-feed-bytes st (encode-coding-string stale 'utf-8))
      (should (equal (plist-get (herdrel-state-terminal st "t1") :title) "")))

    ;; Stream of events fed in 3-byte chunks (splitting inside UTF-8 and JSON!).
    (let* ((events
            (concat
             "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":6,\"type\":\"title\",\"terminal\":\"t1\",\"data\":{\"title\":\"中文标题\"}}}\n"
             "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":7,\"type\":\"status\",\"terminal\":\"t1\",\"data\":{\"status\":{\"state\":\"working\"},\"records\":{},\"reported\":true,\"status_ms\":1000}}}\n"
             "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":8,\"type\":\"status\",\"terminal\":\"t1\",\"data\":{\"status\":{\"state\":\"idle\"},\"records\":{},\"reported\":true}}}\n"
             "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":9,\"type\":\"turn\",\"terminal\":\"t1\",\"data\":{\"turn\":3,\"state\":\"idle\"}}}\n"
             "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":10,\"type\":\"labels\",\"terminal\":\"t1\",\"data\":{\"labels\":{\"herdr.seen\":\"5\"}}}}\n"
             "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":11,\"type\":\"labels\",\"terminal\":\"t1\",\"data\":{\"labels\":{\"herdr.seen\":\"4\"}}}}\n"
             "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":12,\"type\":\"foreground\",\"terminal\":\"t1\",\"data\":{\"pid\":99,\"name\":\"vim\",\"argv\":[\"vim\"],\"cwd\":\"/tmp\"}}}\n"
             "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":13,\"type\":\"lost\",\"terminal\":\"t1\",\"data\":{\"reason\":\"signaled\",\"exit_code\":null,\"signal\":9,\"finished_ms\":null}}}\n"
             "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":14,\"type\":\"restarted\",\"terminal\":\"t1\",\"data\":{\"address\":\"t1\",\"state\":\"live\",\"title\":\"reborn\",\"labels\":{},\"cols\":90,\"rows\":30}}}\n"
             "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":15,\"type\":\"doc\",\"data\":{\"name\":\"herdrel\",\"version\":2}}}\n"))
           (raw (encode-coding-string events 'utf-8))
           (pos 0)
           (len (string-bytes raw)))
      (while (< pos len)
        (herdrel-state-feed-bytes st (substring raw pos (min len (+ pos 3))))
        (setq pos (+ pos 3)))
      (should (= (herdrel-state-seq st) 15))
      (should (equal (plist-get (herdrel-state-terminal st "t1") :title) "reborn"))
      (should (equal lost-addrs '("t1")))
      (should (equal restarted-addrs '("t1")))
      (should (equal doc-events '(("herdrel" 2 nil))))
      ;; `herdr.seen` high-water mark captured 5 even though later event lowered to 4.
      (let ((seen-pair (herdrel-state-take-seen st)))
        (should (eql (gethash "t1" (car seen-pair)) 5))))

    ;; `missed` replaces snapshot and fires missed hook.
    (let ((missed "{\"jsonrpc\":\"2.0\",\"method\":\"missed\",\"params\":{\"seq\":40,\"terminals\":[{\"address\":\"t9\",\"state\":\"live\",\"labels\":{}}]}}\n"))
      (let ((r (herdrel-state-feed-bytes st (encode-coding-string missed 'utf-8))))
        (should (plist-get r :missed))
        (should (plist-get r :docs))
        (should (= (herdrel-state-seq st) 40))
        (should-not (herdrel-state-terminal st "t1"))
        (should (herdrel-state-terminal st "t9"))
        (should (equal missed-seqs '(40)))))))

;;; =====================================================================
;;; VT (`herdrel-vt` on `ghostel` bridged API) tests (P0.3)
;;; =====================================================================

(ert-deftest herdrel-vt-fifo-order-chunked-credit-and-auto-input ()
  "Verify FIFO SIZE_CONTROL+DATA ordering, chunked drain + batched CREDIT, and AUTOMATIC_INPUT."
  (let* ((sent-frames nil)
         (conn (herdrel-rpc-make-connection
                :name "herdrel-unit-vt"
                :send-fn (lambda (raw)
                           (let ((ch (herdrel-transport-decode-u32-le raw 0))
                                 (kind (aref raw 4))
                                 (plen (herdrel-transport-decode-u32-le raw 5)))
                             (push (list ch kind (substring raw 9 (+ 9 plen)))
                                   sent-frames)))))
         (tr (herdrel-rpc--transport conn))
         (buf (herdrel-vt--make-terminal "*herdrel-unit-vt*" 24 80))
         (sc-events nil)
         (herdrel-vt-chunk-budget 16)
         (herdrel-vt-credit-batch 32)
         (herdrel-vt-size-control-hook
          (list (lambda (_b c r l) (push (list c r l) sc-events)))))
    (herdrel-transport-set-framed tr)
    (unwind-protect
        (progn
          (herdrel-vt--configure-buffer
           buf conn "t1" 5
           :automatic-input t
           :size-control t)
          ;; Inject: DATA (40 bytes) -> SIZE_CONTROL (100x30 leads=t) -> DATA (DA1 query + text)
          (let ((chunk1 (make-string 40 ?x))
                (sc-payload (concat (herdrel-transport-encode-u16-le 100)
                                    (herdrel-transport-encode-u16-le 30)
                                    (unibyte-string 1)))
                (chunk2 "\e[cHELLO-AFTER-SC"))
            (herdrel-transport-feed-bytes
             tr (concat (herdrel-transport-encode-frame 5 herdrel-frame-data chunk1)
                        (herdrel-transport-encode-frame 5 herdrel-frame-size-control sc-payload)
                        (herdrel-transport-encode-frame 5 herdrel-frame-data chunk2)))
            ;; Drain ONE slice (budget=16): only first 16 bytes consumed, SIZE_CONTROL NOT yet applied!
            (with-current-buffer buf
              (when herdrel-vt--drain-timer
                (cancel-timer herdrel-vt--drain-timer)
                (setq herdrel-vt--drain-timer nil))
              (herdrel-vt--drain-step buf)
              (should (null sc-events))
              (should (> herdrel-vt--rx-bytes 0))
              ;; Drain remaining slices synchronously
              (herdrel-vt--flush-queue buf)
              (should (equal sc-events '((100 30 t))))
              (should (equal (ghostel-terminal-size) '(100 . 30)))
              (should (= herdrel-vt--rx-bytes 0))
              (should (= herdrel-vt--uncredited-bytes 0))
              ;; Simulate human keystroke -> must go as DATA (kind 0).
              (ghostel--send-encoded "z" "" "z")))
          ;; Inspect outbound frames sent to Core:
          (setq sent-frames (nreverse sent-frames))
          (let ((total-credited 0)
                (auto-frames nil)
                (data-frames nil))
            (dolist (f sent-frames)
              (pcase (nth 1 f)
                ((pred (eql herdrel-frame-credit))
                 (setq total-credited (+ total-credited
                                         (herdrel-transport-decode-u32-le (nth 2 f) 0))))
                ((pred (eql herdrel-frame-automatic-input))
                 (push (nth 2 f) auto-frames))
                ((pred (eql herdrel-frame-data))
                 (push (nth 2 f) data-frames))))
            ;; Total credited bytes must equal exact sum of DATA payload bytes (40 + 17 = 57).
            (should (= total-credited (+ 40 (string-bytes "\e[cHELLO-AFTER-SC"))))
            ;; DA1 query reply went via AUTOMATIC_INPUT (kind 6), NOT DATA!
            (should (= (length auto-frames) 1))
            (should (string-prefix-p "\e[?" (car auto-frames)))
            ;; Human keystroke `z` went via DATA (kind 0), NOT AUTOMATIC_INPUT!
            (should (equal data-frames '("z")))))
      (when (buffer-live-p buf) (kill-buffer buf))
      (jsonrpc-shutdown conn))))

(ert-deftest herdrel-vt-observer-strict-readonly-and-resize-order ()
  "Observer sends zero DATA/AUTOMATIC_INPUT/RESIZE/FOCUS/FACTS and applies incoming RESIZE."
  (let* ((sent-frames nil)
         (conn (herdrel-rpc-make-connection
                :name "herdrel-unit-obs"
                :send-fn (lambda (raw)
                           (push (list (herdrel-transport-decode-u32-le raw 0)
                                       (aref raw 4)
                                       (substring raw 9))
                                 sent-frames))))
         (tr (herdrel-rpc--transport conn))
         (buf (herdrel-vt--make-terminal "*herdrel-unit-obs*" 24 80 t)))
    (herdrel-transport-set-framed tr)
    (unwind-protect
        (progn
          (herdrel-vt--configure-buffer
           buf conn "t1" 9
           :observe t
           :resize-notifications t)
          ;; Incoming observer RESIZE (95x28) followed by DA1 query + output.
          (herdrel-transport-feed-bytes
           tr (concat (herdrel-transport-encode-frame
                       9 herdrel-frame-resize
                       (concat (herdrel-transport-encode-u16-le 95)
                               (herdrel-transport-encode-u16-le 28)))
                      (herdrel-transport-encode-frame 9 herdrel-frame-data "\e[cOBS-OK")))
          (herdrel-vt--flush-queue buf)
          (with-current-buffer buf
            (should (equal (ghostel-terminal-size) '(95 . 28)))
            ;; Attempt typing, resize, focus, facts -> all must be silently blocked!
            (ghostel--send-encoded "a" "" "a")
            (herdrel-vt-request-resize buf nil 120 40 t)
            (herdrel-vt-sync-focus buf)
            (herdrel-vt-send-facts buf 120 40 t))
          ;; Only CREDIT frames may have been sent (no DATA, AUTOMATIC_INPUT, RESIZE, FOCUS, FACTS).
          (dolist (f sent-frames)
            (should (eql (nth 1 f) herdrel-frame-credit))))
      (when (buffer-live-p buf) (kill-buffer buf))
      (jsonrpc-shutdown conn))))

(ert-deftest herdrel-vt-multi-window-leader-and-zero-size-guard ()
  "Single leader-window rule prevents resize ping-pong and blocks invalid zero sizes."
  (let* ((sent-resizes nil)
         (conn (herdrel-rpc-make-connection
                :name "herdrel-unit-win"
                :send-fn (lambda (raw)
                           (when (eql (aref raw 4) herdrel-frame-resize)
                             (push (herdrel-transport-decode-resize (substring raw 9))
                                   sent-resizes)))))
         (tr (herdrel-rpc--transport conn))
         (buf (herdrel-vt--make-terminal "*herdrel-unit-win*" 24 80))
         (herdrel-vt-resize-debounce 0))
    (herdrel-transport-set-framed tr)
    (unwind-protect
        (progn
          (herdrel-vt--configure-buffer buf conn "t1" 4)
          (let ((w1 (selected-window))
                (w2 nil))
            (set-window-buffer w1 buf)
            (setq w2 (split-window-right))
            (set-window-buffer w2 buf)
            (select-window w1)
            (unwind-protect
                (progn
                  ;; Leader is selected window w1.
                  (should (eq (herdrel-vt-pick-leader-window buf) w1))
                  ;; Zero / negative sizes rejected.
                  (herdrel-vt-request-resize buf w1 0 24 t)
                  (herdrel-vt-request-resize buf w1 80 0 t)
                  (should (null sent-resizes))
                  ;; Non-leader window w2 requesting resize is ignored!
                  (herdrel-vt-request-resize buf w2 50 24 t)
                  (should (null sent-resizes))
                  ;; Leader window w1 requesting resize succeeds once (deduped on repeat).
                  (herdrel-vt-request-resize buf w1 90 30 t)
                  (herdrel-vt-request-resize buf w1 90 30 t)
                  (should (equal sent-resizes '((90 . 30)))))
              (when (window-live-p w2) (delete-window w2)))))
      (when (buffer-live-p buf) (kill-buffer buf))
      (jsonrpc-shutdown conn))))

(ert-deftest herdrel-vt-facts-and-cwd-sync ()
  "FACTS collects display fields cleanly; local CWD sync updates `default-directory'."
  (let ((facts (herdrel-vt-collect-facts (selected-frame) 100 30)))
    (should (equal (plist-get facts :size) '(:cols 100 :rows 30)))
    ;; In batch/TTY mode `display-graphic-p` is nil -> `:cell` must be omitted.
    (unless (display-graphic-p (selected-frame))
      (should-not (plist-member facts :cell))))
  (let ((buf (generate-new-buffer "*herdrel-cwd-test*")))
    (unwind-protect
        (progn
          (herdrel-vt-sync-cwd buf "/tmp" nil)
          (with-current-buffer buf
            (should (equal default-directory "/tmp/")))
          ;; Remote terminal must not blindly overwrite `default-directory'.
          (herdrel-vt-sync-cwd buf "/usr" t)
          (with-current-buffer buf
            (should (equal default-directory "/tmp/"))))
      (kill-buffer buf))))

(ert-deftest herdrel-vt-size-control-dual-viewer-mode2048-and-loss ()
  "End-to-end dual-viewer `size_control: true` handoff, `FACTS.size`, mode-2048 suppression, and `size_control_lost'."
  (let* ((leader-id nil)
         (cur-cols 100)
         (cur-rows 30)
         (viewers nil) ; alist of (ID CONN TR CH)
         (viewer-sent-kinds (make-hash-table :test 'eq))
         (v2-auto-replies nil)
         (v2-close-reasons nil)
         (herdrel-vt-resize-debounce 0)
         (herdrel-vt-close-hook
          (list (lambda (_b r) (push r v2-close-reasons)))))
    (cl-labels
        ((broadcast-sc ()
           (dolist (v viewers)
             (pcase-let ((`(,vid ,_c ,vtr ,vch) v))
               (let ((payload (concat (herdrel-transport-encode-u16-le cur-cols)
                                      (herdrel-transport-encode-u16-le cur-rows)
                                      (unibyte-string (if (eq vid leader-id) 1 0)))))
                 (herdrel-transport-feed-bytes
                  vtr (herdrel-transport-encode-frame vch herdrel-frame-size-control payload))))))
         (make-sim-conn (vid)
           (let ((conn nil) (tr nil) (next-ch (if (eq vid 'app) 10 20)))
             (setq conn
                   (herdrel-rpc-make-connection
                    :name (format "herdrel-sc-%s" vid)
                    :send-fn
                    (lambda (raw)
                      (if (not (herdrel-transport-framed tr))
                          ;; Plain hello -> advertise size_control + automatic_input.
                          (let* ((req (json-parse-string (decode-coding-string raw 'utf-8)
                                                         :object-type 'plist))
                                 (id (plist-get req :id))
                                 (reply (json-serialize
                                         (list :jsonrpc "2.0" :id id
                                               :result (list :generation 1 :version "0.1.24-dev"
                                                             :framed t
                                                             :core '(:id "c" :name "box")
                                                             :methods ["hello" "terminal.attach"]
                                                             :features ["framed" "automatic_input" "size_control"]))
                                         :false-object :json-false :null-object nil)))
                            (herdrel-transport-feed-bytes tr (concat (encode-coding-string reply 'utf-8) "\n")))
                        ;; Framed message from viewer.
                        (let* ((ch (herdrel-transport-decode-u32-le raw 0))
                               (kind (aref raw 4))
                               (plen (herdrel-transport-decode-u32-le raw 5))
                               (payload (substring raw 9 (+ 9 plen))))
                          (push kind (gethash vid viewer-sent-kinds))
                          (cond
                           ((and (= ch 0) (= kind herdrel-frame-data))
                            (let* ((req (json-parse-string (decode-coding-string payload 'utf-8)
                                                           :object-type 'plist
                                                           :null-object nil :false-object :json-false))
                                   (id (plist-get req :id))
                                   (params (plist-get req :params))
                                   (resumed (eq (plist-get params :resumed) t)))
                              (unless resumed
                                (setq leader-id vid
                                      cur-cols (plist-get params :cols)
                                      cur-rows (plist-get params :rows)))
                              (push (list vid conn tr next-ch) viewers)
                              ;; Send attach reply on ch 0, then immediate SIZE_CONTROL on stream ch.
                              (let ((reply (encode-coding-string
                                            (json-serialize
                                             (list :jsonrpc "2.0" :id id
                                                   :result (list :channel next-ch
                                                                 :size_control t
                                                                 :automatic_input t
                                                                 :resize_notifications :json-false
                                                                 :terminal (list :address "t1" :cols cur-cols :rows cur-rows)))
                                             :false-object :json-false :null-object nil)
                                            'utf-8)))
                                (herdrel-transport-feed-bytes
                                 tr (herdrel-transport-encode-frame 0 herdrel-frame-data reply))
                                (broadcast-sc))))
                           ((= kind herdrel-frame-resize)
                            (let ((sz (herdrel-transport-decode-resize payload)))
                              (setq leader-id vid
                                    cur-cols (car sz)
                                    cur-rows (cdr sz))
                              (broadcast-sc)))
                           ((= kind herdrel-frame-automatic-input)
                            (when (eq vid 'emacs)
                              (push payload v2-auto-replies)))))))))
             (setq tr (herdrel-rpc--transport conn))
             (herdrel-rpc-hello conn 2)
             conn)))
      (let* ((conn-app (make-sim-conn 'app))
             (conn-emacs (make-sim-conn 'emacs))
             (buf-app nil)
             (buf-emacs nil))
        (unwind-protect
            (progn
              ;; 1. App attaches actively at 100x30 -> leads.
              (setq buf-app (herdrel-vt-attach conn-app "t1" :cols 100 :rows 30))
              (herdrel-vt--flush-queue buf-app)
              (with-current-buffer buf-app
                (should herdrel-vt--size-control-p)
                (should herdrel-vt--leads-p)
                (should (equal (ghostel-terminal-size) '(100 . 30))))

              ;; 2. Emacs attaches passively (`:resumed t`) at 80x24 -> follows 100x30, does NOT steal!
              (setq buf-emacs (herdrel-vt-attach conn-emacs "t1" :cols 80 :rows 24 :resumed t))
              (herdrel-vt--flush-queue buf-emacs)
              (herdrel-vt--flush-queue buf-app)
              (with-current-buffer buf-emacs
                (should herdrel-vt--size-control-p)
                (should-not herdrel-vt--leads-p)
                (should (equal (ghostel-terminal-size) '(100 . 30))))
              (with-current-buffer buf-app
                (should herdrel-vt--leads-p))

              ;; 3. Emacs passive resize request while not leading sends FACTS (kind 5), NOT RESIZE (kind 3)!
              (puthash 'emacs nil viewer-sent-kinds)
              (set-window-buffer (selected-window) buf-emacs)
              (herdrel-vt-request-resize buf-emacs (selected-window) 90 28 t)
              (should (memq herdrel-frame-facts (gethash 'emacs viewer-sent-kinds)))
              (should-not (memq herdrel-frame-resize (gethash 'emacs viewer-sent-kinds)))
              (should (eq leader-id 'app))

              ;; 4. Mode 2048 (`\e[?2048h`) local reply suppressed under `size_control: true`,
              ;;    while DA1 (`\e[c`) still goes through `AUTOMATIC_INPUT` (kind 6)!
              (let ((tr-e (herdrel-rpc--transport conn-emacs)))
                (herdrel-transport-feed-bytes
                 tr-e (herdrel-transport-encode-frame 20 herdrel-frame-data "\e[?2048h\e[c"))
                (herdrel-vt--flush-queue buf-emacs)
                (should (= (length v2-auto-replies) 1))
                (should (string-prefix-p "\e[?" (car v2-auto-replies)))
                (should-not (cl-some (lambda (r) (string-prefix-p "\e[48;" r)) v2-auto-replies)))

              ;; 5. Emacs explicitly claims control -> RESIZE sent, Core hands leadership to Emacs!
              (herdrel-transport-send-resize (herdrel-rpc--transport conn-emacs) 20 90 28)
              (herdrel-vt--flush-queue buf-emacs)
              (herdrel-vt--flush-queue buf-app)
              (with-current-buffer buf-emacs
                (should herdrel-vt--leads-p)
                (should (equal (ghostel-terminal-size) '(90 . 28))))
              (with-current-buffer buf-app
                (should-not herdrel-vt--leads-p)
                (should (equal (ghostel-terminal-size) '(90 . 28))))

              ;; 6. Relay loss closes stream with `size_control_lost`.
              (herdrel-transport-feed-bytes
               (herdrel-rpc--transport conn-emacs)
               (herdrel-transport-encode-frame 20 herdrel-frame-close "{\"reason\":\"size_control_lost\"}"))
              (herdrel-vt--flush-queue buf-emacs)
              (should (equal (plist-get (car v2-close-reasons) :reason) "size_control_lost")))
          (when (buffer-live-p buf-emacs) (kill-buffer buf-emacs))
          (when (buffer-live-p buf-app) (kill-buffer buf-app))
          (jsonrpc-shutdown conn-emacs)
          (jsonrpc-shutdown conn-app))))))

(provide 'herdrel-p0-unit-test)
;;; herdrel-p0-unit-test.el ends here
