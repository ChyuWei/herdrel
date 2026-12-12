;;; herdrel-session.el --- Herdr Core session, groups, and RPC APIs -*- lexical-binding: t; -*-

;; Copyright (C) 2026
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Core session management, automatic reconnection, OSC 7501 status and
;; `herdr.seen' / `herdr.pinned' synchronization, logical groups in the
;; `herdrel' Core document, remote machine operations, and terminal
;; lifecycle APIs.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'herdrel-transport)
(require 'herdrel-rpc)
(require 'herdrel-state)
(require 'herdrel-vt)

;;; Customization

(defcustom herdrel-auto-reconnect t
  "When non-nil, automatically reconnect after an unexpected Core disconnect."
  :type 'boolean
  :group 'herdrel)

(defcustom herdrel-reconnect-delays '(1 2 4 8 15 30)
  "Backoff delays (in seconds) between automatic reconnection attempts."
  :type '(repeat number)
  :group 'herdrel)

(defcustom herdrel-document-name "herdrel"
  "Core document name owned by `herdrel' for logical group persistence.
Never use `herdr-app', which is private to Herdr App."
  :type 'string
  :group 'herdrel)

(defcustom herdrel-default-env
  '(:TERM "xterm-256color" :COLORTERM "truecolor" :TERM_PROGRAM "herdr")
  "Default environment plist passed to `terminal.run'.
Uses `xterm-256color' (matching Herdr App) so system utilities like macOS
`/usr/bin/vim' and remote hosts work without needing `xterm-ghostty' terminfo."
  :type 'plist
  :group 'herdrel)

