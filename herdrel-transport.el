;;; herdrel-transport.el --- Framed binary transport over `hc connect' -*- lexical-binding: t; -*-

;; Copyright (C) 2026
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Manages a single long-lived asynchronous `hc connect' pipe connection.
;; Handles:
;; - plain JSON-RPC line mode -> framed binary mode switching on `hello'
;; - incremental 9-byte header + payload frame parsing across arbitrary chunks
;; - channel 0 JSON-RPC routing and non-zero stream channel routing
;; - `early' frame buffering for frames arriving before a channel is claimed
;; - reentrancy-safe process filter and disconnect notification

;;; Code:

(require 'cl-lib)

(defgroup herdrel nil
  "Emacs frontend for Herdr Core."
  :group 'terminals
  :prefix "herdrel-")

(defcustom herdrel-hc-executable nil
  "Path to the `hc' executable, or nil to discover it automatically."
  :type '(choice (const :tag "Auto-detect" nil)
                 (file :tag "Executable path"))
  :group 'herdrel)

;;; Frame kinds (Herdr Core framed protocol)

(defconst herdrel-frame-data 0 "Channel 0 JSON-RPC message, or stream bytes.")
(defconst herdrel-frame-credit 1 "Little-endian u32 bytes consumed by receiver.")
(defconst herdrel-frame-close 2 "Channel ended; from Core, JSON reason.")
(defconst herdrel-frame-resize 3 "Little-endian u16 cols and u16 rows.")
(defconst herdrel-frame-focus 4 "Single byte: 1 gained focus, 0 lost focus.")
(defconst herdrel-frame-facts 5 "JSON Display facts (optionally with size).")
(defconst herdrel-frame-automatic-input 6 "Terminal-generated reply bytes.")
(defconst herdrel-frame-size-control 7 "Little-endian u16 cols, u16 rows, u8 flags.")

(defconst herdrel-frame-header-size 9
  "Byte length of a framed header: channel(4) + kind(1) + len(4).")

(defconst herdrel-frame-max-payload (* 16 1024 1024)
  "Maximum framed payload length specified by Herdr Core (16 MiB).")

;;; Binary little-endian helpers

(defun herdrel-transport-encode-u32-le (n)
  "Encode unsigned 32-bit integer N as a 4-byte little-endian unibyte string."
  (unibyte-string (logand n #xff)
                  (logand (ash n -8) #xff)
                  (logand (ash n -16) #xff)
                  (logand (ash n -24) #xff)))

(defun herdrel-transport-encode-u16-le (n)
  "Encode unsigned 16-bit integer N as a 2-byte little-endian unibyte string."
  (unibyte-string (logand n #xff)
                  (logand (ash n -8) #xff)))

(defun herdrel-transport-decode-u32-le (bytes offset)
  "Decode a 4-byte little-endian unsigned integer from BYTES at OFFSET."
  (logior (aref bytes offset)
          (ash (aref bytes (1+ offset)) 8)
          (ash (aref bytes (+ offset 2)) 16)
          (ash (aref bytes (+ offset 3)) 24)))

(defun herdrel-transport-decode-u16-le (bytes offset)
  "Decode a 2-byte little-endian unsigned integer from BYTES at OFFSET."
  (logior (aref bytes offset)
          (ash (aref bytes (1+ offset)) 8)))

(defun herdrel-transport--as-unibyte (bytes)
  "Return BYTES as a unibyte string, UTF-8 encoding multibyte strings."
  (if (multibyte-string-p bytes)
      (encode-coding-string bytes 'utf-8)
    bytes))

(defun herdrel-transport-encode-frame (channel kind payload)
  "Encode CHANNEL, KIND, and unibyte PAYLOAD into a single Core frame."
  (let* ((raw (herdrel-transport--as-unibyte payload))
         (len (string-bytes raw)))
    (when (> len herdrel-frame-max-payload)
      (error "Herdrel: frame payload %d exceeds 16 MiB limit" len))
    (concat (herdrel-transport-encode-u32-le channel)
            (unibyte-string kind)
            (herdrel-transport-encode-u32-le len)
            raw)))

(defun herdrel-transport-decode-resize (payload)
  "Decode a RESIZE frame PAYLOAD into (COLS . ROWS), or nil if malformed."
  (when (= (string-bytes payload) 4)
    (cons (herdrel-transport-decode-u16-le payload 0)
          (herdrel-transport-decode-u16-le payload 2))))

(defun herdrel-transport-decode-size-control (payload)
  "Decode a SIZE_CONTROL frame PAYLOAD into plist (:cols :rows :leads), or nil."
  (when (= (string-bytes payload) 5)
    (list :cols (herdrel-transport-decode-u16-le payload 0)
          :rows (herdrel-transport-decode-u16-le payload 2)
          :leads (/= (logand (aref payload 4) 1) 0))))

;;; Executable discovery

(defun herdrel-transport-find-hc ()
  "Resolve path to the `hc' binary, or signal an error if not found."
  (or (and herdrel-hc-executable
           (file-executable-p herdrel-hc-executable)
           herdrel-hc-executable)
      (executable-find "hc")
      (let ((local-bin (expand-file-name "~/.local/bin/hc")))
        (and (file-executable-p local-bin) local-bin))
      (error "Herdrel: cannot locate `hc' binary; customize `herdrel-hc-executable'")))

;;; Transport state object

(cl-defstruct (herdrel-transport
               (:constructor herdrel-transport--create)
               (:copier nil))
  (process nil :documentation "Underlying `hc connect' pipe process.")
  (stderr-buffer nil :documentation "Hidden buffer capturing `hc connect' stderr.")
  (framed nil :documentation "Non-nil once switched from plain mode to framed mode.")
  (closed nil :documentation "Non-nil once transport has disconnected or been closed.")
  (rx-chunks nil :documentation "Reversed list of unparsed unibyte chunks.")
  (rx-bytes 0 :documentation "Total unparsed unibyte bytes queued in `rx-chunks'.")
  (rx-need nil :documentation "Cached byte length of next framed message, or nil.")
  (rx-has-nl nil :documentation "Non-nil when plain-mode `rx-chunks' contains LF.")
  (pending-chunks nil :documentation "Queued chunks received during reentrant filter calls.")
  (pending-tail nil :documentation "Tail cons cell of `pending-chunks' for O(1) enqueue.")
  (in-filter nil :documentation "Non-nil while processing incoming bytes.")
  (on-channel0 nil :documentation "Callback (fn UNIBYTE-JSON) for channel 0 / plain messages.")
  (on-disconnect nil :documentation "Callback (fn TRANSPORT EVENT) when transport closes.")
  (channels (make-hash-table :test 'eql)
            :documentation "Map channel u32 -> handler (fn KIND PAYLOAD).")
  (early (make-hash-table :test 'eql)
         :documentation "Map unclaimed channel u32 -> reversed list of (KIND . PAYLOAD).")
  (send-fn nil :documentation "Optional override (fn UNIBYTE-BYTES) for unit testing."))

(defun herdrel-transport-live-p (transport)
  "Return non-nil if TRANSPORT is open and able to send."
  (and (herdrel-transport-p transport)
       (not (herdrel-transport-closed transport))
       (or (herdrel-transport-send-fn transport)
           (and (herdrel-transport-process transport)
                (process-live-p (herdrel-transport-process transport))))))

;;; Sending primitives

(defun herdrel-transport-send-raw (transport bytes)
  "Send raw unibyte BYTES over TRANSPORT."
  (unless (herdrel-transport-live-p transport)
    (error "Herdrel: transport is closed"))
  (let ((raw (herdrel-transport--as-unibyte bytes)))
    (if-let* ((fn (herdrel-transport-send-fn transport)))
        (funcall fn raw)
      (process-send-string (herdrel-transport-process transport) raw))))

(defun herdrel-transport-send-plain-line (transport json-utf8)
  "Send JSON-UTF8 as a newline-delimited JSON-RPC message over TRANSPORT."
  (herdrel-transport-send-raw
   transport
   (concat (herdrel-transport--as-unibyte json-utf8) "\n")))

(defun herdrel-transport-send-frame (transport channel kind payload)
  "Send a single framed message over TRANSPORT on CHANNEL with KIND and PAYLOAD."
  (herdrel-transport-send-raw
   transport
   (herdrel-transport-encode-frame channel kind payload)))

(defun herdrel-transport-send-data (transport channel bytes)
  "Send DATA (kind 0) BYTES over TRANSPORT on CHANNEL."
  (when (> (string-bytes bytes) 0)
    (herdrel-transport-send-frame transport channel herdrel-frame-data bytes)))

(defun herdrel-transport-send-automatic-input (transport channel bytes)
  "Send AUTOMATIC_INPUT (kind 6) BYTES over TRANSPORT on CHANNEL."
  (when (> (string-bytes bytes) 0)
    (herdrel-transport-send-frame transport channel herdrel-frame-automatic-input bytes)))

(defun herdrel-transport-send-credit (transport channel nbytes)
  "Send CREDIT (kind 1) over TRANSPORT returning NBYTES consumed on CHANNEL."
  (when (> nbytes 0)
    (herdrel-transport-send-frame
     transport channel herdrel-frame-credit
     (herdrel-transport-encode-u32-le nbytes))))

(defun herdrel-transport-send-resize (transport channel cols rows)
  "Send RESIZE (kind 3) over TRANSPORT with COLS and ROWS on CHANNEL."
  (when (and (> cols 0) (> rows 0))
    (herdrel-transport-send-frame
     transport channel herdrel-frame-resize
     (concat (herdrel-transport-encode-u16-le cols)
             (herdrel-transport-encode-u16-le rows)))))

(defun herdrel-transport-send-focus (transport channel focused)
  "Send FOCUS (kind 4) over TRANSPORT on CHANNEL (FOCUSED non-nil -> 1, nil -> 0)."
  (herdrel-transport-send-frame
   transport channel herdrel-frame-focus
   (unibyte-string (if focused 1 0))))

(defun herdrel-transport-send-facts (transport channel display-plist)
  "Send FACTS (kind 5) over TRANSPORT with JSON-encoded DISPLAY-PLIST on CHANNEL."
  (let ((json (encode-coding-string
               (json-serialize display-plist :null-object nil :false-object :json-false)
               'utf-8)))
    (herdrel-transport-send-frame transport channel herdrel-frame-facts json)))

(defun herdrel-transport-send-close (transport channel)
  "Detach from CHANNEL on TRANSPORT by sending an empty CLOSE (kind 2) frame.
Installs a discard placeholder until Core acknowledges with CLOSE so
in-flight frames on the wire never accumulate in the `early' table."
  (remhash channel (herdrel-transport-early transport))
  (if (herdrel-transport-live-p transport)
      (progn
        ;; Discard any late frames on CHANNEL until Core sends CLOSE
        ;; (at which point `herdrel-transport--dispatch-stream' removes it).
        (puthash channel #'ignore (herdrel-transport-channels transport))
        (herdrel-transport-send-frame transport channel herdrel-frame-close (unibyte-string)))
    (remhash channel (herdrel-transport-channels transport))))

;;; Channel registration & early-frame replay

(defun herdrel-transport-register-channel (transport channel handler)
  "Register HANDLER (fn KIND PAYLOAD) for non-zero CHANNEL.
Any frames that arrived before registration are replayed in order.
If the stream already received CLOSE or TRANSPORT is already closed,
the corresponding event is delivered cleanly."
  (let ((early (nreverse (gethash channel (herdrel-transport-early transport))))
        (closed-seen nil))
    (remhash channel (herdrel-transport-early transport))
    (puthash channel handler (herdrel-transport-channels transport))
    (dolist (item early)
      (let ((kind (car item))
            (payload (cdr item)))
        (when (eql kind herdrel-frame-close)
          (setq closed-seen t))
        (funcall handler kind payload)))
    (cond
     (closed-seen
      (remhash channel (herdrel-transport-channels transport)))
     ((herdrel-transport-closed transport)
      (remhash channel (herdrel-transport-channels transport))
      (funcall handler :lost nil)))))

(defun herdrel-transport-unregister-channel (transport channel)
  "Remove handler and early frames for CHANNEL on TRANSPORT without CLOSE."
  (remhash channel (herdrel-transport-channels transport))
  (remhash channel (herdrel-transport-early transport)))

;;; Mode transition & incremental parser

(defun herdrel-transport--rx-push (transport chunk)
  "Append unibyte CHUNK to TRANSPORT's RX accumulator in O(1)."
  (let ((len (string-bytes chunk)))
    (when (> len 0)
      (push chunk (herdrel-transport-rx-chunks transport))
      (setf (herdrel-transport-rx-bytes transport)
            (+ (herdrel-transport-rx-bytes transport) len))
      (when (and (not (herdrel-transport-framed transport))
                 (not (herdrel-transport-rx-has-nl transport))
                 (cl-position ?\n chunk))
        (setf (herdrel-transport-rx-has-nl transport) t)))))

(defun herdrel-transport--rx-flatten (transport)
  "Return TRANSPORT's accumulated RX chunks as a single unibyte string."
  (let ((chunks (herdrel-transport-rx-chunks transport)))
    (cond
     ((null chunks) (unibyte-string))
     ((null (cdr chunks)) (car chunks))
     (t
      (let ((flat (apply #'concat (nreverse chunks))))
        (setf (herdrel-transport-rx-chunks transport) (list flat))
        flat)))))

(defun herdrel-transport--rx-set (transport buf offset &optional need)
  "Replace TRANSPORT's RX accumulator with BUF from OFFSET and cached NEED."
  (let ((rem (- (string-bytes buf) offset)))
    (if (> rem 0)
        (let ((tail (if (= offset 0) buf (substring buf offset))))
          (setf (herdrel-transport-rx-chunks transport) (list tail)
                (herdrel-transport-rx-bytes transport) rem
                (herdrel-transport-rx-has-nl transport)
                (and (not (herdrel-transport-framed transport))
                     (not (null (cl-position ?\n tail))))))
      (setf (herdrel-transport-rx-chunks transport) nil
            (herdrel-transport-rx-bytes transport) 0
            (herdrel-transport-rx-has-nl transport) nil))
    (setf (herdrel-transport-rx-need transport) need)))

(defun herdrel-transport-set-framed (transport)
  "Switch TRANSPORT from plain line mode to binary framed mode.
Any already-buffered bytes remaining after the plain `hello' reply
are parsed immediately as binary frames."
  (unless (herdrel-transport-framed transport)
    (setf (herdrel-transport-framed transport) t
          (herdrel-transport-rx-need transport) nil
          (herdrel-transport-rx-has-nl transport) nil)
    ;; If called outside an active drain loop, drain any glued framed bytes now.
    (when (and (not (herdrel-transport-in-filter transport))
               (> (herdrel-transport-rx-bytes transport) 0))
      (herdrel-transport-feed-bytes transport (unibyte-string)))))

(defun herdrel-transport--dispatch-stream (transport channel kind payload)
  "Deliver stream frame (CHANNEL KIND PAYLOAD) on TRANSPORT to handler or `early'."
  (if-let* ((handler (gethash channel (herdrel-transport-channels transport))))
      (progn
        (when (eql kind herdrel-frame-close)
          (remhash channel (herdrel-transport-channels transport)))
        (funcall handler kind payload))
    ;; Unclaimed channel: buffer in arrival order (stored reversed for O(1) push).
    (push (cons kind payload)
          (gethash channel (herdrel-transport-early transport)))))

(defsubst herdrel-transport--dispatch (transport channel kind payload)
  "Route TRANSPORT's frame on CHANNEL according to KIND and deliver PAYLOAD."
  (if (zerop channel)
      (when (and (= kind herdrel-frame-data)
                 (herdrel-transport-on-channel0 transport))
        (funcall (herdrel-transport-on-channel0 transport) payload))
    (herdrel-transport--dispatch-stream transport channel kind payload)))

(defun herdrel-transport--drain-framed (transport)
  "Parse all complete binary frames from TRANSPORT's RX accumulator."
  (let ((avail (herdrel-transport-rx-bytes transport))
        (need (herdrel-transport-rx-need transport)))
    (when (>= avail herdrel-frame-header-size)
      (unless need
        ;; Flatten once to decode the 9-byte header and cache expected frame size.
        (let* ((buf (herdrel-transport--rx-flatten transport))
               (plen (herdrel-transport-decode-u32-le buf 5)))
          (when (> plen herdrel-frame-max-payload)
            (herdrel-transport-close transport (format "frame too large: %d" plen))
            (error "Herdrel: received frame payload %d > 16 MiB" plen))
          (setq need (+ herdrel-frame-header-size plen))
          (setf (herdrel-transport-rx-need transport) need)))
      (when (>= avail need)
        (let* ((buf (herdrel-transport--rx-flatten transport))
               (total (string-bytes buf))
               (offset 0)
               (next-need nil)
               (done nil))
          (unwind-protect
              (while (and (not done)
                          (not (herdrel-transport-closed transport))
                          (>= (- total offset) herdrel-frame-header-size))
                (let* ((channel (herdrel-transport-decode-u32-le buf offset))
                       (kind (aref buf (+ offset 4)))
                       (plen (herdrel-transport-decode-u32-le buf (+ offset 5)))
                       (frame-need (+ herdrel-frame-header-size plen)))
                  (when (> plen herdrel-frame-max-payload)
                    (herdrel-transport-close transport (format "frame too large: %d" plen))
                    (error "Herdrel: received frame payload %d > 16 MiB" plen))
                  (if (< (- total offset) frame-need)
                      (setq next-need frame-need
                            done t)
                    (let ((payload (substring buf
                                              (+ offset herdrel-frame-header-size)
                                              (+ offset frame-need))))
                      (setq offset (+ offset frame-need))
                      (herdrel-transport--dispatch transport channel kind payload)))))
            (herdrel-transport--rx-set transport buf offset next-need)))))))

(defun herdrel-transport--drain (transport)
  "Parse all complete plain lines or binary frames from TRANSPORT."
  (let ((continue t))
    (while (and continue (not (herdrel-transport-closed transport)))
      (setq continue nil)
      (if (herdrel-transport-framed transport)
          (herdrel-transport--drain-framed transport)
        ;; Plain mode: one JSON-RPC message per line ending in LF.
        (when (herdrel-transport-rx-has-nl transport)
          (let* ((buf (herdrel-transport--rx-flatten transport))
                 (nl (cl-position ?\n buf)))
            (when nl
              (let ((line (substring buf 0 nl)))
                ;; Strip optional trailing CR.
                (when (and (> (string-bytes line) 0)
                           (= (aref line (1- (string-bytes line))) ?\r))
                  (setq line (substring line 0 (1- (string-bytes line)))))
                (herdrel-transport--rx-set transport buf (1+ nl))
                (when (and (> (string-bytes line) 0)
                           (herdrel-transport-on-channel0 transport))
                  ;; Note: on-channel0 for `hello' may synchronously call
                  ;; `herdrel-transport-set-framed', so the next loop iteration
                  ;; immediately parses glued binary frames!
                  (funcall (herdrel-transport-on-channel0 transport) line))
                (setq continue (> (herdrel-transport-rx-bytes transport) 0))))))))))

(defsubst herdrel-transport--direct-frame-p (transport chunk)
  "Return non-nil if TRANSPORT can dispatch CHUNK as one complete frame."
  (let ((size (- (length chunk) herdrel-frame-header-size)))
    (and (herdrel-transport-framed transport)
         (zerop (herdrel-transport-rx-bytes transport))
         (not (herdrel-transport-closed transport))
         (<= 0 size herdrel-frame-max-payload)
         (= size (herdrel-transport-decode-u32-le chunk 5)))))

(defun herdrel-transport-feed-bytes (transport chunk)
  "Feed raw unibyte CHUNK into TRANSPORT safely (reentrancy-guarded)."
  (let* ((raw (herdrel-transport--as-unibyte chunk))
         (cell (list raw)))
    (if (herdrel-transport-pending-tail transport)
        (setcdr (herdrel-transport-pending-tail transport) cell)
      (setf (herdrel-transport-pending-chunks transport) cell))
    (setf (herdrel-transport-pending-tail transport) cell)
    (unless (herdrel-transport-in-filter transport)
      (setf (herdrel-transport-in-filter transport) t)
      (unwind-protect
          (while (herdrel-transport-pending-chunks transport)
            (let ((next (pop (herdrel-transport-pending-chunks transport))))
              (unless (herdrel-transport-pending-chunks transport)
                (setf (herdrel-transport-pending-tail transport) nil))
              ;; Only the FIFO head can bypass accumulation.
              (if (herdrel-transport--direct-frame-p transport next)
                  (herdrel-transport--dispatch
                   transport (herdrel-transport-decode-u32-le next 0)
                   (aref next 4) (substring next herdrel-frame-header-size))
                (herdrel-transport--rx-push transport next)
                (herdrel-transport--drain transport))))
        (setf (herdrel-transport-in-filter transport) nil)))))

;;; Lifecycle: start & disconnect

(defun herdrel-transport--handle-disconnect (transport event)
  "Mark TRANSPORT closed with EVENT and notify all listeners once."
  (unless (herdrel-transport-closed transport)
    (setf (herdrel-transport-closed transport) t)
    ;; Notify all active stream handlers that the core connection was lost.
    (let (handlers)
      (maphash (lambda (_ch fn) (push fn handlers))
               (herdrel-transport-channels transport))
      (clrhash (herdrel-transport-channels transport))
      (clrhash (herdrel-transport-early transport))
      (dolist (fn handlers)
        (condition-case err
            (funcall fn :lost event)
          (error
           (message "herdrel: stream disconnect handler error: %S" err)))))
    (when-let* ((cb (herdrel-transport-on-disconnect transport)))
      (condition-case err
          (funcall cb transport event)
        (error
         (message "herdrel: disconnect callback error: %S" err))))))

(defun herdrel-transport-stderr-string (transport)
  "Return captured stderr output from TRANSPORT's `hc connect' process."
  (let ((buf (herdrel-transport-stderr-buffer transport)))
    (if (buffer-live-p buf)
        (with-current-buffer buf
          (string-trim (buffer-string)))
      "")))

(cl-defun herdrel-transport-start (&key command on-channel0 on-disconnect send-fn name)
  "Start a new `herdrel-transport' connected to `hc connect'.
COMMAND overrides the default `(list (herdrel-transport-find-hc) \"connect\")'.
NAME overrides the subprocess name (default \"herdrel-core\").
ON-CHANNEL0 receives unibyte JSON payloads from plain mode or channel 0.
ON-DISCONNECT is called with (TRANSPORT EVENT) on process exit.
When SEND-FN is non-nil, no subprocess is spawned (used for unit tests)."
  (let* ((proc-name (or name "herdrel-core"))
         (stderr-buf (unless send-fn
                       (generate-new-buffer (format " *%s stderr*" proc-name))))
         (transport (herdrel-transport--create
                     :stderr-buffer stderr-buf
                     :on-channel0 on-channel0
                     :on-disconnect on-disconnect
                     :send-fn send-fn)))
    (unless send-fn
      (let* ((cmd (or command (list (herdrel-transport-find-hc) "connect")))
             (proc (make-process
                    :name proc-name
                    :command cmd
                    :connection-type 'pipe
                    :coding 'binary
                    :noquery t
                    :stderr stderr-buf
                    :filter (lambda (_p chunk)
                              (herdrel-transport-feed-bytes transport chunk))
                    :sentinel (lambda (p event)
                                (unless (process-live-p p)
                                  (herdrel-transport--handle-disconnect
                                   transport (string-trim event)))))))
        (setf (herdrel-transport-process transport) proc)))
    transport))

(defun herdrel-transport-close (transport &optional reason)
  "Shut down TRANSPORT with optional REASON and delete its subprocess."
  (when (herdrel-transport-p transport)
    (let ((proc (herdrel-transport-process transport))
          (stderr-buf (herdrel-transport-stderr-buffer transport)))
      (herdrel-transport--handle-disconnect transport (or reason "closed"))
      (when (and proc (process-live-p proc))
        (delete-process proc))
      (when (buffer-live-p stderr-buf)
        (kill-buffer stderr-buf)))))

(provide 'herdrel-transport)
;;; herdrel-transport.el ends here
