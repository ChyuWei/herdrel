;;; herdrel-commands.el --- General commands and minibuffer readers -*- lexical-binding: t; -*-

;; Copyright (C) 2026
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; General commands, buffer context and minibuffer readers.
;; Interactive forms resolve the target before leaving a popup.  Explicit
;; Lisp arguments bypass selection.  The overview UI supplies launch defaults.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'diff-mode)
(require 'tabulated-list)
(require 'herdrel-core)

(defcustom herdrel-run-inherit-machine t
  "When non-nil, interactive `herdrel-run' inherits the buffer's machine.
Use the terminal address in Herdrel buffers.  In other remote buffers,
match the TRAMP prefix against `herdrel-machine-tramp-alist' and prompt
if the match is missing or ambiguous.  Overviews use the active grouping
or machine row instead.  A prefix argument always prompts for a machine.
Lisp calls use their MACHINE argument."
  :type 'boolean
  :group 'herdrel)

;;; Current buffer context

;;;###autoload
(defun herdrel-terminal-at-point ()
  "Return the terminal address on the current Agents or List row.
Include sub-agent rows.  Return nil on headings, blank lines and in
other buffers.  For the current VT buffer use `herdrel-current-terminal'."
  (when (derived-mode-p 'herdrel-agents-mode)
    (get-text-property (line-beginning-position) 'herdrel-address)))

(defun herdrel--agents-grouped-by-p (field)
  "Return non-nil when the Agents overview is grouped by FIELD."
  (and (derived-mode-p 'herdrel-agents-mode)
       (eq (bound-and-true-p herdrel-agents--sort) field)))

;;;###autoload
(defun herdrel-machine-at-point ()
  "Return the launch machine on a Machines row or in Agents by machine.
Return a remote name, the symbol `local' for a known local target,
or nil if the row or heading supplies no machine."
  (cond
   ((derived-mode-p 'herdrel-machines-mode)
    (tabulated-list-get-id (line-beginning-position)))
   ((herdrel--agents-grouped-by-p 'machine)
    (if-let* ((address (herdrel-terminal-at-point)))
        (or (herdrel-address-machine address) 'local)
      (get-text-property (line-beginning-position) 'herdrel-agents-target)))))

;;;###autoload
(defun herdrel-group-at-point ()
  "Return the launch group on an Agents row or heading grouped by group.
Return nil for ungrouped terminals and outside this grouping."
  (when (herdrel--agents-grouped-by-p 'group)
    (if-let* ((address (herdrel-terminal-at-point)))
        (when-let* ((record (car (herdrel-terminals :address address))))
          (herdrel-terminal-field record 'group))
      (get-text-property (line-beginning-position) 'herdrel-agents-target))))

(defun herdrel-current-terminal ()
  "Return the current VT buffer's terminal address, or nil.
Signal a user error if the buffer belongs to another Core."
  (herdrel--current-buffer-address))

(defun herdrel--tramp-machine (prefix)
  "Return the unique machine mapped to TRAMP PREFIX, or nil."
  (let ((matches
         (cl-loop for (machine . target) in herdrel-machine-tramp-alist
                  when (and (herdrel--nonempty machine)
                            (stringp target)
                            (equal prefix (string-remove-suffix "/" target)))
                  collect machine)))
    (when (length= (delete-dups matches) 1)
      (car matches))))

(defun herdrel-current-machine ()
  "Return the current machine name, the symbol `local', or nil if unknown.
A VT address takes precedence over `default-directory'.  A TRAMP prefix
must identify exactly one machine in `herdrel-machine-tramp-alist'."
  (if-let* ((address (herdrel-current-terminal)))
      (or (herdrel-address-machine address) 'local)
    (if-let* ((prefix (file-remote-p default-directory)))
        (herdrel--tramp-machine prefix)
      'local)))

(defun herdrel-current-directory ()
  "Return the current directory as a path on the target machine.
In a VT buffer, use the cached foreground or launch directory, or nil
if neither is known.  Else use `default-directory' without a TRAMP prefix."
  (if-let* ((address (herdrel-current-terminal)))
      (herdrel-terminal-field (car (herdrel-terminals :address address)) 'cwd)
    (or (file-remote-p default-directory 'localname) default-directory)))

;;; Launch prompts

(defun herdrel-read-machine (&optional prompt remote-only)
  "Read a Core machine with PROMPT, returning nil for local execution.
With REMOTE-ONLY, require an existing remote machine."
  (let* ((machines (herdrel-refresh-machines))
         (names (mapcar (lambda (m) (plist-get m :name)) machines))
         (choices (if remote-only names (cons "" names)))
         (label (or prompt (if remote-only "Machine: " "Machine (empty for local): ")))
         (name (herdrel--nonempty (completing-read label choices nil t))))
    (when (and remote-only (not name))
      (user-error "Select a remote machine"))
    name))

(defun herdrel-read-group (&optional prompt require-match)
  "Read a logical group with PROMPT, returning an empty string for no group.
With REQUIRE-MATCH, offer only existing groups."
  (herdrel-ensure-connected)
  (let ((names (herdrel-group-names)))
    (completing-read (or prompt "Group (optional): ")
                     (if require-match names (cons "" names)) nil require-match)))

(defun herdrel-read-directory (&optional machine)
  "Read a working directory for MACHINE.
For a remote name, return the path as entered or nil for empty input.
For nil or `local', select an existing local directory."
  (if (stringp machine)
      (herdrel--nonempty
       (read-string (format "Working directory on %s (optional): " machine)))
    (read-directory-name "Working directory: "
                         (if (file-remote-p default-directory)
                             (expand-file-name "~/")
                           default-directory)
                         nil t)))

(defun herdrel-read-command (&optional machine)
  "Read a command for MACHINE, returning nil for the default shell."
  (herdrel--nonempty
   (read-string (if (stringp machine)
                    (format "Command on %s (empty for default shell): " machine)
                  "Command (empty for default shell): "))))

;;; Template selection

(defun herdrel--valid-templates ()
  "Return usable Core templates or signal a user error."
  (or (seq-remove (lambda (tpl) (plist-get tpl :error)) (herdrel-list-templates))
      (user-error "No valid Herdr Core templates found")))

(defun herdrel-read-template (&optional prompt templates)
  "Read a template name with PROMPT from TEMPLATES or valid Core templates."
  (let* ((descriptions (make-hash-table :test #'equal))
         (names (mapcar (lambda (tpl)
                          (let ((name (plist-get tpl :name)))
                            (puthash name (plist-get tpl :description) descriptions)
                            name))
                        (or templates (herdrel--valid-templates))))
         (completion-extra-properties
          (list :annotation-function
                (lambda (cand)
                  (when-let* ((desc (gethash cand descriptions)))
                    (format "  %s" (propertize desc 'face 'shadow)))))))
    (completing-read (or prompt "Template: ") names nil t)))

;;; Shared terminal faces

(defface herdrel-status-blocked
  '((t :inherit error :weight bold))
  "Face for `blocked' or `error' OSC 7501 status."
  :group 'herdrel)

(defface herdrel-status-working
  '((t :inherit warning :weight bold))
  "Face for `working' OSC 7501 status."
  :group 'herdrel)

(defface herdrel-status-done
  '((t :inherit success :weight bold))
  "Face for unread `done' status (`turn > herdr.seen')."
  :group 'herdrel)

(defface herdrel-status-idle
  '((t :inherit shadow))
  "Face for `idle' or finished terminal status."
  :group 'herdrel)

(defface herdrel-pinned
  '((t :inherit font-lock-keyword-face :weight bold))
  "Face for pinned terminal marker."
  :group 'herdrel)

;;; Terminal field shortcuts and presentation

(defun herdrel-terminal-group (record)
  "Return the logical group of RECORD."
  (herdrel-terminal-field record 'group))

(defun herdrel-terminal-cwd (record)
  "Return the foreground directory of RECORD or its launch directory."
  (herdrel-terminal-field record 'cwd))

(defun herdrel-terminal-raw-status (record)
  "Return the raw OSC 7501 status of RECORD."
  (herdrel-terminal-field record 'raw-status))

(defun herdrel-terminal-seen-turn (record)
  "Return the last seen turn of RECORD, or nil if unknown."
  (herdrel-terminal-field record 'seen-turn))

(defun herdrel-terminal-status-word (record)
  "Return the derived status of RECORD."
  (herdrel-terminal-field record 'status))

(defun herdrel-terminal-pinned-p (record)
  "Return non-nil if RECORD is pinned."
  (herdrel-terminal-field record 'pinned))

(defun herdrel-terminal-unread-p (record)
  "Return non-nil if RECORD has an unread completion."
  (herdrel-terminal-field record 'unread))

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
  (or (herdrel-terminal-field record 'name)
      (herdrel-terminal-field record 'title)
      (plist-get record :address)
      ""))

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

;;; Terminal ordering and completion

(defun herdrel--format-status (record)
  "Return a propertized status string for terminal RECORD."
  (let* ((state (plist-get record :state))
         (reason (plist-get record :reason))
         (word (herdrel-terminal-status-word record))
         (turn (or (plist-get record :turn) 0)))
    (pcase-let ((`(,txt . ,face)
                 (cond
                  ((equal state "finished")
                   (cons (format "fin:%s" (or reason "exit")) 'herdrel-status-idle))
                  ((equal reason "signaled") (cons "lost" 'herdrel-status-blocked))
                  ((equal reason "spawn_pending") (cons "spawning" 'herdrel-status-working))
                  ((member word '("blocked" "error")) (cons word 'herdrel-status-blocked))
                  ((equal word "working") (cons "working" 'herdrel-status-working))
                  ((equal word "done") (cons (format "done#%d" turn) 'herdrel-status-done))
                  ((herdrel--nonempty word) (cons word 'herdrel-status-idle))
                  (t (cons "live" 'herdrel-status-idle)))))
      (propertize txt 'face face))))

(defun herdrel--sort-key (record)
  "Return numeric priority key for sorting RECORD (pinned & urgent first)."
  (+ (if (herdrel-terminal-pinned-p record) 0 100)
     (if (equal (plist-get record :state) "live") 0 10)
     (pcase (herdrel-terminal-status-word record)
       ((or "blocked" "error") 0)
       ("done" 1)
       ("working" 2)
       (_ 3))))

(defun herdrel--ordered-terminals (&optional live-only group-filter status-filter)
  "Return sorted terminal records, placing sub-agents under parents.
When LIVE-ONLY is non-nil, include only live terminals.  Optional
GROUP-FILTER and STATUS-FILTER restrict results by group or status word."
  (let* ((all (herdrel-terminals :live live-only))
         (filtered
          (seq-filter
           (lambda (r)
             (and (or (null group-filter)
                      (equal (herdrel-terminal-group r) group-filter))
                  (or (null status-filter)
                      (equal (herdrel-terminal-status-word r) status-filter))))
           all)))
    ;; Preserve the original reverse snapshot order for equal priorities.
    (herdrel--terminal-tree
     (seq-sort-by #'herdrel--sort-key #'< (reverse filtered)))))

(defun herdrel--terminal-tree (records)
  "Return (RECORD . DEPTH) pairs in RECORDS order among siblings."
  (let ((by-addr (make-hash-table :test #'equal))
        (children (make-hash-table :test #'equal))
        roots result)
    (dolist (r records) (puthash (plist-get r :address) r by-addr))
    (dolist (r (reverse records))
      (let ((parent (herdrel-normalize-parent (plist-get r :parent))))
        (if (and parent (gethash parent by-addr))
            (push r (gethash parent children))
          (push r roots))))
    (cl-labels ((walk (rec depth)
                  (push (cons rec depth) result)
                  (dolist (k (gethash (plist-get rec :address) children))
                    (walk k (1+ depth)))))
      (dolist (r roots) (walk r 0)))
    (nreverse result)))

;;; Rich `completion-metadata' for `completing-read'

(defun herdrel--completion-group (record)
  "Return the completion group label for terminal RECORD."
  (or (herdrel-terminal-group record)
      (when-let* ((machine (herdrel-terminal-field record 'machine)))
        (format "Machine: %s" machine))
      "Ungrouped"))

(defun herdrel--terminal-table (candidates records &optional affix)
  "Complete CANDIDATES in order, using RECORDS for groups and optional AFFIX."
  (lambda (string pred action)
    (if (eq action 'metadata)
        `(metadata
          (category . herdrel-terminal)
          (display-sort-function . identity)
          (group-function
           . ,(lambda (cand transform)
                (if transform cand
                  (herdrel--completion-group (gethash cand records)))))
          ,@(when affix `((affixation-function . ,affix))))
      ;; Switch also indexes bare addresses for exact minibuffer input.
      (if (and (eq action 'lambda) (gethash string records))
          (or (null pred) (funcall pred string))
        (complete-with-action action candidates string pred)))))

(defun herdrel--completion-table (records)
  "Build a `completing-read' table from RECORDS with `herdrel-terminal' metadata."
  (let ((by-addr (make-hash-table :test #'equal))
        (cands nil))
    (dolist (pair records)
      (let* ((rec (if (consp pair) (car pair) pair))
             (addr (plist-get rec :address)))
        (puthash addr rec by-addr)
        (push addr cands)))
    (herdrel--terminal-table
     (nreverse cands) by-addr
     (lambda (candidates)
       (mapcar
        (lambda (cand)
          (let* ((rec (gethash cand by-addr))
                 (pin (if (and rec (herdrel-terminal-pinned-p rec))
                          (propertize "★ " 'face 'herdrel-pinned)
                        "  "))
                 (st (if rec (herdrel--format-status rec) ""))
                 (name (if rec (herdrel-terminal-display-name rec) ""))
                 (cwd (if rec (abbreviate-file-name (or (herdrel-terminal-cwd rec) "")) ""))
                 (suffix (format "  %-10s  %-22s  %s" st
                                 (if (equal name cand) "" name)
                                 (propertize cwd 'face 'shadow))))
            (list cand pin suffix)))
        candidates)))))

(defun herdrel-read-terminal (&optional prompt live-only)
  "Prompt user for a Core terminal address with rich completion metadata.
Optional PROMPT customizes the minibuffer prompt; LIVE-ONLY restricts
candidates to live terminals."
  (herdrel-ensure-connected)
  (let ((ordered (herdrel--ordered-terminals live-only)))
    (unless ordered
      (user-error "No matching Herdr Core terminals"))
    (completing-read (or prompt "Herdr terminal: ")
                     (herdrel--completion-table ordered)
                     nil t)))

;;; Interactive target selection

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

(defun herdrel--current-or-read-terminal (&optional prompt live-only leave-popup)
  "Use the overview row, current VT or completion with PROMPT and LIVE-ONLY.
Leave a Herdrel popup before completion or when LEAVE-POPUP is non-nil."
  (let ((address (or (herdrel-terminal-at-point) (herdrel-current-terminal))))
    (when (or leave-popup (not address))
      (herdrel--dismiss-popup-frame))
    (or address (herdrel-read-terminal (or prompt "Terminal: ") live-only))))

(autoload 'herdrel-ui--read-switch "herdrel-ui")

(defun herdrel--read-open-target (prompt &optional switch)
  "Use the overview row or ask with PROMPT, even when switching from a VT.
With SWITCH, use the searchable column picker."
  (let ((address (herdrel-terminal-at-point)))
    (herdrel--dismiss-popup-frame)
    (or address
        (if switch
            (progn
              (herdrel-ensure-connected)
              (herdrel-ui--read-switch prompt (herdrel--ordered-terminals t)))
          (herdrel-read-terminal prompt t)))))

(defun herdrel--current-or-read-machine (prompt)
  "Use the selected Machines row or prompt for a remote machine with PROMPT."
  (or (and (derived-mode-p 'herdrel-machines-mode)
           (herdrel-machine-at-point))
      (herdrel-read-machine prompt t)))

;;; Switching, navigation and attention

;;;###autoload
(defun herdrel-switch (address)
  "Switch to terminal ADDRESS from the selected row or completion."
  (interactive (list (herdrel--read-open-target "Switch to Herdr terminal: " t)))
  (herdrel-open-terminal address))

;;;###autoload
(defun herdrel-attach (address &optional resumed)
  "Attach to Core terminal ADDRESS (with prefix arg RESUMED, join passively)."
  (interactive (list (herdrel--read-open-target "Attach terminal: ")
                     current-prefix-arg))
  (herdrel-open-terminal address :resumed (and resumed t)))

;;;###autoload
(defun herdrel-observe (address)
  "Open Core terminal ADDRESS in read-only observe mode (never takes size)."
  (interactive (list (herdrel--read-open-target "Observe terminal: ")))
  (herdrel-open-terminal address :observe t))

;;;###autoload
(defun herdrel-next-attention ()
  "Jump to the next live terminal needing attention (blocked/error > unread done)."
  (interactive)
  (herdrel-ensure-connected)
  (let* ((cur (or (herdrel-terminal-at-point) (herdrel-current-terminal)))
         (cands (seq-filter (lambda (pair) (herdrel-terminal-attention-rank (car pair)))
                            (herdrel--ordered-terminals t)))
         (addrs (mapcar (lambda (p) (plist-get (car p) :address))
                        (sort cands (lambda (a b)
                                      (< (herdrel-terminal-attention-rank (car a))
                                         (herdrel-terminal-attention-rank (car b))))))))
    (unless addrs (user-error "No Herdr terminals currently need attention"))
    (let ((pos (and cur (seq-position addrs cur #'equal))))
      (herdrel--dismiss-popup-frame)
      (herdrel-open-terminal
       (if (and pos (< (1+ pos) (length addrs)))
           (nth (1+ pos) addrs)
         (car addrs))))))

(defun herdrel--cycle (delta)
  "Cycle through live Core terminals by DELTA (+1 or -1)."
  (herdrel-ensure-connected)
  (let* ((addrs (mapcar (lambda (p) (plist-get (car p) :address))
                        (herdrel--ordered-terminals t)))
         (n (length addrs)))
    (when (zerop n) (user-error "No live Herdr terminals"))
    (let* ((cur (or (herdrel-terminal-at-point) (herdrel-current-terminal)))
           (idx (or (and cur (seq-position addrs cur #'equal)) -1)))
      (herdrel--dismiss-popup-frame)
      (herdrel-open-terminal (nth (mod (+ idx delta) n) addrs)))))

;;;###autoload
(defun herdrel-next ()
  "Switch to the next live Herdr terminal."
  (interactive)
  (herdrel--cycle 1))

;;;###autoload
(defun herdrel-prev ()
  "Switch to the previous live Herdr terminal."
  (interactive)
  (herdrel--cycle -1))

;;; Launch and duplication

(defun herdrel--run-machine ()
  "Resolve the launch machine outside overviews, asking if ambiguous."
  (when herdrel-run-inherit-machine
    (pcase (herdrel-current-machine)
      ('local nil)
      ('nil (herdrel-read-machine))
      (machine machine))))

;;;###autoload
(cl-defun herdrel-read-run-args
    (&key (machine nil machine-p) (group nil group-p)
          (cwd nil cwd-p) (line nil line-p) (prompt-all current-prefix-arg))
  "Return (MACHINE GROUP CWD LINE) for `herdrel-run' without launching.
Supplied keywords skip their prompts, including explicit nil values.
For MACHINE, nil and `local' both mean local execution.  Omitted fields
follow the interactive launch defaults.  PROMPT-ALL defaults to the
current prefix argument and disables inference for omitted fields.
Capture overview defaults before dismissing a Herdrel popup."
  (let* ((agents (derived-mode-p 'herdrel-agents-mode))
         (machines (derived-mode-p 'herdrel-machines-mode))
         (overview (or agents machines))
         (target (cond (machine-p (or machine 'local))
                       ((not prompt-all) (herdrel-machine-at-point)))))
    (unless (or (null target) (eq target 'local)
                (and (stringp target) (not (string-blank-p target))))
      (user-error "Expected a machine name, 'local or nil"))
    (when (and machines (not prompt-all) (not target))
      (user-error "Select a machine row"))
    (herdrel-ensure-connected)
    (when (and agents (not herdrel--state))
      (user-error "Herdrel terminal state is unavailable"))
    (unless (or group-p prompt-all)
      (setq group (herdrel-group-at-point)))
    (when overview (herdrel--dismiss-popup-frame))
    (setq machine (cond ((eq target 'local) nil)
                        (target target)
                        ((or prompt-all overview) (herdrel-read-machine))
                        (t (herdrel--run-machine))))
    (unless (or group-p (herdrel--nonempty group))
      (setq group (herdrel-read-group "Group (optional): ")))
    (list machine (herdrel--nonempty group)
          (if cwd-p cwd (unless machine (herdrel-read-directory)))
          (if line-p line (herdrel-read-command machine)))))

;;;###autoload
(defun herdrel-run (&optional machine group cwd line)
  "Start a new Herdr Core terminal on MACHINE, or locally if nil.
From Lisp, use GROUP, CWD and command LINE without prompting.  Omit
CWD and LINE to use the Core defaults.  Expand local CWD in Emacs and
pass remote CWD unchanged.  A nil GROUP leaves it ungrouped.
Interactively use overview defaults or `herdrel-run-inherit-machine'.
With a prefix argument, always ask for both machine and group."
  (interactive (herdrel-read-run-args))
  (when (and (not (herdrel--nonempty machine)) (herdrel--nonempty cwd))
    (setq cwd (expand-file-name cwd)))
  (herdrel-create-terminal :on machine :cwd cwd :line line :group (herdrel--nonempty group)))

(defun herdrel--duplicate-source (address)
  "Return the source record for ADDRESS after checking its directory."
  (herdrel-ensure-connected)
  (let ((record (and address (car (herdrel-terminals :address address)))))
    (unless record
      (user-error "Select a current Herdrel terminal"))
    (unless (herdrel-terminal-cwd record)
      (user-error "No working directory reported for %s" address))
    record))

;;;###autoload
(defun herdrel-duplicate (address &optional line)
  "Launch LINE on the machine and in the group and directory of ADDRESS.
Interactively use the overview row or VT and read a new command.  An empty
command or nil LINE starts the default shell."
  (interactive
   (let ((address (or (herdrel-terminal-at-point) (herdrel-current-terminal))))
     (herdrel--duplicate-source address)
     (herdrel--dismiss-popup-frame)
     (list address (herdrel-read-command (herdrel-address-machine address)))))
  (let ((record (herdrel--duplicate-source address)))
    (herdrel-create-terminal :on (herdrel-address-machine address)
                             :cwd (herdrel-terminal-cwd record)
                             :group (herdrel-terminal-group record)
                             :line (herdrel--nonempty line))))

(defun herdrel--read-template-args (templates)
  "Read launch arguments from TEMPLATES."
  (list (herdrel-read-template nil templates)
        (read-directory-name "Working directory: " default-directory nil t)
        (herdrel--nonempty (read-string "Initial message/task (optional): "))
        (herdrel--nonempty (herdrel-read-group "Group (optional): "))))

;;;###autoload
(defun herdrel-run-template (template &optional cwd task group)
  "Launch TEMPLATE in CWD with initial TASK and logical GROUP."
  (interactive
   (let ((templates (herdrel--valid-templates)))
     (herdrel--dismiss-popup-frame)
     (herdrel--read-template-args templates)))
  (herdrel-create-terminal :template template :cwd cwd :name template
                           :task task :group group))

;;; Terminal input, lifecycle and metadata

(defun herdrel--read-send-args (address)
  "Read arguments for `herdrel-send' given ADDRESS."
  (list address (read-string (format "Send to %s: " address))))

;;;###autoload
(defun herdrel-send (address text)
  "Send TEXT to Core terminal ADDRESS via `terminal.send'."
  (interactive
   (herdrel--read-send-args
    (herdrel--current-or-read-terminal "Send to terminal: " t t)))
  (herdrel-send-text address text)
  (message "herdrel: sent to %s" address))

;;;###autoload
(defun herdrel-interrupt (address)
  "Interrupt foreground program in Core terminal ADDRESS."
  (interactive (list (herdrel--current-or-read-terminal "Interrupt terminal: " t)))
  (herdrel-interrupt-terminal address)
  (message "herdrel: interrupted %s" address))

(defun herdrel--confirm-kill (address &optional remove)
  "Ask whether to kill ADDRESS, mentioning record removal when REMOVE is set."
  (let ((children (seq-count
                   (lambda (r)
                     (equal (herdrel-normalize-parent (plist-get r :parent)) address))
                   (herdrel-terminals :live t))))
    (yes-or-no-p
     (format "%s terminal %s%s? "
             (if remove "Kill and remove" "Kill") address
             (if (zerop children) ""
               (format " (%d live sub-agent(s))" children))))))

;;;###autoload
(defun herdrel-kill (address)
  "Explicitly terminate Core terminal ADDRESS after confirmation."
  (interactive (list (herdrel--current-or-read-terminal "Kill terminal: " t t)))
  (when (herdrel--confirm-kill address)
    (herdrel-kill-terminal address)
    (message "herdrel: killed %s" address)))

;;;###autoload
(defun herdrel-rm (address)
  "Remove the record for ADDRESS, asking before killing a running terminal."
  (interactive (list (herdrel--current-or-read-terminal "Remove terminal: ")))
  (let ((live (herdrel-terminals :address address :live t)))
    (when live (herdrel--dismiss-popup-frame))
    (when (or (not live) (herdrel--confirm-kill address t))
      (when live
        (unless (equal (plist-get (herdrel-kill-terminal address) :state) "finished")
          (user-error "Core did not confirm exit of %s; record kept" address)))
      (herdrel-remove-terminal address)
      (message "herdrel: removed %s" address))))

(defun herdrel--read-rename-args (address)
  "Read arguments for `herdrel-rename' given ADDRESS."
  (let ((record (car (herdrel-terminals :address address))))
    (list address (read-string (format "New name for %s: " address)
                               (herdrel-terminal-display-name record)))))

;;;###autoload
(defun herdrel-rename (address new-name)
  "Rename terminal ADDRESS to NEW-NAME using the `herdrel.name' label."
  (interactive
   (herdrel--read-rename-args
    (herdrel--current-or-read-terminal "Rename terminal: " nil t)))
  (herdrel-terminal-set-field address 'name new-name)
  (message "herdrel: renamed %s -> %s" address new-name))

;;;###autoload
(defun herdrel-toggle-pin (address)
  "Toggle shared `herdr.pinned' state on terminal ADDRESS."
  (interactive (list (herdrel--current-or-read-terminal "Pin/unpin terminal: " t)))
  (herdrel-ensure-connected)
  (let* ((rec (car (herdrel-terminals :address address)))
         (next (not (and rec (herdrel-terminal-pinned-p rec)))))
    (herdrel-terminal-set-field address 'pinned next)
    (message "herdrel: %s %s" (if next "pinned" "unpinned") address)))

;;;###autoload
(defun herdrel-mark-unread-command (address)
  "Mark terminal ADDRESS unread (`herdr.seen=<turn - 1>')."
  (interactive (list (herdrel--current-or-read-terminal "Mark unread: " t)))
  (herdrel-terminal-set-field address 'unread t)
  (message "herdrel: marked %s unread" address))

;;; Logical groups and restart recovery

;;;###autoload
(defun herdrel-group-new (name)
  "Create a new logical group NAME in the `herdrel' Core document."
  (interactive (list (read-string "New group name: ")))
  (herdrel-group-create name)
  (message "herdrel: created group %s" name))

;;;###autoload
(defun herdrel-group-rename-command (old-name new-name)
  "Rename logical group OLD-NAME to NEW-NAME."
  (interactive
   (let* ((old (herdrel-read-group "Rename group: " t))
          (new (read-string (format "New name for %s: " old) old)))
     (list old new)))
  (herdrel-group-rename old-name new-name)
  (message "herdrel: renamed group %s -> %s" old-name new-name))

;;;###autoload
(defun herdrel-group-remove (name)
  "Delete logical group NAME (terminals inside keep running)."
  (interactive (list (herdrel-read-group "Delete group: " t)))
  (when (yes-or-no-p (format "Delete group %s (terminals stay alive)? " name))
    (herdrel-group-delete name)
    (message "herdrel: deleted group %s" name)))

(defun herdrel--read-set-group-args (address)
  "Read arguments for `herdrel-set-group' given ADDRESS."
  (list address (herdrel-read-group (format "Group for %s (empty clears): " address))))

;;;###autoload
(defun herdrel-set-group (address group)
  "Assign terminal ADDRESS to logical GROUP (empty clears group)."
  (interactive
   (herdrel--read-set-group-args
    (herdrel--current-or-read-terminal "Assign group for terminal: " t t)))
  (herdrel-terminal-set-field address 'group group)
  (message "herdrel: assigned %s -> %s" address (or (herdrel--nonempty group) "(none)")))

;;;###autoload
(defun herdrel-restore-group (group)
  "Passively attach (`:resumed t') all live terminals belonging to GROUP."
  (interactive
   (progn
     (herdrel--dismiss-popup-frame)
     (list (herdrel-read-group "Restore group: " t))))
  (let ((matches (herdrel--ordered-terminals t group)))
    (unless matches (user-error "No live terminals in group %s" group))
    (dolist (pair matches)
      (herdrel-open-terminal (plist-get (car pair) :address) :resumed t))
    (message "herdrel: restored %d terminal(s) in group %s" (length matches) group)))

;;; Remote machines

(defun herdrel--read-machine-add-args (advanced)
  "Read an SSH target and name, with extra options when ADVANCED."
  (let* ((via (and advanced
                   (equal (completing-read "Connection method: " '("SSH" "Via")
                                           nil t nil nil "SSH")
                          "Via")))
         (endpoint (read-string
                    (if via "Via command: "
                      "SSH target (host, user@host or user@host:port): ")))
         (name (herdrel--nonempty
                (string-trim (read-string (if via "Machine name: " "Machine name (optional): "))))))
    (when (string-blank-p endpoint)
      (user-error (if via "Enter a Via command" "Enter an SSH target")))
    (when (and via (not name)) (user-error "Via requires a machine name"))
    (list (unless via endpoint) name (when via endpoint)
          (when advanced (herdrel--nonempty (read-string "Remote hc session (optional): ")))
          (and advanced (y-or-n-p "Mark machine as temporary? ")))))

;;;###autoload
(defun herdrel-machine-add (target &optional name via session temporary)
  "Add SSH TARGET under optional NAME.
With a prefix, choose SSH or a custom VIA command, remote SESSION and
whether the machine is TEMPORARY.  VIA requires NAME and a nil TARGET."
  (interactive (herdrel--read-machine-add-args current-prefix-arg))
  (let ((machine (herdrel-add-machine target :name name :via via
                                      :session session :temporary temporary)))
    (message "herdrel: added machine %s" (or (plist-get machine :name) name target))))

;;;###autoload
(defun herdrel-machine-connect (machine)
  "Connect or reconnect remote MACHINE."
  (interactive (list (herdrel--current-or-read-machine "Connect machine: ")))
  (herdrel-connect-machine machine)
  (message "herdrel: connected machine %s" machine))

(defun herdrel--read-machine-rename-args (machine)
  "Read arguments for `herdrel-machine-rename' given MACHINE."
  (list machine (read-string (format "New name for %s: " machine) machine)))

;;;###autoload
(defun herdrel-machine-rename (machine new-name)
  "Rename remote MACHINE to NEW-NAME."
  (interactive
   (herdrel--read-machine-rename-args
    (herdrel--current-or-read-machine "Rename machine: ")))
  (herdrel-rename-machine machine new-name)
  (message "herdrel: renamed machine %s -> %s" machine new-name))

;;;###autoload
(defun herdrel-machine-rm (machine)
  "Forget remote MACHINE (remote programs keep running)."
  (interactive (list (herdrel--current-or-read-machine "Forget machine: ")))
  (when (yes-or-no-p (format "Forget machine %s (remote terminals stay alive)? " machine))
    (herdrel-remove-machine machine)
    (message "herdrel: removed machine %s" machine)))

;;; Files and Git diffs

(defun herdrel--show-readonly-buffer (buf-name text setup-fn &optional line-num)
  "Populate read-only BUF-NAME with TEXT, run SETUP-FN, and display it.
When LINE-NUM is a positive integer, jump to that line."
  (let ((buf (get-buffer-create buf-name)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (or text "")))
      (funcall setup-fn)
      (setq buffer-read-only t)
      (goto-char (point-min)))
    (pop-to-buffer buf)
    (when (and line-num (> line-num 0))
      (goto-char (point-min))
      (forward-line (1- line-num)))
    buf))

(defvar-local herdrel-diff-unmapped-p nil
  "Non-nil for a remote Core diff without a matching Emacs directory.")

;;;###autoload
(defun herdrel-diff (address)
  "Show git diff for terminal ADDRESS's current working directory.
Runs `git diff' via Core `machine.exec' and displays it in `diff-mode'."
  (interactive (list (herdrel--current-or-read-terminal "Diff for terminal: " t)))
  (herdrel-ensure-connected)
  (let* ((rec (car (herdrel-terminals :address address)))
         (cwd (and rec (herdrel-terminal-cwd rec)))
         (machine (herdrel-address-machine address))
         (res (herdrel-exec-via-core '("git" "diff") :machine machine :cwd cwd :timeout 15))
         (out (plist-get res :stdout)))
    (unless (eql (plist-get res :code) 0)
      (user-error "Git diff failed in %s: %s"
                  (or cwd address) (string-trim (or (plist-get res :stderr) ""))))
    (if (string-empty-p out)
        (message "herdrel: no unstaged git changes in %s" (or cwd address))
      (when (called-interactively-p 'any)
        (herdrel--dismiss-popup-frame))
      (herdrel--show-readonly-buffer
       (format "*herdrel-diff: %s*" address) out
       (lambda ()
         (diff-mode)
         (let ((dir (and cwd (if machine (herdrel-tramp-path machine cwd)
                               (and (file-directory-p cwd) cwd)))))
           (setq-local herdrel-diff-unmapped-p (and machine (not dir)))
           (when dir (setq-local default-directory (file-name-as-directory dir)))))))))

(defun herdrel--show-remote-file (machine path text &optional line-num)
  "Display remote file TEXT from MACHINE at PATH in a read-only buffer.
When LINE-NUM is a positive integer, move point to that line."
  (herdrel--show-readonly-buffer
   (format "*herdrel-file: %s:%s*" machine path) text
   (lambda () (let ((buffer-file-name path)) (set-auto-mode t)))
   line-num))

(defun herdrel--file-context (address)
  "Return (MACHINE CWD DIRECTORY) for ADDRESS.
DIRECTORY is an Emacs directory or nil for Core-only access."
  (herdrel-ensure-connected)
  (let* ((machine (herdrel-address-machine address))
         (cwd (herdrel-terminal-cwd (car (herdrel-terminals :address address))))
         (dir (if machine
                  (herdrel-tramp-path machine (or cwd "/"))
                (if (and cwd (file-directory-p cwd)) cwd default-directory))))
    (list machine cwd (and dir (file-name-as-directory dir)))))

(defun herdrel--read-file-args (address)
  "Read the file to open for ADDRESS using the matching file backend."
  (pcase-let ((`(,machine ,cwd ,dir) (herdrel--file-context address)))
    (list address
          (if dir
              (let ((default-directory dir))
                (read-file-name "Find file: " dir))
            (read-string (format "Remote file on %s (cwd %s): " machine (or cwd "~")))))))

;;;###autoload
(defun herdrel-find-file (address path)
  "Open PATH on the machine of terminal ADDRESS, relative to its directory.
Use Emacs for local or TRAMP files and Core for read-only remote access."
  (interactive
   (herdrel--read-file-args (herdrel--current-or-read-terminal "File in terminal: " t t)))
  (pcase-let ((`(,machine ,cwd ,dir) (herdrel--file-context address)))
    (if dir
        (let ((default-directory dir))
          (find-file (if (and machine (string-prefix-p "/" path) (not (file-remote-p path)))
                         (herdrel-tramp-path machine path)
                       (expand-file-name path dir))))
      (let ((res (herdrel-read-file-via-core path :machine machine :cwd cwd)))
        (herdrel--show-remote-file machine path (plist-get res :text))))))

(provide 'herdrel-commands)
;;; herdrel-commands.el ends here
