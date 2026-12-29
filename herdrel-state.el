;;; herdrel-state.el --- Pure in-memory Herdr Core state & event stream -*- lexical-binding: t; -*-

;; Copyright (C) 2026
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Maintains the authoritative in-memory snapshot of Herdr Core terminals
;; driven by `events.subscribe' over its independent framed non-zero channel.
;;
;; Per the Herdr Core framed protocol:
;; - In framed mode, `events.subscribe' returns an initial snapshot (`seq',
;;   `terminals') and a dedicated non-zero `channel'.
;; - DATA frames on that channel carry newline-delimited JSON-RPC notification
;;   lines (`event', `heartbeat', `missed'); frame boundaries may split lines.
;; - The subscriber must return CREDIT for consumed bytes.
;; - Status is strictly OSC 7501 as reported by Core; never inferred.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'herdrel-transport)
(require 'herdrel-rpc)
(require 'herdrel-programs)

(defconst herdrel-state-initial-credit (* 1024 1024)
  "Initial CREDIT bytes granted to the `events.subscribe' stream.")

(defconst herdrel-state-credit-threshold (* 64 1024)
  "Accumulated consumed bytes before returning a batched CREDIT frame.")

;;; Hooks for UI / VT subscribers

(defvar herdrel-state-change-hook nil
  "Hook run with (STATE REASON DETAIL) when terminal state changes.
REASON is a symbol such as `snapshot', `missed', `event', or `disconnected'.")

(defvar herdrel-state-doc-change-hook nil
  "Hook run with (STATE NAME VERSION MACHINE) when a `doc' event arrives.")

(defvar herdrel-state-missed-hook nil
  "Hook run with (STATE SEQ) when a `missed' resync snapshot is applied.
Listeners should refetch watched documents after this fires.")

(defvar herdrel-state-terminal-lost-hook nil
  "Hook run with (STATE ADDRESS RECORD) when a kept terminal becomes `lost'.")

(defvar herdrel-state-terminal-restarted-hook nil
  "Hook run with (STATE ADDRESS RECORD) when a kept terminal is `restarted'.")

(defvar herdrel-state-terminal-finished-hook nil
  "Hook run with (STATE ADDRESS RECORD) when a terminal finishes.")

(defvar herdrel-state--defer-hooks nil
  "When non-nil, defer hook dispatch to a 0-second timer outside process filter.")

;;; State container

(cl-defstruct (herdrel-state
               (:constructor herdrel-state-create)
               (:copier nil))
  (seq 0 :documentation "Last applied Core event sequence number.")
  (terminals (make-hash-table :test #'equal)
             :documentation "Map terminal address (string) -> Terminal plist.")
  (order nil :documentation "List of terminal addresses in Core snapshot/arrival order.")
  (pending (unibyte-string) :documentation "Unparsed partial NDJSON line bytes.")
  (seen-high (make-hash-table :test #'equal)
             :documentation "Highest `herdr.seen' integer observed per address since last drain.")
  (resynced nil
            :documentation "Non-nil if snapshot/missed replaced terminals since last take-seen.")
  (last-heartbeat nil :documentation "Float-time of last `heartbeat' notification.")
  (channel nil :documentation "Subscribed framed channel number, or nil.")
  (conn nil :documentation "Bound `herdrel-rpc-connection', if subscribed.")
  (uncredited-bytes 0 :documentation "Consumed bytes awaiting batched CREDIT return.")
  (hook-queue nil :documentation "FIFO queue of deferred (HOOK . ARGS) entries.")
  (hook-tail nil :documentation "Tail cons cell of `hook-queue' for O(1) append.")
  (hook-timer nil :documentation "0-second timer flushing deferred hooks."))

;;; Deferred hook dispatch (keeps public hooks outside transport filter)

(defun herdrel-state--run-hook-safely (hook args)
  "Invoke every function in HOOK with ARGS, isolating errors per function."
  (when (boundp hook)
    (let* ((val (symbol-value hook))
           (fns (if (listp val) val (list val))))
      (dolist (fn fns)
        (when (functionp fn)
          (condition-case err
              (apply fn args)
            (error
             (message "herdrel-state: hook %S (%S) error: %S"
                      hook fn err))))))))

(defun herdrel-state--flush-hooks (state)
  "Synchronously dispatch all queued hooks on STATE in FIFO order."
  (when-let* ((timer (herdrel-state-hook-timer state)))
    (cancel-timer timer)
    (setf (herdrel-state-hook-timer state) nil))
  (while (herdrel-state-hook-queue state)
    (let ((entry (car (herdrel-state-hook-queue state))))
      (setf (herdrel-state-hook-queue state)
            (cdr (herdrel-state-hook-queue state)))
      (unless (herdrel-state-hook-queue state)
        (setf (herdrel-state-hook-tail state) nil))
      (herdrel-state--run-hook-safely (car entry) (cdr entry)))))

(defun herdrel-state--emit (state hook &rest args)
  "Emit HOOK with ARGS for STATE, deferring when inside a transport filter."
  (if herdrel-state--defer-hooks
      (let ((cell (list (cons hook args))))
        (if (herdrel-state-hook-tail state)
            (setcdr (herdrel-state-hook-tail state) cell)
          (setf (herdrel-state-hook-queue state) cell))
        (setf (herdrel-state-hook-tail state) cell)
        (unless (herdrel-state-hook-timer state)
          (setf (herdrel-state-hook-timer state)
                (run-at-time 0 nil #'herdrel-state--flush-hooks state))))
    (herdrel-state--run-hook-safely hook args)))

;;; Helpers for plist records & labels

(defcustom herdrel-label-reader-function nil
  "Optional function supplying group and name fallbacks from a live record.
Called with one read-only terminal record.  Return nil or a plist with
optional :group and :name strings.  Use `herdrel-terminal-label' to read
labels.  The function can run repeatedly during display and completion,
so keep it pure and avoid I/O.  Explicit Herdrel values take priority.
For outgoing label changes see `herdrel-label-filter-function'."
  :type '(choice (const :tag "Disabled" nil) function)
  :group 'herdrel)

(defvar herdrel-state--warned-reader nil
  "Last reader and definition paired with the error types already reported.")

(defun herdrel-terminal-label (record key)
  "Read label KEY (string, e.g. \"herdr.seen\") from terminal RECORD plist.
Return nil if KEY is absent or is not a string."
  (when-let* (((stringp key))
              (labels (plist-get record :labels)))
    (plist-get labels (intern-soft (concat ":" key)))))

(defalias 'herdrel-state-label #'herdrel-terminal-label)

(defun herdrel-state--reader-field (record field)
  "Return the label reader's fallback for FIELD on live RECORD."
  (when (and herdrel-label-reader-function (equal (plist-get record :state) "live"))
    (let ((reader herdrel-label-reader-function)
          (herdrel-label-reader-function nil))
      (condition-case err
          (let ((result (funcall reader (copy-tree record t))))
            (unless (and (proper-list-p result)
                         (zerop (% (length result) 2))
                         (cl-loop for (key value) on result by #'cddr
                                  always (and (memq key '(:group :name))
                                              (or (null value) (stringp value)))))
              (error "Expected nil or a plist of :group and :name strings"))
            (when-let* ((value (plist-get result field)))
              (herdrel--nonempty (string-trim value))))
        (error
         (let ((key (list reader (and (symbolp reader) (symbol-function reader)))))
           (unless (equal key (car herdrel-state--warned-reader))
             (setq herdrel-state--warned-reader (list key)))
           (unless (memq (car err) (cdr herdrel-state--warned-reader))
             (push (car err) (cdr herdrel-state--warned-reader))
             (display-warning 'herdrel (format "Ignoring label reader result: %s"
                                               (error-message-string err)))))
         nil)))))

(defvar herdrel--doc nil "Cached `herdrel' document value plist.")

(defun herdrel--nonempty (str)
  "Return STR if it is a non-empty string, otherwise nil."
  (and (stringp str) (not (string-empty-p str)) str))

(defun herdrel-address-machine (address)
  "Return the remote machine prefix of ADDRESS (`box/t7' -> `box'), or nil."
  (when (and (stringp address) (string-match "\\`\\([^/]+\\)/" address))
    (match-string 1 address)))

(defun herdrel-state--terminal-group (record doc)
  "Resolve RECORD's group against DOC before consulting the label reader.
Use the `herdrel.group' mirror only while DOC is unavailable."
  (let* ((addr (plist-get record :address))
         (group (and addr (seq-find (lambda (g)
                                      (seq-contains-p (plist-get g :terminals) addr #'equal))
                                    (plist-get doc :groups)))))
    (or (herdrel--nonempty (if doc (plist-get group :name)
                             (herdrel-terminal-label record "herdrel.group")))
        (herdrel-state--reader-field record :group))))

(defun herdrel-state--terminal-cwd (record)
  "Return the foreground directory of RECORD or its launch directory."
  (or (herdrel--nonempty (plist-get (plist-get record :foreground) :cwd))
      (herdrel--nonempty (plist-get record :cwd))))

(defun herdrel-state--seen-turn (record)
  "Return integer `herdr.seen' turn from RECORD, or nil if absent/invalid.
Per the shared Herdr label convention, a missing label is NOT 0."
  (let ((val (herdrel-state-label record "herdr.seen")))
    (when (and (stringp val) (string-match-p "\\`[0-9]+\\'" val))
      (string-to-number val))))

(defun herdrel-state--raw-status (record)
  "Return the raw OSC 7501 status state string on RECORD, or nil."
  (let ((st (plist-get record :status)))
    (cond
     ((stringp st) st)
     ((listp st) (plist-get st :state))
     (t nil))))

(defun herdrel-state--status-word (record)
  "Compute user-facing status word for RECORD per Herdr label conventions.
Returns \"blocked\", \"error\", \"working\", \"done\", \"idle\",
raw status, or nil.
Use only Core's OSC 7501 status and turn counter."
  (let* ((raw (herdrel-state--raw-status record))
         (turn (or (plist-get record :turn) 0))
         (seen (herdrel-state--seen-turn record)))
    (cond
     ((member raw '("blocked" "error")) raw)
     ((equal raw "working") "working")
     ((and (integerp seen) (> turn seen)) "done")
     ((and raw (not (string-empty-p raw)))
      (if (equal raw "done") "idle" raw))
     ((eq (plist-get record :reported) t) "idle")
     (t nil))))

(defconst herdrel-terminal-field-choices
  '((const :tag "Terminal address" address)
    (const :tag "Remote machine" machine)
    (const :tag "Herdrel group" group)
    (const :tag "Alias or Core name" name)
    (const :tag "Recognized program" program)
    (const :tag "Reported agent or program" agent)
    (const :tag "Foreground process" process)
    (const :tag "Terminal title" title)
    (const :tag "Working directory" cwd)
    (const :tag "Directory name" cwd-name))
  "Custom choices shared by terminal buffer names and overview rows.")

(defun herdrel-terminal-field (record field)
  "Return FIELD from a cached terminal RECORD, or nil if unavailable.
Text fields include those in `herdrel-terminal-field-choices', the raw
OSC 7501 `raw-status' and the derived `status'.  The `seen-turn' field
is an integer or nil.  Both `pinned' and `unread' return booleans.
A terminal is unread when its derived status is \"done\"."
  (pcase field
    ('address (plist-get record :address))
    ('raw-status (herdrel-state--raw-status record))
    ('seen-turn (herdrel-state--seen-turn record))
    ('status (herdrel-state--status-word record))
    ('unread (equal (herdrel-state--status-word record) "done"))
    ('pinned (and (herdrel--nonempty (herdrel-state-label record "herdr.pinned")) t))
    ('machine (herdrel-address-machine (plist-get record :address)))
    ('group (herdrel-state--terminal-group record herdrel--doc))
    ('name (or (herdrel--nonempty (herdrel-state-label record "herdrel.name"))
               (herdrel-state--reader-field record :name)
               (herdrel--nonempty (plist-get record :name))))
    ((or 'agent 'program)
     (let* ((status (plist-get record :status))
            (app (herdrel--nonempty (and (listp status) (plist-get status :app)))))
       (if (and (eq field 'agent) app)
           app
         (herdrel-programs-name record app))))
    ('process (herdrel--nonempty (plist-get (plist-get record :foreground) :name)))
    ('title (herdrel--nonempty (plist-get record :title)))
    ('cwd (herdrel-state--terminal-cwd record))
    ('cwd-name
     (when-let* ((cwd (herdrel-state--terminal-cwd record)))
       (or (herdrel--nonempty (file-name-nondirectory (directory-file-name cwd)))
           cwd)))))

(defun herdrel-state-terminal (state address)
  "Return the terminal plist for ADDRESS in STATE, or nil."
  (gethash address (herdrel-state-terminals state)))

(defun herdrel-state-terminals-list (state &optional live-only)
  "Return list of terminal plists in STATE in snapshot order.
When LIVE-ONLY is non-nil, include only terminals with state \"live\"."
  (let (out)
    (dolist (addr (herdrel-state-order state))
      (when-let* ((rec (gethash addr (herdrel-state-terminals state))))
        (when (or (not live-only)
                  (equal (plist-get rec :state) "live"))
          (push rec out))))
    (nreverse out)))

(defun herdrel-state-take-seen (state)
  "Return (SEEN-HASH . RESYNCED) since last call and reset tracking on STATE."
  (let ((seen (herdrel-state-seen-high state))
        (resynced (herdrel-state-resynced state)))
    (setf (herdrel-state-seen-high state) (make-hash-table :test #'equal)
          (herdrel-state-resynced state) nil)
    (cons seen resynced)))

(defun herdrel-state--note-seen (state address labels)
  "Record highest numeric `herdr.seen' label from LABELS for ADDRESS in STATE."
  (when (and (stringp address) labels)
    (let ((val (plist-get labels :herdr.seen)))
      (when (and (stringp val) (string-match-p "\\`[0-9]+\\'" val))
        (let* ((n (string-to-number val))
               (prev (gethash address (herdrel-state-seen-high state))))
          (when (or (null prev) (> n prev))
            (puthash address n (herdrel-state-seen-high state))))))))

(defun herdrel-state--put-terminal (state record &optional prepend)
  "Insert or replace terminal RECORD in STATE, preserving arrival order.
When PREPEND is non-nil, build snapshot order in reverse for a final pass."
  (when-let* ((addr (plist-get record :address)))
    (let ((copy (copy-sequence record))
          (table (herdrel-state-terminals state)))
      (unless (gethash addr table)
        (if prepend
            (push addr (herdrel-state-order state))
          (setf (herdrel-state-order state)
                (nconc (herdrel-state-order state) (list addr)))))
      (puthash addr copy table)
      copy)))

(defun herdrel-state--remove-terminal (state address)
  "Remove terminal ADDRESS from STATE."
  (when (gethash address (herdrel-state-terminals state))
    (remhash address (herdrel-state-terminals state))
    (setf (herdrel-state-order state)
          (delete address (herdrel-state-order state)))
    t))

;;; Snapshot & Event Application (pure, unit-testable)

(defun herdrel-state-apply-snapshot (state snapshot &optional missed-p)
  "Replace STATE's terminals with SNAPSHOT (`:seq' and `:terminals').
When MISSED-P is non-nil, treat as a `missed' resync notification."
  (let ((table (herdrel-state-terminals state))
        (terms (plist-get snapshot :terminals))
        (seq (or (plist-get snapshot :seq) (herdrel-state-seq state))))
    (clrhash table)
    (setf (herdrel-state-order state) nil
          (herdrel-state-seq state) seq
          (herdrel-state-resynced state) t)
    (seq-doseq (rec terms)
      (herdrel-state--put-terminal state rec t))
    (setf (herdrel-state-order state) (nreverse (herdrel-state-order state)))
    (if missed-p
        (progn
          (herdrel-state--emit state 'herdrel-state-missed-hook state seq)
          (herdrel-state--emit state 'herdrel-state-change-hook state 'missed seq))
      (herdrel-state--emit state 'herdrel-state-change-hook state 'snapshot seq))))

(defun herdrel-state--apply-event (state params)
  "Apply a single Core `event' PARAMS plist to STATE.
Returns a plist (:terminals BOOL :docs BOOL)."
  (let* ((type (plist-get params :type))
         (addr (plist-get params :terminal))
         (data (plist-get params :data))
         (machine (plist-get params :machine))
         (terms-changed nil)
         (docs-changed nil)
         (event-rec nil))
    (cond
     ;; Document change notification (no :terminal field).
     ((equal type "doc")
      (setq docs-changed t)
      (herdrel-state--emit state 'herdrel-state-doc-change-hook
                           state
                           (plist-get data :name)
                           (plist-get data :version)
                           machine))
     ;; Whole-record replacements (`created' / `restarted').
     ((or (equal type "created") (equal type "restarted"))
      (herdrel-state--note-seen state addr (plist-get data :labels))
      (let ((rec (herdrel-state--put-terminal state data)))
        (setq terms-changed t
              event-rec rec)
        (when (equal type "restarted")
          (herdrel-state--emit state 'herdrel-state-terminal-restarted-hook state addr rec))))
     ;; Labels change (may carry whole `record' when newly matching filter).
     ((equal type "labels")
      (if-let* ((whole (plist-get data :record)))
          (progn
            (herdrel-state--note-seen state addr (plist-get whole :labels))
            (setq event-rec (herdrel-state--put-terminal state whole)
                  terms-changed t))
        (when-let* ((rec (gethash addr (herdrel-state-terminals state))))
          (let ((labels (plist-get data :labels)))
            (herdrel-state--note-seen state addr labels)
            (setq rec (plist-put (copy-sequence rec) :labels labels))
            (puthash addr rec (herdrel-state-terminals state))
            (setq event-rec rec
                  terms-changed t)))))
     ;; Removal.
     ((equal type "removed")
      (when (herdrel-state--remove-terminal state addr)
        (setq terms-changed t)))
     ;; Field updates on an existing terminal.
     (t
      (when-let* ((existing (gethash addr (herdrel-state-terminals state))))
        (let ((rec (copy-sequence existing))
              (matched t)
              (post-hook nil))
          (pcase type
            ("lost"
             (dolist (k '(:reason :exit_code :signal))
               (setq rec (plist-put rec k (plist-get data k))))
             (dolist (k '(:finished_ms :pid :foreground))
               (setq rec (plist-put rec k nil)))
             (setq post-hook 'herdrel-state-terminal-lost-hook))
            ("finished"
             (setq rec (plist-put rec :state "finished"))
             (dolist (k '(:reason :exit_code :signal :finished_ms))
               (setq rec (plist-put rec k (plist-get data k))))
             (setq rec (plist-put rec :foreground nil)
                   post-hook 'herdrel-state-terminal-finished-hook))
            ("keep"
             (setq rec (plist-put rec :keep (plist-get data :keep))))
            ("status"
             ;; Keep last known timestamp if an older peer omits `status_ms'.
             (dolist (k '(:status :records :reported :status_ms))
               (when (plist-member data k)
                 (setq rec (plist-put rec k (plist-get data k))))))
            ("turn"
             (setq rec (plist-put rec :turn (plist-get data :turn))))
            ("title"
             (setq rec (plist-put rec :title (plist-get data :title))))
            ("size"
             (setq rec (plist-put rec :cols (plist-get data :cols)))
             (setq rec (plist-put rec :rows (plist-get data :rows))))
            ("foreground"
             (setq rec (plist-put rec :foreground data)))
            (_
             (setq matched nil)))
          (when matched
            (puthash addr rec (herdrel-state-terminals state))
            (setq event-rec rec
                  terms-changed t)
            (when post-hook
              (herdrel-state--emit state post-hook state addr rec)))))))
    (when terms-changed
      ;; Attach the immutable record snapshot as of this event so deferred
      ;; hooks observe every intermediate state transition and turn number.
      (let ((detail (if event-rec
                        (plist-put (copy-sequence params) :_record event-rec)
                      params)))
        (herdrel-state--emit state 'herdrel-state-change-hook state 'event detail)))
    (list :terminals terms-changed :docs docs-changed)))

(defun herdrel-state-feed-bytes (state bytes)
  "Feed raw unibyte BYTES from the `events.subscribe' channel into STATE.
Splits NDJSON lines across arbitrary frame boundaries and applies events.
Returns a plist (:terminals BOOL :docs BOOL :missed BOOL :lines COUNT)."
  (let* ((raw (herdrel-transport--as-unibyte bytes))
         (buf (concat (herdrel-state-pending state) raw))
         (pos 0)
         (terms-changed nil)
         (docs-changed nil)
         (missed-seen nil)
         (line-count 0)
         nl)
    (while (setq nl (string-search "\n" buf pos))
      (let* ((end (if (and (> nl pos) (= (aref buf (1- nl)) ?\r))
                      (1- nl)
                    nl))
             (raw-line (substring buf pos end)))
        (setq pos (1+ nl))
        (when (> (string-bytes raw-line) 0)
          (setq line-count (1+ line-count))
          (let ((msg (condition-case err
                         (json-parse-string
                          (decode-coding-string raw-line 'utf-8)
                          :object-type 'plist
                          :null-object nil
                          :false-object :json-false)
                       (error
                        (message "herdrel-state: malformed event JSON: %S" err)
                        nil))))
            (when msg
              (let ((method (plist-get msg :method))
                    (params (plist-get msg :params)))
                (pcase method
                  ("missed"
                   (herdrel-state-apply-snapshot state params t)
                   (setq terms-changed t
                         docs-changed t
                         missed-seen t))
                  ("heartbeat"
                   (setf (herdrel-state-last-heartbeat state) (float-time))
                   (when-let* ((seq (plist-get params :seq)))
                     (when (> seq (herdrel-state-seq state))
                       (setf (herdrel-state-seq state) seq))))
                  ("event"
                   (let ((seq (plist-get params :seq)))
                     (when (or (null seq) (> seq (herdrel-state-seq state)))
                       (when seq
                         (setf (herdrel-state-seq state) seq))
                       (let ((res (herdrel-state--apply-event state params)))
                         (when (plist-get res :terminals) (setq terms-changed t))
                         (when (plist-get res :docs) (setq docs-changed t)))))))))))))
    (setf (herdrel-state-pending state) (substring buf pos))
    (list :terminals terms-changed
          :docs docs-changed
          :missed missed-seen
          :lines line-count)))

;;; Live subscription & CREDIT management

(defun herdrel-state--maybe-return-credit (state nbytes)
  "Accumulate consumed NBYTES and send batched CREDIT on STATE's channel."
  (when (and (> nbytes 0) (herdrel-state-channel state) (herdrel-state-conn state))
    (let ((total (+ (herdrel-state-uncredited-bytes state) nbytes)))
      (if (>= total herdrel-state-credit-threshold)
          (let ((tr (herdrel-rpc--transport (herdrel-state-conn state))))
            (setf (herdrel-state-uncredited-bytes state) 0)
            (when (herdrel-transport-live-p tr)
              (herdrel-transport-send-credit tr (herdrel-state-channel state) total)))
        (setf (herdrel-state-uncredited-bytes state) total)))))

(defun herdrel-state-subscribe (state conn &optional params)
  "Subscribe STATE to `events.subscribe' over CONN (framed mode).
Optional PARAMS is a plist of filter options passed to `events.subscribe'.
Applies initial snapshot, claims the returned non-zero channel (replaying
any early frames), and grants initial CREDIT.  Returns the channel number."
  (let* ((result (herdrel-rpc-request conn 'events.subscribe params))
         (channel (plist-get result :channel))
         (transport (herdrel-rpc--transport conn)))
    (unless (integerp channel)
      (error "Herdrel-state: events.subscribe returned no channel: %S" result))
    (setf (herdrel-state-pending state) (unibyte-string)
          (herdrel-state-uncredited-bytes state) 0
          (herdrel-state-channel state) channel
          (herdrel-state-conn state) conn)
    (herdrel-state-apply-snapshot state result nil)
    (herdrel-transport-register-channel
     transport channel
     (lambda (kind payload)
       (pcase kind
         ((pred (eql herdrel-frame-data))
          (let ((nbytes (string-bytes payload))
                (herdrel-state--defer-hooks t))
            (unwind-protect
                (herdrel-state-feed-bytes state payload)
              (herdrel-state--maybe-return-credit state nbytes))))
         ((or (pred (eql herdrel-frame-close)) :lost)
          (setf (herdrel-state-channel state) nil)
          (let ((herdrel-state--defer-hooks t)
                (reason (if (eq kind :lost) 'disconnected 'closed)))
            (herdrel-state--emit state 'herdrel-state-change-hook state reason payload))))))
    (when (herdrel-transport-live-p transport)
      (herdrel-transport-send-credit transport channel herdrel-state-initial-credit))
    channel))

(defun herdrel-state-unsubscribe (state)
  "Close STATE's active `events.subscribe' channel if open."
  (when-let* ((ch (herdrel-state-channel state))
              (conn (herdrel-state-conn state)))
    (setf (herdrel-state-channel state) nil)
    (herdrel-transport-send-close (herdrel-rpc--transport conn) ch)))

;;; Document CAS helpers (`doc.get` / `doc.set`)

(defun herdrel-state-doc-get (conn name &optional on)
  "Read Core document NAME over CONN (optionally ON a remote machine).
Returns plist (:value VALUE :version VERSION)."
  (let ((params (list :name name)))
    (when on (setq params (plist-put params :on on)))
    (herdrel-rpc-request conn 'doc.get params)))

(cl-defun herdrel-state-doc-cas-update (conn name transform-fn
                                             &key on (max-retries 5) skip-unchanged)
  "Atomically update Core document NAME over CONN via optimistic CAS retry loop.
TRANSFORM-FN is called with the current `:value' (nil if unwritten) and
returns the new value to store.  Keyword ON optionally targets a remote
machine.  MAX-RETRIES (default 5) limits retries on Core `conflict' errors.
With SKIP-UNCHANGED, return the current document if its value is unchanged.
Returns plist (:value NEW-VALUE :version VERSION)."
  (let ((retries (or max-retries 5))
        (attempt 0)
        done-result)
    (while (not done-result)
      (let* ((cur (herdrel-state-doc-get conn name on))
             (ver (plist-get cur :version))
             (new-val (funcall transform-fn (plist-get cur :value)))
             (params (list :name name :value new-val :version ver)))
        (when (and skip-unchanged (equal new-val (plist-get cur :value)))
          (cl-return-from herdrel-state-doc-cas-update cur))
        (when on (setq params (plist-put params :on on)))
        (condition-case err
            (let ((res (herdrel-rpc-request conn 'doc.set params)))
              (setq done-result (list :value new-val
                                      :version (plist-get res :version))))
          (jsonrpc-error
           (let* ((data (alist-get 'jsonrpc-error-data (cdr err)))
                  (kind (and (listp data) (plist-get data :kind))))
             (setq attempt (1+ attempt))
             (if (and (equal kind "conflict") (<= attempt retries))
                 nil
               (signal (car err) (cdr err))))))))
    done-result))

(provide 'herdrel-state)
;;; herdrel-state.el ends here
