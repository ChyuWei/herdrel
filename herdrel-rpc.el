;;; herdrel-rpc.el --- jsonrpc-connection subclass for Herdr Core channel 0 -*- lexical-binding: t; -*-

;; Copyright (C) 2026
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Subclasses Emacs's built-in `jsonrpc-connection' directly (not
;; `jsonrpc-process-connection') to speak Herdr Core's plain-to-framed
;; protocol on channel 0 without any global advice.
;;
;; Key design details verified against Emacs 31.1 `jsonrpc.el':
;; - Empty JSON objects `{}` must be represented as an empty hash-table
;;   (not nil, which `json-serialize' encodes as `null').
;; - `hello' reply switches transport to framed mode synchronously during
;;   channel-0 delivery so glued binary frames parse cleanly, while normal
;;   `jsonrpc-connection-receive' dispatch runs via 0-second timer to avoid
;;   non-local `throw' inside the process filter.
;; - On disconnect, all pending continuations and deferred-action timers are
;;   cancelled and failed immediately so callers never hang until timeout.

;;; Code:

(require 'cl-lib)
(require 'eieio)
(require 'jsonrpc)
(require 'herdrel-transport)

(defcustom herdrel-rpc-log-size 200000
  "Maximum number of characters in the hidden RPC events buffer.
Set to zero to disable logging on the next connection.  Use
`herdrel-show-events' to inspect recorded events."
  :type '(restricted-sexp :tag "Characters" :match-alternatives (natnump))
  :group 'herdrel)

(defun herdrel-rpc--events-buffer-name (name)
  "Return the hidden events buffer name for connection NAME."
  (format " *%s events*" name))

;;;###autoload
(defun herdrel-show-events ()
  "Display recorded RPC events, even after a disconnect."
  (interactive)
  (let ((buffer (get-buffer (herdrel-rpc--events-buffer-name "herdrel"))))
    (unless (and buffer (> (buffer-size buffer) 0))
      (user-error "No recorded Herdrel RPC events"))
    (pop-to-buffer buffer)))

(defun herdrel-rpc-empty-object ()
  "Return an empty JSON object suitable for `json-serialize' (encodes as `{}`)."
  (make-hash-table :test 'equal :size 1))

(defclass herdrel-rpc-connection (jsonrpc-connection)
  ((transport
    :initarg :transport
    :accessor herdrel-rpc--transport
    :documentation "Underlying `herdrel-transport' instance.")
   (hello-result
    :initform nil
    :accessor herdrel-rpc-hello-result
    :documentation "Plist returned by Core's `hello' handshake.")
   (hello-id
    :initform nil
    :accessor herdrel-rpc--hello-id
    :documentation "Request ID of the in-flight `hello' handshake, if any.")
   (on-disconnect
    :initarg :on-disconnect
    :initform #'ignore
    :accessor herdrel-rpc--on-disconnect
    :documentation "Callback (fn CONN EVENT) invoked when the transport drops.")
   (receive-queue
    :initform nil
    :accessor herdrel-rpc--receive-queue
    :documentation "FIFO queue of parsed JSON-RPC messages pending timer dispatch.")
   (receive-timer
    :initform nil
    :accessor herdrel-rpc--receive-timer
    :documentation "0-second timer draining `receive-queue' outside process filter."))
  :documentation "Custom `jsonrpc-connection' over Herdr Core's framed channel 0.")

;;; Mandatory & optional `jsonrpc-connection' generic methods

(cl-defmethod jsonrpc--events-buffer ((conn herdrel-rpc-connection))
  "Return the hidden RPC events buffer for CONN."
  (let ((buffer (cl-call-next-method)))
    (if (buffer-live-p buffer)
        buffer
      (with-current-buffer
          (get-buffer-create (herdrel-rpc--events-buffer-name (jsonrpc-name conn)))
        (if (fboundp 'jsonrpc-events-mode)
            (jsonrpc-events-mode)
          (special-mode))
        (setf (jsonrpc--events-buffer conn) (current-buffer))))))

(cl-defmethod jsonrpc-connection-send ((conn herdrel-rpc-connection)
                                       &rest args
                                       &key id method _params
                                       (_result nil result-supplied-p)
                                       error _partial)
  "Serialize JSON-RPC ARGS and send on CONN channel 0 (or plain before hello).
Uses ID, METHOD, RESULT-SUPPLIED-P, and ERROR to encode the JSON-RPC frame."
  (when method
    (setq args
          (plist-put args :method
                     (cond ((keywordp method) (substring (symbol-name method) 1))
                           ((symbolp method) (symbol-name method))
                           ((stringp method) method)
                           (t (error "[herdrel-rpc] invalid method %s" method))))))
  (let* ((transport (herdrel-rpc--transport conn))
         (kind (cond ((or result-supplied-p error) 'reply)
                     (id 'request)
                     (method 'notification)))
         (converted (jsonrpc-convert-to-endpoint conn args kind))
         (json (json-serialize converted
                               :false-object :json-false
                               :null-object nil))
         (utf8 (encode-coding-string json 'utf-8)))
    (if (herdrel-transport-framed transport)
        (herdrel-transport-send-frame transport 0 herdrel-frame-data utf8)
      (herdrel-transport-send-plain-line transport utf8))
    (jsonrpc--event
     conn 'client
     :json json
     :kind kind
     :message args
     :foreign-message converted)))

(cl-defmethod jsonrpc-running-p ((conn herdrel-rpc-connection))
  "Return non-nil if CONN's underlying transport is alive."
  (herdrel-transport-live-p (herdrel-rpc--transport conn)))

(cl-defmethod jsonrpc-shutdown ((conn herdrel-rpc-connection))
  "Close CONN's transport and fail any pending requests."
  (herdrel-transport-close (herdrel-rpc--transport conn) "shutdown"))

;;; Incoming channel-0 dispatch & disconnect cleanup

(defun herdrel-rpc--drain-receive-queue (conn)
  "Deliver queued channel-0 messages in FIFO order on CONN."
  (setf (herdrel-rpc--receive-timer conn) nil)
  (while (herdrel-rpc--receive-queue conn)
    (let ((msg (pop (herdrel-rpc--receive-queue conn))))
      ;; Re-arm timer before calling `jsonrpc-connection-receive' in case a
      ;; synchronous `jsonrpc-request' performs a non-local `throw' out of here.
      (when (and (herdrel-rpc--receive-queue conn)
                 (null (herdrel-rpc--receive-timer conn)))
        (setf (herdrel-rpc--receive-timer conn)
              (run-at-time 0 nil #'herdrel-rpc--drain-receive-queue conn)))
      (with-temp-buffer
        (jsonrpc-connection-receive conn msg)))))

(defun herdrel-rpc--on-channel0-bytes (conn raw-utf8)
  "Handle one RAW-UTF8 JSON message received on CONN channel 0 or plain mode."
  (let* ((json-str (decode-coding-string raw-utf8 'utf-8))
         (msg (condition-case err
                  (json-parse-string json-str
                                     :object-type 'plist
                                     :null-object nil
                                     :false-object :json-false)
                (error
                 (jsonrpc--warn "herdrel-rpc invalid JSON: %S %s" err json-str)
                 nil))))
    (when msg
      ;; Synchronously switch transport to framed mode when `hello' confirms
      ;; framed:true BEFORE the transport drains any glued binary frames!
      (let ((hid (herdrel-rpc--hello-id conn))
            (rid (plist-get msg :id))
            (res (plist-get msg :result)))
        (when (and hid (eql rid hid))
          (setf (herdrel-rpc--hello-id conn) nil)
          (when (and res (eq (plist-get res :framed) t))
            (setf (herdrel-rpc-hello-result conn) res)
            (herdrel-transport-set-framed (herdrel-rpc--transport conn)))))
      (setq msg (plist-put msg :jsonrpc-json json-str))
      (setf (herdrel-rpc--receive-queue conn)
            (nconc (herdrel-rpc--receive-queue conn) (list msg)))
      (unless (herdrel-rpc--receive-timer conn)
        (setf (herdrel-rpc--receive-timer conn)
              (run-at-time 0 nil #'herdrel-rpc--drain-receive-queue conn))))))

(defun herdrel-rpc--fail-pending (conn reason)
  "Cancel pending continuations and timers on CONN and fail them with REASON."
  (when-let* ((tm (herdrel-rpc--receive-timer conn)))
    (cancel-timer tm)
    (setf (herdrel-rpc--receive-timer conn) nil))
  (setf (herdrel-rpc--receive-queue conn) nil)
  (let ((conts (copy-sequence (jsonrpc--continuations conn)))
        (defs (jsonrpc--deferred-actions conn)))
    (jsonrpc-forget-pending-continuations conn)
    ;; Cancel deferred timers first.
    (maphash (lambda (_key triplet)
               (let ((timer (nth 1 triplet)))
                 (when timer (cancel-timer timer))))
             defs)
    (clrhash defs)
    ;; Cancel continuation timers and invoke error callbacks.
    (dolist (cont conts)
      (pcase-let ((`(,_id ,_method ,_success-fn ,error-fn ,timer) cont))
        (when timer (cancel-timer timer))
        (when (functionp error-fn)
          (condition-case err
              (funcall error-fn (list :code -1
                                      :message (format "Connection lost (%s)" reason)))
            (error
             (message "herdrel-rpc: error-fn failed on disconnect: %S" err))))))))

(defun herdrel-rpc--handle-disconnect (conn _transport event)
  "Clean up pending RPCs and notify CONN's disconnect listener with EVENT."
  (herdrel-rpc--fail-pending conn event)
  (when-let* ((cb (herdrel-rpc--on-disconnect conn)))
    (funcall cb conn event)))

;;; Construction & Handshake

(cl-defun herdrel-rpc-make-connection
    (&key name command on-disconnect send-fn
          (events-buffer-config (list :size herdrel-rpc-log-size :format 'full)))
  "Create a `herdrel-rpc-connection' bound to a fresh `herdrel-transport'.
NAME, COMMAND, ON-DISCONNECT, and SEND-FN are passed to
`herdrel-transport-start'; EVENTS-BUFFER-CONFIG configures `jsonrpc' logging.
Does not send `hello' yet; call `herdrel-rpc-hello' or `herdrel-rpc-connect'."
  (let* ((conn-name (or name "herdrel"))
         (conn nil)
         (transport
          (herdrel-transport-start
           :name conn-name
           :command command
           :send-fn send-fn
           :on-channel0 (lambda (bytes)
                          (when conn
                            (herdrel-rpc--on-channel0-bytes conn bytes)))
           :on-disconnect (lambda (tr ev)
                            (when conn
                              (herdrel-rpc--handle-disconnect conn tr ev))))))
    (setq conn (make-instance 'herdrel-rpc-connection
                              :name conn-name
                              :transport transport
                              :on-disconnect (or on-disconnect #'ignore)
                              :events-buffer-config events-buffer-config))
    conn))

(defun herdrel-rpc-hello (conn &optional timeout)
  "Perform the synchronous `hello {\"framed\": true}' handshake on CONN.
Optional TIMEOUT overrides the 10-second handshake timeout.
Returns the `hello' result plist and switches CONN's transport to framed mode."
  (let ((next-id (1+ (jsonrpc--next-request-id conn))))
    (setf (herdrel-rpc--hello-id conn) next-id)
    (unwind-protect
        (let ((result (jsonrpc-request conn 'hello '(:framed t)
                                       :timeout (or timeout 10))))
          (unless (eq (plist-get result :framed) t)
            (error "Herdrel-rpc: Core refused framed mode: %S" result))
          (setf (herdrel-rpc-hello-result conn) result)
          ;; Ensure framed flag is set even if tests injected a reply directly.
          (herdrel-transport-set-framed (herdrel-rpc--transport conn))
          result)
      (setf (herdrel-rpc--hello-id conn) nil))))

(cl-defun herdrel-rpc-connect (&key name command on-disconnect send-fn timeout)
  "Create a connection to `hc connect' and complete `hello {\"framed\": true}'.
NAME, COMMAND, ON-DISCONNECT, and SEND-FN configure the underlying transport;
TIMEOUT overrides the `hello' handshake timeout."
  (let ((conn (herdrel-rpc-make-connection :name name
                                           :command command
                                           :on-disconnect on-disconnect
                                           :send-fn send-fn)))
    (condition-case err
        (progn
          (herdrel-rpc-hello conn timeout)
          conn)
      ((error quit)
       (let ((stderr (herdrel-transport-stderr-string (herdrel-rpc--transport conn))))
         (ignore-errors (jsonrpc-shutdown conn))
         (if (and (eq (car err) 'error) (not (string-empty-p stderr)))
             (error "%s (hc stderr: %s)" (cadr err) stderr)
           (signal (car err) (cdr err))))))))

;;; Feature & method gating

(defun herdrel-rpc--hello-has-p (conn key item)
  "Return non-nil for ITEM in the vector at KEY in CONN's `hello' result."
  (let ((vec (plist-get (herdrel-rpc-hello-result conn) key)))
    (and (vectorp vec)
         (seq-position vec item #'equal)
         t)))

(defun herdrel-rpc-feature-p (conn feature)
  "Return non-nil if CONN advertised FEATURE (string) in `hello.features'."
  (herdrel-rpc--hello-has-p conn :features feature))

(defun herdrel-rpc-method-p (conn method)
  "Return non-nil if CONN advertised METHOD (string) in `hello.methods'."
  (herdrel-rpc--hello-has-p conn :methods method))

;;; Convenience RPC wrappers

(defun herdrel-rpc-request (conn method &optional params timeout)
  "Synchronous RPC call for METHOD on CONN with optional PARAMS and TIMEOUT.
Defaults PARAMS to an empty JSON object `{}`."
  (jsonrpc-request conn method
                   (or params (herdrel-rpc-empty-object))
                   :timeout (or timeout jsonrpc-default-request-timeout)))

(cl-defun herdrel-rpc-async-request (conn method &optional params
                                          &key success-fn error-fn timeout-fn timeout)
  "Asynchronous RPC call for METHOD on CONN with optional PARAMS.
Defaults PARAMS to an empty JSON object `{}`.  Keyword callbacks SUCCESS-FN,
ERROR-FN, TIMEOUT-FN, and TIMEOUT are forwarded to `jsonrpc-async-request'."
  (jsonrpc-async-request conn method
                         (or params (herdrel-rpc-empty-object))
                         :success-fn success-fn
                         :error-fn error-fn
                         :timeout-fn timeout-fn
                         :timeout (or timeout jsonrpc-default-request-timeout)))

(provide 'herdrel-rpc)
;;; herdrel-rpc.el ends here