(defcustom herdrel-status-change-hook nil
  "Hook run with (ADDRESS OLD-STATUS NEW-STATUS RECORD) on status transitions."
  :type 'hook
  :group 'herdrel)

(defcustom herdrel-turn-finished-hook nil
  "Hook run with (ADDRESS TURN RECORD) when an agent finishes a turn."
  :type 'hook
  :group 'herdrel)

(defcustom herdrel-kill-buffer-on-exit nil
  "When to kill the buffer after Core marks its terminal finished.
With nil, keep the buffer.  With `success', kill it only on exit code zero.
With t, kill it on any final exit.  A child exiting inside a running shell
or a temporary loss of the connection does not end the terminal."
  :type '(choice (const :tag "Keep the buffer" nil)
                 (const :tag "Kill on successful exit" success)
                 (const :tag "Kill on any final exit" t))
  :group 'herdrel)

(defcustom herdrel-open-terminal-display 'same-window
  "How `herdrel-open-terminal' displays a terminal when no explicit action is set.
User rules in `display-buffer-alist' always take precedence.
- `same-window' (default): reuse an existing visible window if shown;
  otherwise display in the current window (full-frame when unsplit,
  preserving existing splits without forcing a 50/50 split).
- `fullscreen': reuse an existing visible window if shown; otherwise display
  and call `delete-other-windows' to occupy the full frame.
- `default': delegate directly to Emacs's standard `pop-to-buffer'."
  :type '(choice (const :tag "Reuse visible or current window" same-window)
                 (const :tag "Reuse visible or full frame" fullscreen)
                 (const :tag "Standard pop-to-buffer" default))
  :group 'herdrel)

(defvar herdrel-ui-refresh-hook nil
  "Internal hook run whenever UI views (such as `herdrel-list') should refresh.")

;;; Session singleton state

(defvar herdrel--conn nil "Active global `herdrel-rpc-connection'.")
(defvar herdrel--state nil "Active global `herdrel-state'.")
(defvar herdrel--core-id nil "Core instance ID (`hello.core.id') of the active session.")
(defvar herdrel--connect-command nil
  "Explicit command list used for the active/last `herdrel-connect'.")
(defvar herdrel--connect-env nil
  "Snapshot of Core-targeting env vars from the last `herdrel-connect'.")
(defvar herdrel--machines nil "Cached list of `MachineView' plists from Core.")
(defvar herdrel--doc nil "Cached `herdrel' document value plist.")
(defvar herdrel--doc-version 0 "Version of cached `herdrel' document.")
(defvar herdrel--buffers (make-hash-table :test 'equal)
  "Map Core terminal address (string) -> live Emacs VT buffer.")
(defvar herdrel--seen-written (make-hash-table :test 'equal)
  "Map address -> last turn number for which we wrote `herdr.seen'.")
(defvar herdrel--last-status (make-hash-table :test 'equal)
  "Map address -> last computed status word for transition hook detection.")
(defvar herdrel--reconnect-timer nil "Timer for scheduled reconnect attempt.")
(defvar herdrel--reconnect-attempt 0 "Consecutive reconnect attempt counter.")
(defvar herdrel--manual-disconnect nil "Non-nil after explicit `herdrel-disconnect'.")
(defvar herdrel--hooks-installed nil "Non-nil once global hooks are registered.")
(defvar herdrel--ui-refresh-timer nil "Coalescing timer for `herdrel-ui-refresh-hook'.")

(defconst herdrel--session-env-vars
  '("HC_SESSION" "HC_SOCKET" "XDG_RUNTIME_DIR" "XDG_STATE_HOME" "XDG_CONFIG_HOME")
  "Core-targeting env vars captured on connect for automatic reconnect.")

(defun herdrel--snapshot-connect-env ()
  "Capture current values of `herdrel--session-env-vars' as an alist."
  (mapcar (lambda (var) (cons var (getenv var)))
          herdrel--session-env-vars))

(defun herdrel--schedule-ui-refresh ()
  "Run `herdrel-ui-refresh-hook' once per burst of refresh requests."
  (unless herdrel--ui-refresh-timer
    (setq herdrel--ui-refresh-timer
          (run-at-time 0 nil
                       (lambda ()
                         (setq herdrel--ui-refresh-timer nil)
                         (run-hooks 'herdrel-ui-refresh-hook))))))

;;; Pure helpers: address, status, seen, pinned, groups

(defun herdrel--nonempty (str)
  "Return STR if it is a non-empty string, otherwise nil."
  (and (stringp str) (not (string-empty-p str)) str))

(defun herdrel-address-machine (address)
  "Return the remote machine prefix of ADDRESS (`box/t7' -> `box'), or nil."
  (when (and (stringp address) (string-match "\\`\\([^/]+\\)/" address))
    (match-string 1 address)))

(defun herdrel-terminal-pinned-p (record)
  "Return non-nil if terminal RECORD has shared label `herdr.pinned' set."
  (let ((val (herdrel-state-label record "herdr.pinned")))
    (and (stringp val) (not (string-empty-p val)))))

(defun herdrel-terminal-seen-turn (record)
  "Return integer `herdr.seen' turn from RECORD, or nil if absent/invalid.
Per the shared Herdr label convention, a missing label is NOT 0."
  (let ((val (herdrel-state-label record "herdr.seen")))
    (when (and (stringp val) (string-match-p "\\`[0-9]+\\'" val))
      (string-to-number val))))

(defun herdrel-terminal-raw-status (record)
  "Return the raw OSC 7501 status state string on RECORD, or nil."
  (let ((st (plist-get record :status)))
    (cond
     ((stringp st) st)
     ((listp st) (plist-get st :state))
     (t nil))))

(defun herdrel-terminal-status-word (record)
  "Compute user-facing status word for RECORD per Herdr label conventions.
Returns \"blocked\", \"error\", \"working\", \"done\", \"idle\",
raw status, or nil.
Use only Core's OSC 7501 status and turn counter."
  (let* ((raw (herdrel-terminal-raw-status record))
         (turn (or (plist-get record :turn) 0))
         (seen (herdrel-terminal-seen-turn record)))
    (cond
     ((member raw '("blocked" "error")) raw)
     ((equal raw "working") "working")
     ((and (integerp seen) (> turn seen)) "done")
     ((and raw (not (string-empty-p raw)))
      (if (equal raw "done") "idle" raw))
     ((eq (plist-get record :reported) t) "idle")
     (t nil))))

(defun herdrel-terminal-unread-p (record)
  "Return non-nil if RECORD is in unread `done' state (`turn > herdr.seen')."
  (equal (herdrel-terminal-status-word record) "done"))

(defun herdrel-terminal-attention-rank (record)
  "Return numeric attention priority for RECORD (lower = more urgent), or nil.
0 = blocked/error, 1 = unread done, nil = no attention needed."
  (when (equal (plist-get record :state) "live")
    (pcase (herdrel-terminal-status-word record)
      ("blocked" 0)
      ("error" 0)
      ("done" 1)
      (_ nil))))

(defun herdrel-terminal-display-name (record)
  "Return human-readable label for terminal RECORD."
  (or (seq-find #'herdrel--nonempty
                (list (herdrel-state-label record "herdrel.name")
                      (plist-get record :name)
                      (plist-get record :title)))
      (plist-get record :address)
      ""))

(defun herdrel-terminal-cwd (record)
  "Return current working directory of RECORD (`foreground.cwd' or initial `cwd')."
  (or (plist-get (plist-get record :foreground) :cwd)
      (plist-get record :cwd)))

(defun herdrel-terminal-group (record)
  "Return logical group name for RECORD.
When the `herdrel' Core document has been loaded, it is authoritative.
Falls back to the derived `herdrel.group' label only if no document is loaded."
  (let ((addr (plist-get record :address)))
    (if herdrel--doc
        (when-let* ((g (and addr
                            (seq-find (lambda (g)
                                        (seq-position (plist-get g :terminals) addr #'equal))
                                      (plist-get herdrel--doc :groups)))))
          (plist-get g :name))
      (let ((lbl (herdrel-state-label record "herdrel.group")))
        (and (stringp lbl) (not (string-empty-p lbl)) lbl)))))

(defun herdrel-terminal-where (record)
  "Return `(SPACE . TAB)' parsed read-only from RECORD's `where' label, or nil.
Herdr App publishes `where' as \"<space> / <tab>\" for external clients;
`herdrel' reads it without modifying any `herdr-app' state."
  (when-let* ((raw (herdrel-state-label record "where"))
              ((stringp raw))
              (trimmed (string-trim raw))
              ((not (string-empty-p trimmed))))
    (if (string-match "\\`\\(.+?\\) / \\(.+\\)\\'" trimmed)
        (cons (string-trim (match-string 1 trimmed))
              (string-trim (match-string 2 trimmed)))
      (cons trimmed nil))))

(defun herdrel-terminal-workspace (record)
  "Return read-only workspace/space label for RECORD.
Prefers Herdr App's `where' space name, then logical `herdrel' group, then
the directory basename of RECORD's CWD."
  (or (car (herdrel-terminal-where record))
      (herdrel-terminal-group record)
      (when-let* ((cwd (herdrel-terminal-cwd record))
                  ((and (stringp cwd) (not (string-empty-p cwd)))))
        (let ((trimmed (directory-file-name cwd)))
          (if (or (string-empty-p trimmed) (equal trimmed "/"))
              "/"
            (file-name-nondirectory trimmed))))))

(defun herdrel-terminal-tab-name (record)
  "Return read-only tab label from RECORD's `where' label, or nil."
  (cdr (herdrel-terminal-where record)))

(defun herdrel-normalize-parent (parent)
  "Normalize PARENT terminal address to match viewing Core's address space."
  (when (herdrel--nonempty parent)
    (if (string-match "\\`\\([^/]+\\)/\\(.+\\)\\'" parent)
        (let* ((prefix (match-string 1 parent))
               (id (match-string 2 parent))
               (core (plist-get (and herdrel--conn
                                     (herdrel-rpc-hello-result herdrel--conn))
                                :core)))
          (if (or (equal prefix (plist-get core :id))
                  (equal prefix (plist-get core :name)))
              id
            (let ((match
                   (or (seq-find (lambda (m)
                                   (or (equal (plist-get m :name) prefix)
                                       (equal (plist-get m :id) prefix)))
                                 herdrel--machines)
                       (let ((by-host (seq-filter
                                       (lambda (m)
                                         (equal (plist-get m :host) prefix))
                                       herdrel--machines)))
                         (when (= (length by-host) 1)
                           (car by-host))))))
              (if-let* ((mname (and match (plist-get match :name))))
                  (concat mname "/" id)
                parent))))
      parent)))

;;; Connection lifecycle & automatic recovery

(defun herdrel-connected-p ()
  "Return non-nil if `herdrel' has a live Core connection and event subscription."
  (and herdrel--conn
       (jsonrpc-running-p herdrel--conn)
       herdrel--state
       (integerp (herdrel-state-channel herdrel--state))))

(defun herdrel--cancel-reconnect ()
  "Cancel any pending reconnect timer."
  (when herdrel--reconnect-timer
    (cancel-timer herdrel--reconnect-timer)
    (setq herdrel--reconnect-timer nil)))

(defun herdrel--schedule-reconnect ()
  "Schedule an automatic reconnection attempt with exponential backoff."
  (when (and herdrel-auto-reconnect (not herdrel--manual-disconnect)
             (not herdrel--reconnect-timer))
    (let* ((idx (min herdrel--reconnect-attempt
                     (max 0 (1- (length herdrel-reconnect-delays)))))
           (delay (nth idx herdrel-reconnect-delays)))
      (setq herdrel--reconnect-attempt (1+ herdrel--reconnect-attempt))
      (setq herdrel--reconnect-timer
            (run-with-timer delay nil #'herdrel--attempt-reconnect)))))

(defun herdrel--connect-using-saved ()
  "Connect using previously captured `herdrel--connect-command' and env, if any."
  (if (or herdrel--connect-command herdrel--connect-env)
      (let ((process-environment (copy-sequence process-environment)))
        (dolist (pair herdrel--connect-env)
          (setenv (car pair) (cdr pair)))
        (herdrel-connect herdrel--connect-command))
    (herdrel-connect)))

(defun herdrel--attempt-reconnect ()
  "Timer callback attempting to reconnect to the same Herdr Core target."
  (setq herdrel--reconnect-timer nil)
  (unless (or herdrel--manual-disconnect (herdrel-connected-p))
    (condition-case err
        (progn
          (herdrel--connect-using-saved)
          (message "herdrel: reconnected to Herdr Core"))
      (error
       (message "herdrel: reconnect attempt %d failed (%s)"
                herdrel--reconnect-attempt (error-message-string err))
       (herdrel--schedule-reconnect)))))

(defun herdrel--shutdown-conn ()
  "Clear `herdrel--conn' and shut down the previous RPC connection safely."
  (when herdrel--conn
    (let ((old herdrel--conn))
      (setq herdrel--conn nil)
      (ignore-errors (jsonrpc-shutdown old)))))

(defun herdrel--reattach-buffer (addr buf &optional resumed)
  "Reattach live VT buffer BUF to terminal ADDR preserving its observe mode.
RESUMED overrides `:resumed' (defaults to `(not observe)')."
  (let ((obs (buffer-local-value 'herdrel-vt--observe-p buf)))
    (herdrel-vt-attach herdrel--conn addr
                       :buffer buf :observe obs
                       :resumed (if (eq resumed 'auto) (not obs) resumed)
                       :on-close #'herdrel--on-vt-close)))

(defun herdrel--terminal-attachable-p (rec)
  "Return non-nil when terminal record REC is live and ready to attach."
  (and rec
       (equal (plist-get rec :state) "live")
       (not (member (plist-get rec :reason) '("signaled" "spawn_pending")))))

(defun herdrel--reattach-open-buffers ()
  "Reattach detached live Emacs VT buffers belonging to the current Core.
Skips buffers already attached on the active connection and refuses to
attach buffers whose `herdrel-vt--core-id' belongs to a different Core."
  (let (pairs)
    (maphash (lambda (addr buf)
               (if (buffer-live-p buf) (push (cons addr buf) pairs)
                 (remhash addr herdrel--buffers)))
             herdrel--buffers)
    (dolist (pair pairs)
      (let* ((addr (car pair))
             (buf (cdr pair))
             (buf-core (buffer-local-value 'herdrel-vt--core-id buf))
             (rec (and herdrel--state (herdrel-state-terminal herdrel--state addr))))
        (cond
         ((and (buffer-local-value 'herdrel-vt--channel buf)
               (eq (buffer-local-value 'herdrel-vt--conn buf) herdrel--conn))
          nil)
         ((and buf-core herdrel--core-id (not (equal buf-core herdrel--core-id)))
          (message "herdrel: skipping reattach of %s (buffer belongs to Core %s, connected to %s)"
                   addr buf-core herdrel--core-id))
         ((herdrel--terminal-attachable-p rec)
          (condition-case err
              (herdrel--reattach-buffer addr buf 'auto)
            (error
             (message "herdrel: reattach %s failed: %s"
                      addr (error-message-string err))))))))))

(defun herdrel--final-close-p (reason)
  "Return non-nil if Core's CLOSE payload REASON marks a finished terminal."
  ;; Core sets finished_ms for a final exit but leaves it null for a lost
  ;; program that may restart.  Empty detach acknowledgements lack it too.
  (and (listp reason) (integerp (plist-get reason :finished_ms))))

(defun herdrel--kill-on-exit-p (reason)
  "Return non-nil if Core's CLOSE payload REASON warrants killing the buffer."
  (and (herdrel--final-close-p reason)
       (pcase herdrel-kill-buffer-on-exit
         ('success (and (equal (plist-get reason :reason) "exited")
                        (eql (plist-get reason :exit_code) 0)))
         ('t t))))

(defun herdrel--kill-exited-buffer (buffer conn addr)
  "Kill BUFFER only if still detached from terminal ADDR on CONN."
  (when (and conn (eq conn herdrel--conn)
             (eq buffer (herdrel--live-buffer addr)))
    (with-current-buffer buffer
      (when (and (eq conn herdrel-vt--conn)
                 (equal addr herdrel-vt--address)
                 (not herdrel-vt--channel))
        (kill-buffer buffer)))))

(defun herdrel--on-vt-close (buffer reason)
  "Handle an attach stream closing for BUFFER with REASON.
On final exit, apply `herdrel-kill-buffer-on-exit' after the close hooks.
Otherwise, recover a live terminal after `size_control_lost' or `missed'."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let* ((addr herdrel-vt--address)
             (conn herdrel-vt--conn)
             (lost-sc (equal (and (listp reason) (plist-get reason :reason))
                             "size_control_lost"))
             (after-missed (eq herdrel-vt--reattach-on-close conn)))
        (setq herdrel-vt--reattach-on-close nil)
        (cond
         ((herdrel--kill-on-exit-p reason)
          ;; Finish draining the VT queue and running close hooks first.
          (run-at-time 0 nil #'herdrel--kill-exited-buffer buffer conn addr))
         ((and (or lost-sc after-missed)
               (not (herdrel--final-close-p reason))
               (herdrel-connected-p)
               (eq conn herdrel--conn)
               addr)
          (run-at-time
           0 nil
           (lambda ()
             (when (and (buffer-live-p buffer)
                        (herdrel-connected-p)
                        (eq conn herdrel--conn)
                        (null (buffer-local-value 'herdrel-vt--channel buffer))
                        (or lost-sc
                            (herdrel--terminal-attachable-p
                             (and herdrel--state
                                  (herdrel-state-terminal herdrel--state addr)))))
               (ignore-errors
                 (herdrel--reattach-buffer addr buffer (if lost-sc nil 'auto))))))))))))

(defun herdrel--on-disconnect (conn event)
  "Handle unexpected drop EVENT of the active Core connection CONN."
  (when (eq conn herdrel--conn)
    (setq herdrel--conn nil)
    (run-hooks 'herdrel-ui-refresh-hook)
    (unless herdrel--manual-disconnect
      (message "herdrel: disconnected from Core (%s); will reconnect" event)
      (herdrel--schedule-reconnect))))

;;; State event handlers & foreground `herdr.seen' sync

(defun herdrel--live-buffer (address)
  "Return the live Emacs VT buffer for ADDRESS belonging to the current Core."
  (when-let* ((buf (and address (gethash address herdrel--buffers))))
    (when (buffer-live-p buf)
      (let ((buf-core (buffer-local-value 'herdrel-vt--core-id buf)))
        (when (or (null buf-core)
                  (null herdrel--core-id)
                  (equal buf-core herdrel--core-id))
          buf)))))

(defun herdrel--current-buffer-address ()
  "Return `herdrel-vt--address' for the current buffer if it matches active Core.
Signals `user-error' if the buffer belongs to a different Core instance."
  (when (and (boundp 'herdrel-vt--address) herdrel-vt--address)
    (let ((buf-core (and (boundp 'herdrel-vt--core-id) herdrel-vt--core-id)))
      (when (and buf-core herdrel--core-id (not (equal buf-core herdrel--core-id)))
        (user-error "Buffer %s belongs to Core %s, not active Core %s"
                    (buffer-name) buf-core herdrel--core-id))
      herdrel-vt--address)))

(defun herdrel--on-state-change (state reason detail)
  "React to terminal snapshot or event REASON with DETAIL on STATE."
  (when (eq state herdrel--state)
    (pcase reason
      ('event
       (let* ((type (plist-get detail :type))
              (addr (plist-get detail :terminal))
              ;; Prefer the per-event immutable snapshot so deferred hook
              ;; dispatch never loses intermediate transitions or turn numbers.
              (rec (or (plist-get detail :_record)
                       (and addr (herdrel-state-terminal state addr))))
              (buf (herdrel--live-buffer addr)))
         ;; Sync `default-directory' on foreground/created/restarted.
         (when (and buf rec
                    (member type '("foreground" "created" "restarted")))
           (herdrel-vt-sync-cwd buf (herdrel-terminal-cwd rec)
                                (herdrel-address-machine addr)))
         ;; Keep buffer name & per-agent OSC 52 allowlist synced.
         (when (and buf rec
                    (member type '("foreground" "status" "labels" "created" "restarted")))
           (herdrel-vt-sync-buffer-name buf rec)
           (herdrel-vt-sync-osc52 buf rec))
         ;; Status transition hook.
         (when (and addr rec (member type '("status" "turn" "labels" "created" "restarted")))
           (let ((prev (gethash addr herdrel--last-status))
                 (cur (herdrel-terminal-status-word rec)))
             (unless (equal prev cur)
               (puthash addr cur herdrel--last-status)
               (run-hook-with-args 'herdrel-status-change-hook addr prev cur rec))))
         ;; Clear stale `missed' reattach flag once a terminal finishes.
         (when (and buf rec (equal (plist-get rec :state) "finished"))
           (with-current-buffer buf
             (setq herdrel-vt--reattach-on-close nil)))
         ;; Turn finished: fire hook & mark seen if user is actively viewing it.
         (when (and addr rec (equal type "turn"))
           (let ((turn (plist-get rec :turn)))
             (run-hook-with-args 'herdrel-turn-finished-hook addr turn rec)
             (herdrel-maybe-mark-seen addr)))))
      ((or 'snapshot 'missed)
       (clrhash herdrel--last-status)
       (dolist (rec (herdrel-state-terminals-list state))
         (puthash (plist-get rec :address)
                  (herdrel-terminal-status-word rec)
                  herdrel--last-status)
         (when-let* ((addr (plist-get rec :address))
                     (buf (herdrel--live-buffer addr)))
           (herdrel-vt-sync-cwd buf (herdrel-terminal-cwd rec)
                                (herdrel-address-machine addr))
           (herdrel-vt-sync-buffer-name buf rec)
           (herdrel-vt-sync-osc52 buf rec))))
      ('closed
       (when (and herdrel--conn (not herdrel--manual-disconnect))
         (herdrel--shutdown-conn)
         (message "herdrel: event subscription closed; will reconnect")
         (herdrel--schedule-reconnect))))
    (herdrel--schedule-ui-refresh)))

(defun herdrel--on-doc-change (state name version _machine)
  "Reload cached `herdrel' document NAME at VERSION when STATE matches."
  (when (and (eq state herdrel--state)
             (equal name herdrel-document-name)
             (or (null version) (> version herdrel--doc-version))
             (herdrel-connected-p))
    (herdrel-rpc-async-request
     herdrel--conn 'doc.get (list :name herdrel-document-name)
     :success-fn (lambda (res)
                   (when (eq state herdrel--state)
                     (setq herdrel--doc (plist-get res :value)
                           herdrel--doc-version (or (plist-get res :version) 0))
                     (herdrel--schedule-ui-refresh))))))

(defun herdrel--on-missed (state _seq)
  "Refetch watched documents and recover detached buffers for STATE after `missed'.
Marks currently-attached live buffers for reattach if their old attach stream
subsequently drains and closes while the terminal is still live."
  (when (and (eq state herdrel--state) (herdrel-connected-p))
    (let ((conn herdrel--conn))
      (maphash (lambda (addr buf)
                 (when (and (buffer-live-p buf)
                            (buffer-local-value 'herdrel-vt--channel buf)
                            (eq (buffer-local-value 'herdrel-vt--conn buf) conn)
                            (herdrel--terminal-attachable-p
                             (herdrel-state-terminal state addr)))
                   (with-current-buffer buf
                     (setq herdrel-vt--reattach-on-close conn))))
               herdrel--buffers))
    (run-at-time 0 nil
                 (lambda ()
                   (when (and (eq state herdrel--state) (herdrel-connected-p))
                     (ignore-errors (herdrel-refresh-doc))
                     (ignore-errors (herdrel-refresh-machines))
                     (herdrel--reattach-open-buffers))))))

(defun herdrel--on-terminal-lost (state addr _record)
  "Notify user when kept terminal ADDR on STATE becomes `lost'."
  (when (and (eq state herdrel--state) (herdrel--live-buffer addr))
    (message "herdrel: terminal %s lost; waiting for Core recovery" addr)))

(defun herdrel--on-terminal-restarted (state addr _record)
  "Automatically reattach open buffer for kept terminal ADDR on STATE."
  (when (and (eq state herdrel--state) (herdrel-connected-p))
    (when-let* ((buf (herdrel--live-buffer addr)))
      (run-at-time 0 nil
                   (lambda ()
                     (when (and (eq state herdrel--state) (buffer-live-p buf)
                                (eq (herdrel--live-buffer addr) buf) (herdrel-connected-p))
                       (condition-case err
                           (progn
                             (herdrel--reattach-buffer addr buf 'auto)
                             (message "herdrel: reattached restarted terminal %s" addr))
                         (error (message "herdrel: reattach restarted %s failed: %s"
                                         addr (error-message-string err))))))))))

(defun herdrel--buffer-visible-in-focused-frame-p (buffer)
  "Return non-nil if BUFFER is visibly displayed in an actively focused frame."
  (when (buffer-live-p buffer)
    (seq-some (lambda (win)
                (let ((fr (window-frame win)))
                  (and (frame-live-p fr)
                       (not (eq (frame-focus-state fr) nil)))))
              (get-buffer-window-list buffer nil t))))

(defun herdrel-maybe-mark-seen (address &optional force)
  "Write `herdr.seen=<turn>' for ADDRESS if visibly shown in a focused frame.
Writes at most once per turn unless FORCE is non-nil."
  (when (and (herdrel-connected-p) herdrel--state (stringp address))
    (when-let* ((rec (herdrel-state-terminal herdrel--state address))
                (buf (herdrel--live-buffer address))
                ((or force (herdrel--buffer-visible-in-focused-frame-p buf))))
      (let* ((turn (or (plist-get rec :turn) 0))
             (cur-seen (herdrel-terminal-seen-turn rec))
             (written (gethash address herdrel--seen-written)))
        (when (and (or force (not (eql written turn)))
                   (or (null cur-seen) (> turn cur-seen)))
          (puthash address turn herdrel--seen-written)
          (herdrel-rpc-async-request
           herdrel--conn 'terminal.label
           (list :terminal address
                 :labels (list :herdr.seen (number-to-string turn)))))))))

(defun herdrel--check-visible-seen (&rest _)
  "Check all visibly displayed `herdrel' buffers and mark seen if in foreground."
  (when (and (herdrel-connected-p) herdrel--state)
    (maphash (lambda (addr buf)
               (when (herdrel--buffer-visible-in-focused-frame-p buf)
                 (herdrel-maybe-mark-seen addr)))
             herdrel--buffers)))

(defun herdrel--install-hooks ()
  "Register session hooks once."
  (unless herdrel--hooks-installed
    (setq herdrel--hooks-installed t)
    (add-hook 'herdrel-state-change-hook #'herdrel--on-state-change)
    (add-hook 'herdrel-state-doc-change-hook #'herdrel--on-doc-change)
    (add-hook 'herdrel-state-missed-hook #'herdrel--on-missed)
    (add-hook 'herdrel-state-terminal-lost-hook #'herdrel--on-terminal-lost)
    (add-hook 'herdrel-state-terminal-restarted-hook #'herdrel--on-terminal-restarted)
    (add-function :after after-focus-change-function #'herdrel--check-visible-seen)
    (add-hook 'window-selection-change-functions #'herdrel--check-visible-seen)
    (add-hook 'window-buffer-change-functions #'herdrel--check-visible-seen)))

;;; Public connection entry points

;;;###autoload
(defun herdrel-connect (&optional command)
  "Connect to Herdr Core, subscribe to events, and load groups & machines.
Optional COMMAND overrides `(list (herdrel-transport-find-hc) \"connect\")'."
  (interactive)
  (herdrel--install-hooks)
  (herdrel--cancel-reconnect)
  (setq herdrel--manual-disconnect nil
        herdrel--connect-command command
        herdrel--connect-env (herdrel--snapshot-connect-env))
  (herdrel--shutdown-conn)
  (let ((conn (herdrel-rpc-connect :name "herdrel" :command command
                                   :on-disconnect #'herdrel--on-disconnect))
        (st (herdrel-state-create)))
    (condition-case err
        (herdrel-state-subscribe st conn)
      (error (ignore-errors (jsonrpc-shutdown conn)) (signal (car err) (cdr err))))
    (let ((core-id (plist-get (plist-get (herdrel-rpc-hello-result conn) :core) :id)))
      (unless (equal core-id herdrel--core-id)
        (clrhash herdrel--seen-written)
        (setq herdrel--doc nil
              herdrel--doc-version 0
              herdrel--machines nil))
      (setq herdrel--conn conn
            herdrel--state st
            herdrel--core-id core-id
            herdrel--reconnect-attempt 0))
    (herdrel--on-state-change st 'snapshot (herdrel-state-seq st))
    (ignore-errors (herdrel-refresh-machines))
    (ignore-errors (herdrel-refresh-doc))
    (herdrel--reattach-open-buffers)
    (run-hooks 'herdrel-ui-refresh-hook)
    conn))

;;;###autoload
(defun herdrel-disconnect ()
  "Explicitly disconnect from Herdr Core (Core terminals keep running)."
  (interactive)
  (setq herdrel--manual-disconnect t)
  (herdrel--cancel-reconnect)
  (when herdrel--state
    (ignore-errors (herdrel-state-unsubscribe herdrel--state)))
  (herdrel--shutdown-conn)
  (setq herdrel--state nil
        herdrel--core-id nil
        herdrel--connect-command nil
        herdrel--connect-env nil
        herdrel--doc nil
        herdrel--doc-version 0
        herdrel--machines nil)
  (run-hooks 'herdrel-ui-refresh-hook))

(defun herdrel-ensure-connected ()
  "Ensure a live Core connection exists, reconnecting with saved target if any."
  (unless (herdrel-connected-p)
    (herdrel--connect-using-saved))
  herdrel--conn)

;;; Documents & Logical Groups (`herdrel` document)

(defun herdrel-refresh-doc ()
  "Fetch the latest `herdrel' logical-group document from Core."
  (when (herdrel-connected-p)
    (let ((res (herdrel-state-doc-get herdrel--conn herdrel-document-name)))
      (setq herdrel--doc (plist-get res :value)
            herdrel--doc-version (or (plist-get res :version) 0))
      (run-hooks 'herdrel-ui-refresh-hook)
      herdrel--doc)))

(defun herdrel-groups ()
  "Return list of group plists `(:name STRING :terminals VECTOR)' from cached doc."
  (let ((gs (plist-get herdrel--doc :groups)))
    (if (sequencep gs) (append gs nil) nil)))

(defun herdrel-group-names ()
  "Return list of logical group names."
  (mapcar (lambda (g) (plist-get g :name)) (herdrel-groups)))

(defun herdrel--update-doc (transform-fn)
  "Apply TRANSFORM-FN to the `herdrel' document via CAS and update local cache."
  (herdrel-ensure-connected)
  (let ((res (herdrel-state-doc-cas-update
              herdrel--conn herdrel-document-name
              (lambda (cur)
                (funcall transform-fn (or cur '(:groups [])))))))
    (setq herdrel--doc (plist-get res :value)
          herdrel--doc-version (plist-get res :version))
    (run-hooks 'herdrel-ui-refresh-hook)
    herdrel--doc))

(defun herdrel-group-create (name)
  "Create logical group NAME in the `herdrel' Core document if absent."
  (when (or (not (stringp name)) (string-empty-p (string-trim name)))
    (user-error "Group name cannot be empty"))
  (let ((clean (string-trim name)))
    (herdrel--update-doc
     (lambda (doc)
       (let ((groups (append (plist-get doc :groups) nil)))
         (unless (seq-some (lambda (g) (equal (plist-get g :name) clean)) groups)
           (setq groups (append groups (list (list :name clean :terminals [])))))
         (list :groups (vconcat groups)))))))

(defun herdrel--relabel-group (old-name new-value)
  "Set `herdrel.group' to NEW-VALUE on all live terminals labeled OLD-NAME."
  (when herdrel--state
    (dolist (rec (herdrel-state-terminals-list herdrel--state t))
      (when (equal (herdrel-state-label rec "herdrel.group") old-name)
        (herdrel-rpc-async-request
         herdrel--conn 'terminal.label
         (list :terminal (plist-get rec :address)
               :labels (list :herdrel.group new-value)))))))

(defun herdrel-group-rename (old-name new-name)
  "Rename logical group OLD-NAME to NEW-NAME and update matching terminal labels."
  (let ((clean (string-trim new-name)))
    (when (string-empty-p clean)
      (user-error "New group name cannot be empty"))
    (herdrel--update-doc
     (lambda (doc)
       (list :groups
             (vconcat (mapcar (lambda (g)
                                (if (equal (plist-get g :name) old-name)
                                    (list :name clean :terminals (plist-get g :terminals))
                                  g))
                              (append (plist-get doc :groups) nil))))))
    (herdrel--relabel-group old-name clean)))

(defun herdrel-group-delete (name)
  "Remove logical group NAME from the `herdrel' document (terminals keep running)."
  (herdrel--update-doc
   (lambda (doc)
     (list :groups
           (vconcat (seq-remove (lambda (g) (equal (plist-get g :name) name))
                                (append (plist-get doc :groups) nil))))))
  (herdrel--relabel-group name ""))

(defun herdrel-terminal-set-group (address group)
  "Assign terminal ADDRESS to logical GROUP.
Pass nil or an empty string to remove the group.
Writes the authoritative `herdrel' document via CAS first and only updates
the derived `herdrel.group' label after the document write succeeds."
  (herdrel-ensure-connected)
  (let ((clean (and (stringp group) (string-trim group))))
    (when (and clean (string-empty-p clean)) (setq clean nil))
    (herdrel--update-doc
     (lambda (doc)
       (let* ((found nil)
              (groups
               (mapcar
                (lambda (g)
                  (let* ((gname (plist-get g :name))
                         (terms (seq-remove (lambda (a) (equal a address))
                                            (append (plist-get g :terminals) nil))))
                    (when (and clean (equal gname clean))
                      (setq found t
                            terms (append terms (list address))))
                    (list :name gname :terminals (vconcat terms))))
                (append (plist-get doc :groups) nil))))
         (when (and clean (not found))
           (setq groups (append groups (list (list :name clean :terminals (vector address))))))
         (list :groups (vconcat groups)))))
    (herdrel-rpc-async-request
     herdrel--conn 'terminal.label
     (list :terminal address
           :labels (list :herdrel.group (or clean ""))))))

;;; Terminal operations

(defun herdrel--on-terminal-buffer-kill ()
  "Remove current terminal buffer from `herdrel--buffers' when killed."
  (when (and herdrel-vt--address
             (eq (gethash herdrel-vt--address herdrel--buffers) (current-buffer)))
    (remhash herdrel-vt--address herdrel--buffers)))

(defun herdrel--dismiss-popup-frame ()
  "Delete the selected frame if it is a `herdrel' popup child-frame.
Returns non-nil when a popup child-frame was dismissed and its parent
frame was refocused."
  (let* ((fr (selected-frame))
         (parent (and (frame-live-p fr)
                      (frame-parameter fr 'herdrel-popup)
                      (frame-parent fr))))
    (when (and parent (frame-live-p parent))
      (delete-frame fr)
      (select-frame-set-input-focus parent)
      t)))

(cl-defun herdrel-open-terminal (address &key observe resumed display-action)
  "Open or attach to Core terminal ADDRESS and display via `pop-to-buffer'.
OBSERVE attaches read-only without sizing; RESUMED joins passively without
claiming size control; DISPLAY-ACTION overrides `herdrel-open-terminal-display'.
Returns the terminal buffer."
  (herdrel-ensure-connected)
  (herdrel--dismiss-popup-frame)
  (let* ((existing (herdrel--live-buffer address))
         (already-visible (and existing (get-buffer-window existing t)))
         (reuse (and existing
                     (buffer-local-value 'herdrel-vt--channel existing)
                     (eq (buffer-local-value 'herdrel-vt--conn existing) herdrel--conn)
                     (eq (buffer-local-value 'herdrel-vt--observe-p existing) (and observe t))))
         (buf (if reuse existing
                (let* ((sz (herdrel-vt-window-grid-size (selected-window)))
                       (new-buf (herdrel-vt-attach
                                 herdrel--conn address
                                 :buffer existing
                                 :cols (or (car sz) 80) :rows (or (cdr sz) 24)
                                 :observe observe :resumed resumed
                                 :on-close #'herdrel--on-vt-close)))
                  (puthash address new-buf herdrel--buffers)
                  (with-current-buffer new-buf
                    (add-hook 'kill-buffer-hook #'herdrel--on-terminal-buffer-kill nil t))
                  new-buf)))
         (action (or display-action
                     (unless (eq herdrel-open-terminal-display 'default)
                       '((display-buffer-reuse-window
                          display-buffer-same-window
                          display-buffer-use-some-window)
                         (reusable-frames . visible)))))
         (win (progn
                (pop-to-buffer buf action)
                (selected-window))))
    (when (and (eq herdrel-open-terminal-display 'fullscreen)
               (not already-visible) (null display-action)
               (window-live-p win) (eq (window-buffer win) buf)
               (not (window-parameter win 'window-side)))
      (delete-other-windows win))
    (unless observe
      (herdrel-vt-sync-focus buf)
      (herdrel-maybe-mark-seen address))
    buf))

(cl-defun herdrel-create-terminal (&key argv line cwd name group on task
                                        (keep t) display-action)
  "Create a new Core terminal, attach to it, and display via `pop-to-buffer'.
ARGV or LINE sets the command, CWD working directory, NAME terminal name,
GROUP logical group, ON remote machine, TASK initial text, KEEP (default t)
process retention, and DISPLAY-ACTION placement.  Returns (ADDRESS . BUF)."
  (herdrel-vt-ensure-ghostel)
  (herdrel-ensure-connected)
  (let* ((sz (herdrel-vt-window-grid-size (selected-window)))
         (facts (herdrel-vt-collect-facts (selected-frame)))
         (env (copy-sequence herdrel-default-env))
         (bg (and (listp facts) (plist-get facts :bg)))
         (clean-name (and (stringp name) (let ((s (string-trim name)))
                                           (unless (string-empty-p s) s))))
         (labels (list :herdrel.client "emacs" :herdr.seen "0"))
         (params (list :env (if (and bg (not (plist-member env :COLORFGBG)))
                                (plist-put env :COLORFGBG
                                           (if (herdrel-color-light-p bg) "0;15" "15;0"))
                              env)
                       :keep (if keep t :json-false)
                       :size (list :cols (or (car sz) 80) :rows (or (cdr sz) 24))
                       :display facts)))
    (when clean-name
      (setq labels (plist-put labels :herdrel.name clean-name)
            params (plist-put params :name clean-name)))
    (setq params (plist-put params :labels labels))
    (cond (argv (setq params (plist-put params :argv (vconcat argv))))
          ((and (stringp line) (not (string-empty-p line)))
           (setq params (plist-put params :line line))))
    (when (and (stringp cwd) (not (string-empty-p cwd)))
      (setq params (plist-put params :cwd (expand-file-name cwd))))
    (when (and (stringp on) (not (string-empty-p on)))
      (setq params (plist-put params :on on)))
    (let* ((res (herdrel-rpc-request herdrel--conn 'terminal.run params))
           (addr (or (and (stringp (plist-get res :address)) (plist-get res :address))
                     (error "Herdrel: terminal.run returned no address: %S" res))))
      (when (and (stringp group) (not (string-empty-p (string-trim group))))
        (ignore-errors (herdrel-terminal-set-group addr group)))
      (let ((buf (herdrel-open-terminal addr :display-action display-action)))
        (when (and (stringp task) (not (string-empty-p task)))
          (herdrel-send-text addr task))
        (cons addr buf)))))

(defun herdrel--rpc (method &optional params timeout)
  "Ensure Core connection and invoke JSON-RPC METHOD with PARAMS and TIMEOUT."
  (herdrel-ensure-connected)
  (herdrel-rpc-request herdrel--conn method params timeout))

(defun herdrel--machine-rpc (method params &optional timeout)
  "Invoke machine RPC METHOD with PARAMS/TIMEOUT and refresh machine list."
  (prog1 (herdrel--rpc method params timeout)
    (ignore-errors (herdrel-refresh-machines))))

(defun herdrel-list-templates ()
  "Return list of `TemplateInfo' plists from Core `templates.list'."
  (append (plist-get (herdrel--rpc 'templates.list) :templates) nil))

(defun herdrel-send-text (address text &optional force)
  "Send TEXT to Core terminal ADDRESS via `terminal.send'.
When FORCE is non-nil, pass `:force t' to bypass busy-input guards."
  (let ((params (list :terminal address :text text)))
    (when force (setq params (plist-put params :force t)))
    (herdrel--rpc 'terminal.send params)))

(defun herdrel-interrupt-terminal (address)
  "Send an interrupt signal to Core terminal ADDRESS."
  (herdrel--rpc 'terminal.interrupt (list :terminal address)))

(defun herdrel-kill-terminal (address)
  "Explicitly terminate Core terminal ADDRESS (ending its program)."
  (herdrel--rpc 'terminal.kill (list :terminal address)))

(defun herdrel-remove-terminal (address)
  "Remove finished terminal record ADDRESS from Core."
  (herdrel--rpc 'terminal.rm (list :terminal address)))

(defun herdrel-rename-terminal (address new-name)
  "Set display name label `herdrel.name' to NEW-NAME for terminal ADDRESS."
  (herdrel--rpc 'terminal.label
                (list :terminal address :labels (list :herdrel.name (or new-name "")))))

(defun herdrel-mark-unread (address)
  "Mark terminal ADDRESS unread by writing `herdr.seen=<turn - 1>'."
  (herdrel-ensure-connected)
  (let* ((rec (and herdrel--state (herdrel-state-terminal herdrel--state address)))
         (turn (or (plist-get rec :turn) 0)))
    (when (<= turn 0)
      (user-error "Terminal %s has no completed turn to mark unread" address))
    (puthash address (1- turn) herdrel--seen-written)
    (herdrel--rpc 'terminal.label
                  (list :terminal address
                        :labels (list :herdr.seen (number-to-string (1- turn)))))))

(defun herdrel-set-pinned (address pinned)
  "Pin (PINNED non-nil -> `herdr.pinned=1') or unpin (`herdr.pinned=') ADDRESS."
  (herdrel--rpc 'terminal.label
                (list :terminal address :labels (list :herdr.pinned (if pinned "1" "")))))

;;; Remote machine operations

(defun herdrel-refresh-machines ()
  "Fetch the latest `machine.list' from Core."
  (setq herdrel--machines (append (plist-get (herdrel--rpc 'machine.list) :machines) nil))
  (run-hooks 'herdrel-ui-refresh-hook)
  herdrel--machines)

(cl-defun herdrel-add-machine (target &key name via session temporary)
  "Register a remote machine TARGET in Core via `machine.add'.
Optional keywords set display NAME, SSH jump host VIA, remote Core SESSION,
and whether the machine entry is TEMPORARY."
  (let ((params (list :target target)))
    (dolist (pair (list (cons :name name) (cons :via via) (cons :session session)))
      (when (and (stringp (cdr pair)) (not (string-empty-p (cdr pair))))
        (setq params (plist-put params (car pair) (cdr pair)))))
    (when temporary (setq params (plist-put params :temporary t)))
    (herdrel--machine-rpc 'machine.add params 30)))

(defun herdrel-connect-machine (machine)
  "Reconnect remote MACHINE via `machine.connect'."
  (herdrel--machine-rpc 'machine.connect (list :machine machine) 30))

(defun herdrel-rename-machine (machine new-name)
  "Rename remote MACHINE to NEW-NAME via `machine.rename'."
  (herdrel--machine-rpc 'machine.rename (list :machine machine :new_name new-name)))

(defun herdrel-remove-machine (machine)
  "Forget remote MACHINE via `machine.rm' (remote programs keep running)."
  (herdrel--machine-rpc 'machine.rm (list :machine machine)))

;;; Remote file & diff helpers (via Core `file.read` and `machine.exec`)

(cl-defun herdrel-read-file-via-core (path &key machine cwd offset limit)
  "Read file PATH through Core `file.read'.
Optional keywords MACHINE selects a remote host, CWD resolves relative
paths, OFFSET sets the starting byte offset, and LIMIT caps bytes read."
  (let ((params (list :path path)))
    (dolist (pair (list (cons :on machine) (cons :cwd cwd)
                        (cons :offset offset) (cons :limit limit)))
      (when (cdr pair) (setq params (plist-put params (car pair) (cdr pair)))))
    (herdrel--rpc 'file.read params)))

(cl-defun herdrel-exec-via-core (argv &key machine cwd (timeout 15))
  "Execute ARGV via Core `machine.exec' and return decoded stdout/stderr plist.
Optional keywords MACHINE targets a remote host, CWD sets the working
directory, and TIMEOUT sets execution timeout in seconds (default 15)."
  (let ((params (list :argv (vconcat argv))))
    (dolist (pair (list (cons :on machine) (cons :cwd cwd) (cons :timeout timeout)))
      (when (cdr pair) (setq params (plist-put params (car pair) (cdr pair)))))
    (let ((res (herdrel--rpc 'machine.exec params (or timeout 15))))
      (list :code (plist-get res :code)
            :signal (plist-get res :signal)
            :stdout (decode-coding-string
                     (base64-decode-string (or (plist-get res :stdout) ""))
                     'utf-8)
            :stderr (decode-coding-string
                     (base64-decode-string (or (plist-get res :stderr) ""))
                     'utf-8)
            :truncated (plist-get res :truncated)
            :timed_out (plist-get res :timed_out)))))

(provide 'herdrel-session)
;;; herdrel-session.el ends here
