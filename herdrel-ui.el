;;; herdrel-ui.el --- Native Emacs UI & interactive commands for herdrel -*- lexical-binding: t; -*-

;; Copyright (C) 2026
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Provides Emacs-native workflows over Herdr Core without external UI
;; dependencies:
;; - `herdrel-agents' / `herdrel-list': unified grouped overview of agents & terminals
;; - `herdrel-switch': `completing-read' with custom `completion-metadata'
;; - `herdrel-next-attention': jump to next blocked/error/unread-done agent
;; - Full terminal lifecycle, logical group, remote machine, file & diff commands
;; - Composable `herdrel-command-map' (claims zero global keybindings by default)

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'diff-mode)
(require 'transient)
(require 'herdrel-session)

;; Optional P2 commands defined in `herdrel-extras.el' (autoloaded).
(declare-function herdrel-send-region "herdrel-extras" (beg end address &optional instruction))
(declare-function herdrel-compose "herdrel-extras" (&optional address))
(declare-function herdrel-put-file "herdrel-extras" (address local-file &optional insert-path))
(declare-function herdrel-project-run "herdrel-extras" (&optional line))
(declare-function herdrel-project-switch "herdrel-extras" ())
(declare-function herdrel-project-list "herdrel-extras" ())
(declare-function herdrel-project-run-agent "herdrel-extras" ())

;;; Faces (using standard built-in inheritances)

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

(defface herdrel-agents-section
  '((t :inherit bold))
  "Face for section headings in `herdrel-agents'."
  :group 'herdrel)

(defface herdrel-agents-badge-blocked
  '((t :inherit error :weight bold :inverse-video t))
  "Face for the `Needs you' urgency badge in `herdrel-agents'."
  :group 'herdrel)

;;; Formatting & Ordering helpers (pure, unit-testable)

(defun herdrel-ui--prompt-group (prompt &optional require-match)
  "Prompt for a logical group name with PROMPT.
When REQUIRE-MATCH is nil, includes empty string to clear/skip."
  (herdrel-ensure-connected)
  (let ((names (herdrel-group-names)))
    (completing-read prompt (if require-match names (cons "" names)) nil require-match)))

(defun herdrel-ui--format-status (record)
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

(defun herdrel-ui--sort-key (record)
  "Return numeric priority key for sorting RECORD (pinned & urgent first)."
  (+ (if (herdrel-terminal-pinned-p record) 0 100)
     (if (equal (plist-get record :state) "live") 0 10)
     (pcase (herdrel-terminal-status-word record)
       ((or "blocked" "error") 0)
       ("done" 1)
       ("working" 2)
       (_ 3))))

(defun herdrel-ui-ordered-terminals (&optional live-only group-filter status-filter)
  "Return sorted terminal records, placing sub-agents under parents.
When LIVE-ONLY is non-nil, include only live terminals.  Optional
GROUP-FILTER and STATUS-FILTER restrict results by group or status word."
  (let* ((all (and herdrel--state (herdrel-state-terminals-list herdrel--state live-only)))
         (filtered
          (seq-filter
           (lambda (r)
             (and (or (null group-filter)
                      (equal (herdrel-terminal-group r) group-filter))
                  (or (null status-filter)
                      (equal (herdrel-terminal-status-word r) status-filter))))
           all))
         (by-addr (make-hash-table :test #'equal))
         (children (make-hash-table :test #'equal))
         (sort-recs (lambda (xs)
                      (sort (copy-sequence xs)
                            (lambda (a b) (< (herdrel-ui--sort-key a) (herdrel-ui--sort-key b))))))
         roots result)
    (dolist (r filtered) (puthash (plist-get r :address) r by-addr))
    (dolist (r filtered)
      (let ((parent (herdrel-normalize-parent (plist-get r :parent))))
        (if (and parent (gethash parent by-addr))
            (push r (gethash parent children))
          (push r roots))))
    (cl-labels ((walk (rec depth)
                  (push (cons rec depth) result)
                  (dolist (k (funcall sort-recs (gethash (plist-get rec :address) children)))
                    (walk k (1+ depth)))))
      (dolist (r (funcall sort-recs roots)) (walk r 0)))
    (nreverse result)))

;;; Rich `completion-metadata' for `completing-read'

(defun herdrel-ui--completion-table (records)
  "Build a `completing-read' table from RECORDS with `herdrel-terminal' metadata."
  (let ((by-addr (make-hash-table :test #'equal))
        (cands nil))
    (dolist (pair records)
      (let* ((rec (if (consp pair) (car pair) pair))
             (addr (plist-get rec :address)))
        (puthash addr rec by-addr)
        (push addr cands)))
    (setq cands (nreverse cands))
    (lambda (string pred action)
      (if (eq action 'metadata)
          `(metadata
            (category . herdrel-terminal)
            (display-sort-function . identity)
            (group-function
             . ,(lambda (cand transform)
                  (if transform
                      cand
                    (if-let* ((rec (gethash cand by-addr)))
                        (or (herdrel-terminal-group rec)
                            (when-let* ((m (herdrel-address-machine cand)))
                              (format "Machine: %s" m))
                            "Ungrouped")
                      "Ungrouped"))))
            (affixation-function
             . ,(lambda (candidates)
                  (mapcar
                   (lambda (cand)
                     (let* ((rec (gethash cand by-addr))
                            (pin (if (and rec (herdrel-terminal-pinned-p rec))
                                     (propertize "★ " 'face 'herdrel-pinned)
                                   "  "))
                            (st (if rec (herdrel-ui--format-status rec) ""))
                            (name (if rec (herdrel-terminal-display-name rec) ""))
                            (cwd (if rec
                                     (abbreviate-file-name
                                      (or (herdrel-terminal-cwd rec) ""))
                                   ""))
                            (suffix (format "  %-10s  %-22s  %s"
                                            st
                                            (if (equal name cand) "" name)
                                            (propertize cwd 'face 'shadow))))
                       (list cand pin suffix)))
                   candidates))))
        (complete-with-action action cands string pred)))))

(defun herdrel-ui--current-or-prompt-address (&optional prompt live-only)
  "Return terminal address for current buffer/row, or prompt via `completing-read'.
Optional PROMPT and LIVE-ONLY are forwarded to `herdrel-read-terminal'."
  (or (and (derived-mode-p 'herdrel-agents-mode)
           (get-text-property (line-beginning-position) 'herdrel-address))
      (herdrel--current-buffer-address)
      (herdrel-read-terminal (or prompt "Terminal: ") live-only)))

(defun herdrel-read-terminal (&optional prompt live-only)
  "Prompt user for a Core terminal address with rich completion metadata.
Optional PROMPT customizes the minibuffer prompt; LIVE-ONLY restricts
candidates to live terminals."
  (herdrel-ensure-connected)
  (let ((ordered (herdrel-ui-ordered-terminals live-only)))
    (unless ordered
      (user-error "No matching Herdr Core terminals"))
    (completing-read (or prompt "Herdr terminal: ")
                     (herdrel-ui--completion-table ordered)
                     nil t)))

(defcustom herdrel-run-inherit-machine t
  "When non-nil, interactive `herdrel-run' inherits the buffer's machine.
Use the terminal address in Herdrel buffers.  In other remote buffers,
match the TRAMP prefix against `herdrel-machine-tramp-alist' and prompt
if the match is missing or ambiguous.  Ignore the Agents and List views.
A prefix argument always prompts.  Lisp calls use their MACHINE argument."
  :type 'boolean
  :group 'herdrel)

;;; Unified overview (`herdrel-agents-mode'): popup display & grouped view

(defcustom herdrel-ui-popup-child-frame nil
  "When non-nil, display `herdrel-agents' and `herdrel-list' in a child-frame.
Uses Emacs's built-in `display-buffer-in-child-frame' on GUI frames (zero
external packages) so opening the overview never splits or resizes terminal
windows.  Automatically falls back to `pop-to-buffer' on TTY frames.
User rules in `display-buffer-alist' always take precedence."
  :type 'boolean
  :group 'herdrel)

(defcustom herdrel-ui-child-frame-parameters
  '((width . 0.72) (height . 0.60) (left . 0.5) (top . 0.45)
    (minibuffer . nil) (no-accept-focus . nil) (undecorated . t)
    (internal-border-width . 10) (child-frame-border-width . 1)
    (left-fringe . 0) (right-fringe . 0)
    (vertical-scroll-bars . nil) (horizontal-scroll-bars . nil)
    (menu-bar-lines . 0) (tool-bar-lines . 0) (tab-bar-lines . 0))
  "Frame parameters passed to `display-buffer-in-child-frame' for popups.
Used when `herdrel-ui-popup-child-frame' is non-nil."
  :type '(alist :key-type symbol :value-type sexp)
  :group 'herdrel)

(defun herdrel-ui--popup-frame-p (&optional frame)
  "Return non-nil if FRAME (default selected) is a `herdrel' popup child-frame."
  (let ((fr (or frame (selected-frame))))
    (and (frame-live-p fr)
         (frame-parameter fr 'herdrel-popup)
         (frame-parent fr)
         t)))

(defun herdrel-ui--find-popup-frame ()
  "Return an existing live `herdrel' popup child-frame, or nil."
  (seq-find #'herdrel-ui--popup-frame-p (frame-list)))

(defun herdrel-ui--display-buffer (buf)
  "Display overview BUF via `pop-to-buffer' or an optional child-frame.
When `herdrel-ui-popup-child-frame' is non-nil on a graphical frame, uses
`display-buffer-in-child-frame' (still respecting `display-buffer-alist').
Returns the window showing BUF, or nil if an already-open popup was toggled."
  (cond
   ((not (and herdrel-ui-popup-child-frame
              (display-graphic-p)
              (not noninteractive)))
    (pop-to-buffer buf))
   ;; Already inside the popup showing this exact buffer: dismiss cleanly.
   ((and (herdrel-ui--popup-frame-p) (eq (current-buffer) buf))
    (herdrel--dismiss-popup-frame)
    nil)
   ;; Reuse an existing herdrel popup child-frame instead of stacking frames.
   ((when-let* ((existing (herdrel-ui--find-popup-frame))
                (win (frame-selected-window existing)))
      (set-window-buffer win buf)
      (select-frame-set-input-focus existing)
      win))
   (t
    (let* ((params (cons '(herdrel-popup . t)
                         (assq-delete-all 'herdrel-popup
                                          (copy-alist herdrel-ui-child-frame-parameters))))
           (win (display-buffer
                 buf
                 (list #'display-buffer-in-child-frame
                       (cons 'child-frame-parameters params)))))
      (when (window-live-p win)
        (select-frame-set-input-focus (window-frame win))
        (select-window win))
      win))))

(defun herdrel-ui-quit-window ()
  "Close the popup child-frame if inside one, otherwise call `quit-window'."
  (interactive)
  (unless (herdrel--dismiss-popup-frame)
    (quit-window)))

(defun herdrel-ui--bind-keys (bindings &optional map)
  "Bind `(KEY . CMD)' alist BINDINGS into MAP (default new sparse keymap)."
  (let ((km (or map (make-sparse-keymap))))
    (dolist (pair bindings km)
      (define-key km (kbd (car pair)) (cdr pair)))))

(defcustom herdrel-agents-default-sort 'priority
  "Default grouping/sorting mode for `herdrel-agents' / `herdrel-list'.
- `priority': Pinned, Needs you, Done, Working, Idle, and optionally Finished.
- `group': Pinned, then Herdrel groups and unassigned terminals.
- `machine': Pinned, then local and remote machine sections."
  :type '(choice (const :tag "Priority (Needs you / Done / Working / Idle)" priority)
                 (const :tag "By Herdrel group" group)
                 (const :tag "By machine" machine))
  :group 'herdrel)

(defun herdrel-agents--positive-width-p (value)
  "Return non-nil if VALUE is a positive column width."
  (and (integerp value) (> value 0)))

(defcustom herdrel-agents-columns
  '(pin program group name cwd-name address status-duration status)
  "Ordered fields for top-level rows in `herdrel-agents' and `herdrel-list'.
Use FIELD for automatic sizing, (FIELD WIDTH) for a fixed width or
\(FIELD MIN MAX) for a range in positive display columns.  Append an
optional FORMATTER to any form, e.g. (cwd 10 40 my-format-path).
FORMATTER takes one display string and returns a string.  Missing cells
are skipped.  Column widths are measured after formatting.
Empty automatic columns, including `pin', disappear.  To keep the star
column visible, use (pin 1 2).  If the window cannot fit even the
minimum widths, they shrink too.  Sub-agent trees stay compact.
Use `cwd' for the working directory (local home abbreviated to ~) or
`cwd-name' for its last component.  The `status-duration' field measures
time in the terminal's current status, using Core timestamps when available."
  :type (let ((field `(choice ,@herdrel-terminal-field-choices
                              (const :tag "Pinned star" pin)
                              (const :tag "Status age" status-duration)
                              (const :tag "Status indicator" status)))
              (width '(natnum :tag "Width" :value 1
                              :type-error "Enter a positive integer"
                              :match-alternatives
                              (herdrel-agents--positive-width-p))))
          `(repeat
            (choice ,field
                    (list :tag "Auto" ,field)
                    (list :tag "Fixed" ,field ,width)
                    (list :tag "Range" ,field ,width ,width)
                    (list :tag "Auto with formatter" ,field function)
                    (list :tag "Fixed with formatter" ,field ,width function)
                    (list :tag "Range with formatter"
                          ,field ,width ,width function))))
  :group 'herdrel)

(defcustom herdrel-agents-column-separator " │ "
  "Separator between overview columns.
The default omits its trailing space in narrow windows.
Set to two spaces for a borderless overview."
  :type 'string
  :group 'herdrel)

(defcustom herdrel-agents-fold nil
  "When non-nil, initially fold all sections and sub-agent trees.
Manual folds take precedence.  Blocked helpers remain visible under
their parent when the section is open."
  :type 'boolean
  :group 'herdrel)

(defcustom herdrel-agents-include-non-agents nil
  "When non-nil, include live non-agent terminals in `herdrel-agents' by default."
  :type 'boolean
  :group 'herdrel)

(defvar herdrel-agents--changed (make-hash-table :test #'equal)
  "Map terminal address to `(STATUS . FLOAT-TIME)' of last status change.")

(defvar-local herdrel-agents--sort 'priority
  "Active overview grouping: `priority', `group' or `machine'.")
(defvar-local herdrel-agents--show-all nil
  "When non-nil, include all terminals (not just agents) in `*herdrel-agents*'.")
(defvar-local herdrel-agents--show-finished nil
  "When non-nil, include finished terminals in `*herdrel-agents*'.")
(defvar-local herdrel-agents--group-filter nil
  "Active logical group filter in `*herdrel-agents*', or nil.")
(defvar-local herdrel-agents--folded-sections nil
  "Hash table of explicit section fold choices in `*herdrel-agents*'.")
(defvar-local herdrel-agents--helper-folds nil
  "Hash table mapping parent address to explicit helper fold boolean.")
(defvar-local herdrel-agents--age-timer nil
  "Periodic 30-second timer refreshing relative durations in `*herdrel-agents*'.")
(defvar-local herdrel-agents--dirty nil
  "Non-nil when the overview needs a refresh on display.")

(defvar-local herdrel-agents--last-width nil
  "Overview width at the last render.")

(defvar-local herdrel-agents--layout-window nil
  "Window whose width controls this overview until it stops showing it.")

(defvar-local herdrel-agents--formatter-errors nil
  "Formatter and error type pairs already reported in this overview.")

(defun herdrel-agents--canonical-status (record)
  "Return canonical status word for RECORD.
Returns \"finished\", \"blocked\", \"done\", \"working\", or \"idle\"."
  (if (equal (plist-get record :state) "finished")
      "finished"
    (pcase (herdrel-terminal-status-word record)
      ((or "blocked" "error") "blocked")
      ("done" "done")
      ("working" "working")
      (_ "idle"))))

(defun herdrel-agents--urgency (status)
  "Return numeric urgency rank for canonical STATUS."
  (pcase status
    ("blocked" 4)
    ("done" 3)
    ("working" 2)
    ("idle" 1)
    (_ 0)))

(defun herdrel-agents--agent-p (record &optional include-all include-finished)
  "Return non-nil if terminal RECORD belongs in `*herdrel-agents*'.
INCLUDE-ALL keeps non-agent terminals; INCLUDE-FINISHED keeps finished ones."
  (and (or (equal (plist-get record :state) "live")
           (and include-finished (equal (plist-get record :state) "finished")))
       (or include-all
           (not (null (plist-get record :status)))
           (let ((tpl (plist-get record :template)))
             (and (stringp tpl) (not (string-empty-p tpl)))))))

(defun herdrel-agents--track-changes (records now)
  "Record status transition timestamps for RECORDS at float time NOW."
  (let ((live (make-hash-table :test #'equal)))
    (dolist (rec records)
      (let* ((addr (plist-get rec :address))
             (st (herdrel-agents--canonical-status rec))
             (norm (if (equal st "done") "idle" st))
             (prev (gethash addr herdrel-agents--changed)))
        (puthash addr t live)
        (unless (and prev (equal (car prev) norm))
          (puthash addr (cons norm now) herdrel-agents--changed))))
    ;; Prune stale records older than 30 days.
    (let (stale)
      (maphash (lambda (addr entry)
                 (when (and (not (gethash addr live))
                            (> (- now (cdr entry)) (* 30 86400.0)))
                   (push addr stale)))
               herdrel-agents--changed)
      (dolist (a stale) (remhash a herdrel-agents--changed)))))

(defun herdrel-agents--status-duration (rec now)
  "Format time in REC's own status at NOW, in seconds since the epoch.
Fall back to the locally observed transition for older Core versions."
  (let* ((stamp (plist-get rec (if (equal (plist-get rec :state) "finished")
                                 :finished_ms :status_ms)))
         (since (if (and (numberp stamp) (> stamp 0))
                    (/ stamp 1000.0)
                  (cdr (gethash (plist-get rec :address) herdrel-agents--changed))))
         (mins (floor (max 0 (- now (or since now))) 60)))
    (cond
     ((< mins 1) "<1m")
     ((< mins 60) (format "%dm" mins))
     ((< mins (* 24 60)) (format "%dh" (/ mins 60)))
     (t (format "%dd" (/ mins (* 24 60)))))))

(defun herdrel-agents--build-helpers (parent families listed &optional lead)
  "Recursively build helper list `(REC STATUS PREFIX)' under PARENT.
FAMILIES maps parent address to child records; LISTED maps agent addresses
to canonical status; LEAD accumulates ancestor tree connector strings."
  (let* ((members (gethash parent families))
         (total (length members))
         (idx 0)
         (out nil))
    (dolist (child members)
      (setq idx (1+ idx))
      (let* ((last-p (= idx total))
             (caddr (plist-get child :address))
             (raw-st (or (gethash caddr listed)
                         (let ((s (herdrel-agents--canonical-status child)))
                           (if (equal s "done") "idle" s))))
             (branch (if last-p "└─ " "├─ "))
             (prefix (concat (apply #'concat lead) branch))
             (continuation (if last-p "" "│"))
             (indent (truncate-string-to-width
                      continuation (string-width branch) nil ?\s))
             (next-lead (append lead (list indent))))
        (push (list child raw-st prefix) out)
        (dolist (desc (herdrel-agents--build-helpers caddr families listed next-lead))
          (push desc out))))
    (nreverse out)))

(defun herdrel-agents--status-mark (status &optional compact)
  "Return propertized right-side status mark for canonical STATUS.
When COMPACT is non-nil, uses `!' instead of `Needs you' for `blocked'."
  (pcase status
    ("blocked"
     (propertize (if compact " ! " " Needs you ")
                 'face 'herdrel-agents-badge-blocked))
    ("working"
     (propertize "◐" 'face 'herdrel-status-working))
    ("done"
     (propertize "●" 'face 'herdrel-status-done))
    ("finished"
     (propertize "×" 'face 'herdrel-status-idle))
    (_
     (propertize "○" 'face 'herdrel-status-idle))))

(defun herdrel-agents--max-urgency (items status-fn &optional initial)
  "Return highest-urgency status across ITEMS via STATUS-FN, starting from INITIAL."
  (seq-reduce (lambda (best item)
                (let ((st (funcall status-fn item)))
                  (if (> (herdrel-agents--urgency st) (herdrel-agents--urgency best))
                      st
                    best)))
              items
              initial))

(defun herdrel-agents--align-line (left right width)
  "Combine LEFT and RIGHT strings padded with spaces to WIDTH."
  (concat left
          (make-string (max 2 (- width (string-width left) (string-width right))) ?\s)
          right))

(defun herdrel-agents--section-label (section-id)
  "Return human-readable section heading for priority SECTION-ID."
  (pcase section-id
    ("blocked" "Needs you")
    ("done" "Done")
    ("working" "Working")
    ("idle" "Idle")
    ("finished" "Finished")
    (_ section-id)))

(defun herdrel-agents--section-face (state)
  "Return face for section header with priority STATE."
  (pcase state
    ("blocked" 'herdrel-status-blocked)
    ("done" 'herdrel-status-done)
    ("working" 'herdrel-status-working)
    ((or "idle" "finished") 'herdrel-status-idle)
    (_ 'herdrel-agents-section)))

(defun herdrel-agents--truncate (str max-width)
  "Truncate STR cleanly to MAX-WIDTH display columns with `…'."
  (cond
   ((<= max-width 0) "")
   ((<= (string-width str) max-width) str)
   ;; Leave the next column's alignment space intact in CJK environments.
   ((< max-width (string-width "…")) ".")
   (t (truncate-string-to-width str max-width nil nil "…"))))

(cl-defstruct (herdrel-agents--column (:constructor herdrel-agents--column)
                                     (:conc-name herdrel-agents--col-))
  "One occurrence of a configured column, scoped to a single render."
  field index min max formatter fallback (measured 0) (width 1) (gap 0))

(defconst herdrel-agents--protected-fields
  '(address status-duration status badge)
  "Fields whose natural width is reserved before automatic text columns.")

(defconst herdrel-agents--trailing-fields
  (cons 'machine herdrel-agents--protected-fields)
  "Right-aligned suffix fields.  Machine names can shrink like other text.")

(defun herdrel-agents--parse-columns ()
  "Validate `herdrel-agents-columns' and assign each occurrence a row index."
  (let ((index 0)
        columns)
    (dolist (spec herdrel-agents-columns)
      (let* ((field (if (consp spec) (car spec) spec))
             (args (and (consp spec) (cdr spec)))
             (min (when (integerp (car-safe args)) (pop args)))
             (max (if (integerp (car-safe args)) (pop args) min))
             (fn (car-safe args)))
        (unless (and (or (memq field '(pin status-duration status))
                         (seq-some (lambda (choice)
                                     (eq field (car (last choice))))
                                   herdrel-terminal-field-choices))
                     (or (null min)
                         (and (herdrel-agents--positive-width-p min)
                              (<= min max)))
                     (or (null args)
                         (and (consp args)
                              (null (cdr args))
                              (functionp fn))))
          (user-error "Invalid herdrel-agents-columns entry: %S" spec))
        (push (herdrel-agents--column :field field :index index :min min
                                      :max max :formatter fn)
              columns)
        (cl-incf index)))
    ;; The last two slots are for otherwise empty rows and helper badges.
    (nconc (nreverse columns)
           (list (herdrel-agents--column :field 'address :index index
                                         :fallback t)
                 (herdrel-agents--column :field 'badge :index (1+ index))))))

(defun herdrel-agents--format-cell (fn text)
  "Format plain TEXT with FN and use its original face as a fallback."
  (let ((value (when fn
                 (condition-case err
                     (funcall fn (substring-no-properties text))
                   (error
                    (let ((key (cons fn (car err))))
                      (unless (member key herdrel-agents--formatter-errors)
                        (push key herdrel-agents--formatter-errors)
                        (message "Herdrel column formatter failed: %s"
                                 (error-message-string err))))
                    nil)))))
    (when (stringp value)
      ;; A formatter may return a shared constant or style only part of it.
      (let ((face (get-text-property 0 'face text)))
        (setq text (copy-sequence value))
        (when face
          (add-face-text-property 0 (length text) face t text))))
    (replace-regexp-in-string "[[:cntrl:]]+" " " text)))

(defun herdrel-agents--cells (columns rec status helpers now by-priority folded)
  "Collect and measure COLUMNS for REC, STATUS and HELPERS at NOW.
When BY-PRIORITY is non-nil, use compact marks.
Show a count for FOLDED helpers."
  (let* ((pinned (herdrel-terminal-pinned-p rec))
         (cells (make-vector (length columns) nil))
         populated)
    (dolist (col columns)
      (let* ((field (herdrel-agents--col-field col))
             (index (herdrel-agents--col-index col))
             (value
              (cond
               ((herdrel-agents--col-fallback col)
                (unless populated (plist-get rec :address)))
               ((eq field 'badge)
                (when helpers
                  (let ((top (herdrel-agents--max-urgency helpers #'cadr)))
                    (propertize (if folded (format "▸%d" (length helpers)) "▾")
                                'face (if (and folded top
                                               (not (equal top "idle")))
                                          (herdrel-agents--section-face top)
                                        'shadow)))))
               ((eq field 'pin)
                (when pinned (propertize "★" 'face 'herdrel-pinned)))
               ((eq field 'status-duration)
                (propertize (herdrel-agents--status-duration rec now)
                            'face 'shadow))
               ((eq field 'status)
                (herdrel-agents--status-mark status
                                             (and by-priority (not pinned))))
               (t (when-let* ((text (herdrel-terminal-field rec field)))
                    (pcase field
                      ((or 'program 'agent)
                       (propertize text
                                   'face
                                   (if (member status '("idle" "finished"))
                                       'herdrel-status-idle
                                     'font-lock-function-name-face)))
                      ((or 'machine 'address 'title)
                       (propertize text 'face 'shadow))
                      ('cwd
                       (if (herdrel-address-machine (plist-get rec :address))
                           text
                         (abbreviate-file-name text)))
                      (_ text)))))))
        (when value
          (let ((text (herdrel-agents--format-cell
                       (herdrel-agents--col-formatter col) value)))
            (aset cells index text)
            (unless (string-empty-p text) (setq populated t))
            (setf (herdrel-agents--col-measured col)
                  (max (herdrel-agents--col-measured col)
                       (string-width text)))))))
    cells))

(defun herdrel-agents--column-name (field)
  "Return the overview header for FIELD."
  (pcase field
    ('pin "★")
    ('cwd "CWD")
    ('cwd-name "CWD Name")
    ('address "Addr")
    ('status-duration "Age")
    ('badge "▾")
    (_ (capitalize (symbol-name field)))))

(defun herdrel-agents--layout (parsed width)
  "Allocate shared columns from PARSED within WIDTH after measuring all rows."
  (let (columns minima growth divider)
    (dolist (col parsed)
      (let ((min (herdrel-agents--col-min col))
            (measured (herdrel-agents--col-measured col))
            (field (herdrel-agents--col-field col)))
        (when (or min (> measured 0))
          (let* ((natural (max measured
                               (string-width
                                (herdrel-agents--column-name field))))
                 (base (or min
                           (and (memq field herdrel-agents--protected-fields)
                                natural)
                           1))
                 (target (if min
                             (min (herdrel-agents--col-max col) natural)
                           natural)))
            (push col columns)
            (when (> base 1) (push (cons (1- base) col) minima))
            (when (> target base) (push (cons (- target base) col) growth))))))
    ;; Start at one character each.  Meet minima before sharing spare
    ;; space, satisfying smaller requests first in both passes.
    (setq divider (if (and (equal herdrel-agents-column-separator " │ ")
                           (< width (* 8 (length columns))))
                      " │"
                    herdrel-agents-column-separator))
    (let ((room (max 0 (- width (* (string-width divider) (1- (length columns)))
                          (length columns)))))
      (dolist (batch (list minima growth))
        (let ((remaining (length batch)))
          (dolist (request (sort batch (lambda (a b) (< (car a) (car b)))))
            (let ((extra (min (car request) (/ room remaining))))
              (cl-incf (herdrel-agents--col-width (cdr request)) extra)
              (cl-decf room extra)
              (cl-decf remaining)))))
      ;; Put spare space before the metadata, outside any fixed or capped value.
      (let ((tail columns))
        (while (and tail (memq (herdrel-agents--col-field (car tail))
                               herdrel-agents--trailing-fields))
          (setq tail (cdr tail)))
        (when (and tail (not (eq tail columns)))
          (setf (herdrel-agents--col-gap (car tail)) room))))
    ;; Reserve the divider's leading space for native alignment padding
    ;; even when a full cell uses a fallback CJK font.
    (setq columns (nreverse columns))
    (list columns (propertize (string-remove-prefix " " divider) 'face 'shadow)
          (vconcat
           (cl-loop for col in columns
                    for prefix = (if (string-prefix-p " " divider) 1 0)
                    then (string-width divider)
                    collect (list (herdrel-agents--column-name
                                   (herdrel-agents--col-field col))
                                  (+ prefix (herdrel-agents--col-width col)
                                     (herdrel-agents--col-gap col))
                                  nil :pad-right 0))))))

(defun herdrel-agents--print-entry (layout &optional address cells)
  "Print CELLS for ADDRESS or the shared column headings using LAYOUT."
  (pcase-let* ((`(,columns ,divider ,format) layout)
               (tabulated-list-format format)
               (tabulated-list-padding 0)
               (start (point)))
    (tabulated-list-print-entry
     address
     (vconcat
      (cl-loop for col in columns
               for descriptor across format
               for prefix = "" then divider
               for text = (if address
                              (or (aref cells (herdrel-agents--col-index col))
                                  "")
                            (propertize (car descriptor) 'face 'bold))
               for width = (herdrel-agents--col-width col)
               collect
               (concat prefix
                       (if (and (eq (herdrel-agents--col-field col) 'pin)
                                (equal text "★") (> (string-width text) width))
                           (propertize "*" 'face (get-text-property 0 'face text))
                         (herdrel-agents--truncate text width))))))
    (unless address
      (remove-list-of-text-properties
       start (point) '(tabulated-list-entry tabulated-list-id))
      (put-text-property start (point) 'herdrel-agents-column-header t))))

(defun herdrel-agents--format-helper-row (helper by-priority width)
  "Render a nested HELPER `(REC STATUS PREFIX)' sub-row for WIDTH.
BY-PRIORITY controls compact status mark formatting."
  (pcase-let* ((`(,rec ,status ,tree) helper)
               (addr (plist-get rec :address))
               (label (or (herdrel-terminal-field rec 'name)
                          (herdrel-terminal-field rec 'program)))
               (prefix (concat "    " (propertize tree 'face 'shadow)))
               (mark (herdrel-agents--status-mark status by-priority))
               (avail (max 10 (- width (string-width prefix)
                                 (string-width mark) 2)))
               (left (concat prefix
                             (propertize (herdrel-agents--truncate label avail)
                                         'face (if (equal status "idle")
                                                   'herdrel-status-idle
                                                 'default)))))
    (propertize (herdrel-agents--align-line left mark width)
                'herdrel-address addr
                'help-echo (format "Sub-agent %s (%s)" label addr))))

(defun herdrel-agents--sort-by-priority (items)
  "Sort ITEMS in place by urgency, then by most recent status change.
Stable sorting keeps Core order when both keys match."
  (sort items
        (lambda (x y)
          (let ((ux (herdrel-agents--urgency (cdr x)))
                (uy (herdrel-agents--urgency (cdr y))))
            (if (/= ux uy)
                (> ux uy)
              (let ((ax (plist-get (car x) :address))
                    (ay (plist-get (car y) :address)))
                (> (or (cdr (gethash ax herdrel-agents--changed)) 0.0)
                   (or (cdr (gethash ay herdrel-agents--changed)) 0.0))))))))

(defun herdrel-agents--priority-sections (items)
  "Group priority-sorted ITEMS into consecutive status sections."
  (let (sections)
    (dolist (item items)
      (let ((status (or (cdr item) "idle")))
        (unless (equal status (plist-get (car sections) :state))
          (push (list :id (concat "status-" status)
                      :label (herdrel-agents--section-label status)
                      :state status :members nil)
                sections))
        (push item (plist-get (car sections) :members))))
    (dolist (section sections)
      (setf (plist-get section :members)
            (nreverse (plist-get section :members))))
    (nreverse sections)))

(defun herdrel-agents--field-sections (items field)
  "Group ITEMS by FIELD (group or machine) in first-seen order."
  (let ((by-machine (eq field 'machine))
        (buckets (make-hash-table :test #'equal))
        order)
    (dolist (item items)
      (let ((name (herdrel-terminal-field (car item) field)))
        (unless (gethash name buckets) (push name order))
        (push item (gethash name buckets))))
    (mapcar (lambda (name)
              (list :id (if name
                            (format "%s-%s" field name)
                          (if by-machine "local" "ungrouped"))
                    :label (or name (if by-machine "Local" "Ungrouped"))
                    :target (or name (and by-machine 'local))
                    :members (nreverse (gethash name buckets))))
            (nreverse order))))

(cl-defun herdrel-agents--build-groups
    (all-records now &key (grouping 'priority) include-all
                 include-finished group-filter)
  "Compute ordered sections for `*herdrel-agents*' from ALL-RECORDS.
NOW is current float time for duration tracking.
GROUPING selects priority, group or machine.
INCLUDE-ALL keeps non-agent terminals.
INCLUDE-FINISHED keeps finished terminals and GROUP-FILTER restricts to a
logical group.  Returns `(:total N :needs N :groups GROUPS :helpers HT)'."
  (let* ((by-priority (eq grouping 'priority))
         (by-machine (eq grouping 'machine))
         (scoped (seq-filter
                  (lambda (r)
                    (and (or (equal (plist-get r :state) "live")
                             (and include-finished
                                  (equal (plist-get r :state) "finished")))
                         (or (null group-filter)
                             (equal (herdrel-terminal-group r) group-filter))))
                  all-records))
         (agents (seq-filter
                  (lambda (r)
                    (herdrel-agents--agent-p r include-all include-finished))
                  scoped))
         (listed (make-hash-table :test #'equal))
         (families (make-hash-table :test #'equal))
         (helpers-ht (make-hash-table :test #'equal))
         (nested (make-hash-table :test #'equal)))
    (herdrel-agents--track-changes agents now)
    (dolist (a agents)
      (puthash (plist-get a :address)
               (herdrel-agents--canonical-status a) listed))
    (dolist (k scoped)
      (when-let* ((p (herdrel-normalize-parent (plist-get k :parent))))
        ;; Keep remote children on their own machine in this view.
        (when (or (not by-machine)
                  (equal (herdrel-address-machine p)
                         (herdrel-terminal-field k 'machine)))
          (push k (gethash p families)))))
    (maphash (lambda (p kids) (puthash p (nreverse kids) families)) families)
    (dolist (a agents)
      (let* ((addr (plist-get a :address))
             (kids (herdrel-agents--build-helpers addr families listed)))
        (puthash addr kids helpers-ht)
        (dolist (h kids) (puthash (plist-get (car h) :address) t nested))))
    (let* ((top
            (mapcar
             (lambda (a)
               (let* ((addr (plist-get a :address))
                      (eff (herdrel-agents--max-urgency
                            (gethash addr helpers-ht)
                            (lambda (h)
                              (if (equal (cadr h) "done") "idle" (cadr h)))
                            (gethash addr listed))))
                 (cons a eff)))
             (seq-filter (lambda (a)
                           (or (herdrel-terminal-pinned-p a)
                               (not (gethash (plist-get a :address) nested))))
                         agents)))
           (ordered (if by-priority (herdrel-agents--sort-by-priority top) top))
           (needs (seq-count (lambda (a)
                               (equal (gethash (plist-get a :address) listed)
                                      "blocked"))
                             agents))
           pinned
           rest)
      (dolist (item ordered)
        (if (herdrel-terminal-pinned-p (car item))
            (push item pinned)
          (push item rest)))
      (setq rest (nreverse rest))
      (let ((groups (if by-priority
                        (herdrel-agents--priority-sections rest)
                      (herdrel-agents--field-sections rest grouping))))
        (when pinned
          (push (list :id "pinned" :label "Pinned" :state nil
                      :members (nreverse pinned))
                groups))
        (list :total (length agents) :needs needs
              :groups groups :helpers helpers-ht)))))

(defun herdrel-agents--find-prop (prop val)
  "Return first buffer position where text property PROP equals VAL, or nil."
  (let ((pos (point-min))
        (found nil))
    (while (and pos (not found) (< pos (point-max)))
      (if (equal (get-text-property pos prop) val)
          (setq found pos)
        (setq pos (next-single-property-change pos prop))))
    found))

(defun herdrel-agents--window (&optional candidate)
  "Keep one layout window, preferring CANDIDATE when replacing it."
  (unless (and (window-live-p herdrel-agents--layout-window)
               (eq (window-buffer herdrel-agents--layout-window)
                   (current-buffer)))
    (setq herdrel-agents--layout-window
          (or candidate (get-buffer-window (current-buffer) t))))
  herdrel-agents--layout-window)

(defun herdrel-agents--width ()
  "Return usable overview width, reserving one column at the edge."
  (if-let* ((win (herdrel-agents--window)))
      (max 1 (1- (window-body-width win)))
    80))

(defun herdrel-agents--header-line (total needs by-priority)
  "Show TOTAL terminals.  Include NEEDS unless grouped BY-PRIORITY."
  (concat
   " "
   (propertize (if herdrel-agents--show-all "Terminals" "Agents") 'face 'bold)
   (when (> total 0)
     (propertize (format " %d" total) 'face 'shadow))
   (when (and (not by-priority) (> needs 0))
     (propertize (format "  ·  %d need%s you" needs (if (= needs 1) "s" ""))
                 'face 'herdrel-status-blocked))
   (propertize
    (format "   [%s%s%s%s]   s:sort  a:%s  f:fin  G:grp  ?:menu"
            (pcase herdrel-agents--sort
              ('machine "By Machine")
              ('group "By Group")
              (_ "Priority"))
            (if herdrel-agents--show-all " · all" "")
            (if herdrel-agents--show-finished " · +fin" "")
            (if herdrel-agents--group-filter
                (concat " · g:" herdrel-agents--group-filter)
              "")
            (if herdrel-agents--show-all "agents" "all"))
    'face 'shadow)))

(defun herdrel-agents--prepare-section (group helpers columns now by-priority)
  "Measure GROUP and its HELPERS in COLUMNS at NOW for BY-PRIORITY display."
  (let* ((open (not (gethash (plist-get group :id)
                             herdrel-agents--folded-sections
                             herdrel-agents-fold)))
         (rows
          (when open
            (mapcar
             (lambda (item)
               (let* ((rec (car item))
                      (addr (plist-get rec :address))
                      (kids (gethash addr helpers))
                      (forced (seq-some (lambda (h) (equal (nth 1 h) "blocked"))
                                        kids))
                      (folded (and (not forced)
                                   (gethash addr herdrel-agents--helper-folds
                                            herdrel-agents-fold)))
                      (cells (herdrel-agents--cells
                              columns rec (cdr item) kids now
                              by-priority folded)))
                 (list cells rec kids forced folded)))
             (plist-get group :members)))))
    (list group open rows)))

(defun herdrel-agents--insert-section (section layout width by-priority)
  "Insert SECTION using LAYOUT and WIDTH, with compact marks if BY-PRIORITY."
  (pcase-let* ((`(,group ,open ,rows) section)
               (members (plist-get group :members))
               (face (herdrel-agents--section-face (plist-get group :state)))
               (left (concat " " (propertize (if open "▾" "▸") 'face 'shadow)
                             " "
                             (propertize (plist-get group :label) 'face face)
                             (when (or by-priority (not open))
                               (propertize (format " (%d)" (length members))
                                           'face 'shadow))))
               (top (unless (or open by-priority)
                      (herdrel-agents--max-urgency members #'cdr)))
               (heading (if (and top (not (equal top "idle")))
                            (herdrel-agents--align-line
                             left (herdrel-agents--status-mark top t) width)
                          left)))
    (insert (propertize heading
                        'herdrel-agents-section (plist-get group :id)
                        'herdrel-agents-target (plist-get group :target))
            "\n")
    (dolist (row rows)
      (pcase-let* ((`(,cells ,rec ,kids ,forced ,folded) row)
                   (addr (plist-get rec :address))
                   (start (point))
                   (fields (mapcar (lambda (key)
                                     (herdrel-terminal-field rec key))
                                   '(group name cwd address))))
        (herdrel-agents--print-entry layout addr cells)
        (add-text-properties
         start (1- (point))
         (list 'herdrel-address addr
               'herdrel-agents-parent (when (and kids (not forced)) addr)
               'help-echo (string-join (delq nil fields) " · ")))
        (unless folded
          (dolist (h kids)
            (insert (herdrel-agents--format-helper-row h by-priority width)
                    "\n")))))))

(defun herdrel-agents--render ()
  "Render `*herdrel-agents*' contents in place, preserving cursor target."
  (let* ((bol (line-beginning-position))
         (prev-addr (get-text-property bol 'herdrel-address))
         (prev-sec (get-text-property bol 'herdrel-agents-section))
         (prev-line (line-number-at-pos))
         (width (herdrel-agents--width))
         (columns (herdrel-agents--parse-columns))
         (by-priority (eq herdrel-agents--sort 'priority))
         (now (float-time))
         (all (when herdrel--state
                (herdrel-state-terminals-list
                 herdrel--state (not herdrel-agents--show-finished))))
         (model (herdrel-agents--build-groups
                 all now :grouping herdrel-agents--sort
                 :include-all herdrel-agents--show-all
                 :include-finished herdrel-agents--show-finished
                 :group-filter herdrel-agents--group-filter))
         (groups (plist-get model :groups))
         (helpers (plist-get model :helpers))
         (inhibit-read-only t))
    (setq herdrel-agents--dirty nil
          herdrel-agents--last-width width
          header-line-format
          (herdrel-agents--header-line (plist-get model :total)
                                       (plist-get model :needs)
                                       by-priority))
    (setq mode-name
          (format "Herdr[%s%s]"
                  (if (herdrel-connected-p)
                      (if by-priority "prio" (symbol-name herdrel-agents--sort))
                    "off")
                  (if herdrel-agents--group-filter
                      (concat " g:" herdrel-agents--group-filter)
                    "")))
    (erase-buffer)
    (if (null groups)
        (insert "\n  "
                (propertize
                 (cond
                  (herdrel-agents--group-filter
                   (format (concat "No matching terminals in group %s. "
                                   "Press `G' to clear filter.")
                           herdrel-agents--group-filter))
                  (herdrel-agents--show-all
                   "No matching Herdr Core terminals. Press `n' to run one.")
                  (t
                   (concat "Agents show up here once they report their status. "
                           "Press `a' to show all terminals.")))
                 'face 'shadow)
                "\n")
      ;; Measure all open sections before printing any of their rows.
      (let* ((sections
              (mapcar (lambda (group)
                        (herdrel-agents--prepare-section
                         group helpers columns now by-priority))
                      groups))
             (layout (when (seq-some #'cadr sections)
                       (herdrel-agents--layout columns width))))
        (when layout
          (herdrel-agents--print-entry layout))
        (dolist (section sections)
          (unless (eq section (car sections)) (insert "\n"))
          (herdrel-agents--insert-section section layout width by-priority))))
    ;; Restore point to the same agent or section header when possible.
    (goto-char (point-min))
    (if-let* ((pos (or (and prev-addr
                            (herdrel-agents--find-prop
                             'herdrel-address prev-addr))
                       (and prev-sec
                            (herdrel-agents--find-prop
                             'herdrel-agents-section prev-sec)))))
        (progn
          (goto-char pos)
          (beginning-of-line))
      ;; Keep TAB usable on the first section when opening the overview.
      (forward-line (max 0 (1- prev-line)))
      (when (get-text-property (point) 'herdrel-agents-column-header)
        (forward-line 1)))))

(defun herdrel-agents--revert (&rest _)
  "Redraw the overview from the current Core state."
  (herdrel-agents--render))

(defun herdrel-agents-refresh (&optional force)
  "Refresh the `*herdrel-agents*' buffer.
When called non-interactively without FORCE while `*herdrel-agents*' has no
visible window, marks it dirty and defers rendering until next display."
  (interactive '(t))
  (when-let* ((buf (get-buffer "*herdrel-agents*")))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'herdrel-agents-mode)
          (if (or force (herdrel-agents--window))
              (herdrel-agents--render)
            (setq herdrel-agents--dirty t)))))))

(defun herdrel-agents--on-pre-redisplay (window)
  "Refresh the overview when its layout WINDOW becomes visible or resizes."
  (when (and (derived-mode-p 'herdrel-agents-mode)
             (or (null window) (eq window (herdrel-agents--window window)))
             (or herdrel-agents--dirty
                 (not (equal herdrel-agents--last-width (herdrel-agents--width)))))
    (herdrel-agents--render)))

(defun herdrel-agents--cleanup ()
  "Cancel the duration timer when leaving Agents mode or killing the buffer."
  (when herdrel-agents--age-timer
    (cancel-timer herdrel-agents--age-timer)
    (setq herdrel-agents--age-timer nil)))

(defun herdrel-agents-toggle-fold ()
  "Toggle collapse state of the section or parent agent's helpers at point."
  (interactive)
  (let* ((pos (line-beginning-position))
         (sec (get-text-property pos 'herdrel-agents-section))
         (key (or sec (get-text-property pos 'herdrel-agents-parent)))
         (folds (if sec herdrel-agents--folded-sections herdrel-agents--helper-folds)))
    (when key
      (puthash key (not (gethash key folds herdrel-agents-fold)) folds)
      (herdrel-agents--render))))

(defun herdrel-agents-open ()
  "Open/attach the terminal at point, or toggle fold when on a section header."
  (interactive)
  (cond
   ((get-text-property (line-beginning-position) 'herdrel-agents-section)
    (herdrel-agents-toggle-fold))
   ((when-let* ((addr (get-text-property (line-beginning-position) 'herdrel-address)))
      (herdrel-open-terminal addr)
      t))))

(defun herdrel-agents-observe ()
  "Open the terminal at point in read-only observe mode."
  (interactive)
  (when-let* ((addr (get-text-property (line-beginning-position) 'herdrel-address)))
    (herdrel-open-terminal addr :observe t)))

(defun herdrel-agents-toggle-sort ()
  "Cycle the overview through priority, group and machine sections."
  (interactive)
  (setq herdrel-agents--sort
        (pcase herdrel-agents--sort
          ('priority 'group)
          ('group 'machine)
          (_ 'priority)))
  (herdrel-agents--render))

(defun herdrel-agents-toggle-all ()
  "Toggle showing only agents vs all terminals in `*herdrel-agents*'."
  (interactive)
  (setq herdrel-agents--show-all (not herdrel-agents--show-all))
  (herdrel-agents--render))

(defun herdrel-agents-toggle-finished ()
  "Toggle visibility of finished terminals in `*herdrel-agents*'."
  (interactive)
  (setq herdrel-agents--show-finished (not herdrel-agents--show-finished))
  (herdrel-agents--render))

(defun herdrel-agents-filter-group (group)
  "Filter `*herdrel-agents*' by logical GROUP (empty clears filter)."
  (interactive (list (herdrel-ui--prompt-group "Filter group (empty for all): ")))
  (setq herdrel-agents--group-filter (herdrel--nonempty group))
  (herdrel-agents--render))

(defvaralias 'herdrel-list-mode-map 'herdrel-agents-mode-map)

(defvar herdrel-agents-mode-map
  (herdrel-ui--bind-keys
   `(("RET"   . ,#'herdrel-agents-open)
     ("TAB"   . ,#'herdrel-agents-toggle-fold)
     ("<tab>" . ,#'herdrel-agents-toggle-fold)
     ("o"     . ,#'herdrel-agents-observe)
     ("s"     . ,#'herdrel-agents-toggle-sort)
     ("a"     . ,#'herdrel-agents-toggle-all)
     ("f"     . ,#'herdrel-agents-toggle-finished)
     ("G"     . ,#'herdrel-agents-filter-group)
     ("m"     . ,#'herdrel-set-group)
     ("n"     . ,#'herdrel-agents-run)
     ("N"     . ,#'herdrel-duplicate)
     ("t"     . ,#'herdrel-run-template)
     ("p"     . ,#'herdrel-toggle-pin)
     ("u"     . ,#'herdrel-mark-unread-command)
     ("r"     . ,#'herdrel-rename)
     ("S"     . ,#'herdrel-send)
     ("d"     . ,#'herdrel-diff)
     ("F"     . ,#'herdrel-find-file)
     ("i"     . ,#'herdrel-interrupt)
     ("k"     . ,#'herdrel-kill)
     ("x"     . ,#'herdrel-rm)
     ("g"     . ,#'herdrel-agents-refresh)
     ("q"     . ,#'herdrel-ui-quit-window)
     ("?"     . ,#'herdrel-agents-menu)))
  "Keymap for `herdrel-agents-mode'.")

;;;###autoload
(define-derived-mode herdrel-agents-mode special-mode "Herdr"
  "Major mode displaying Herdr Core agents and terminals in a grouped view.
Supports priority, group and machine sections, foldable sub-agents, group and
finished-terminal filtering, and one column header shared by all sections.
Press `?' for a menu.

\\{herdrel-agents-mode-map}"
  (setq-local truncate-lines t
              bidi-paragraph-direction 'left-to-right
              revert-buffer-function #'herdrel-agents--revert
              herdrel-agents--sort herdrel-agents-default-sort
              herdrel-agents--show-all herdrel-agents-include-non-agents
              herdrel-agents--show-finished nil
              herdrel-agents--group-filter nil
              herdrel-agents--folded-sections (make-hash-table :test #'equal)
              herdrel-agents--helper-folds (make-hash-table :test #'equal))
  (hl-line-mode 1)
  (setq-local herdrel-agents--dirty nil)
  (add-hook 'herdrel-ui-refresh-hook #'herdrel-agents-refresh)
  (add-hook 'pre-redisplay-functions #'herdrel-agents--on-pre-redisplay nil t)
  (add-hook 'change-major-mode-hook #'herdrel-agents--cleanup nil t)
  (add-hook 'kill-buffer-hook #'herdrel-agents--cleanup nil t)
  (unless herdrel-agents--age-timer
    (setq herdrel-agents--age-timer (run-with-timer 30 30 #'herdrel-agents-refresh))))

(cl-defun herdrel-ui--open-overview (&key (all nil all-p) finished group sort)
  "Open the unified `*herdrel-agents*' overview with optional view parameters.
ALL toggles showing non-agent terminals, FINISHED includes finished records,
GROUP filters by group, and SORT overrides `herdrel-agents-default-sort'."
  (herdrel-ensure-connected)
  (let ((buf (get-buffer-create "*herdrel-agents*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'herdrel-agents-mode)
        (herdrel-agents-mode))
      (when all-p
        (setq herdrel-agents--show-all (and all t)))
      (setq herdrel-agents--show-finished (and finished t)
            herdrel-agents--group-filter (herdrel--nonempty group))
      (when sort
        (setq herdrel-agents--sort sort))
      (setq herdrel-agents--dirty t))
    (let ((shown (herdrel-ui--display-buffer buf)))
      ;; Display can trigger redisplay itself.  Render only if still needed.
      (with-current-buffer buf
        (herdrel-agents--on-pre-redisplay nil))
      (when shown
        (message "herdrel: ? menu | RET open | TAB fold | s sort | a all | f fin | G grp | p pin")))))

;;;###autoload
(cl-defun herdrel-agents (&key (all herdrel-agents-include-non-agents) finished group sort)
  "Display the Herdr Core agent overview.
Defaults to showing agents (`ALL' from `herdrel-agents-include-non-agents').
Optional FINISHED, GROUP, and SORT customize the initial view."
  (interactive)
  (herdrel-ui--open-overview :all all :finished finished :group group :sort sort))

;;;###autoload
(cl-defun herdrel-list (&key (all t) finished group sort)
  "Display all Herdr Core terminals and agents in the unified grouped overview.
Opens the same view as `herdrel-agents' with `ALL' enabled by default so
plain shells and CLI sessions appear alongside agents.  Optional FINISHED,
GROUP, and SORT filter or sort the initial view."
  (interactive)
  (herdrel-ui--open-overview :all all :finished finished :group group :sort sort))

(defalias 'herdrel-list-mode #'herdrel-agents-mode)
(defalias 'herdrel-list-refresh #'herdrel-agents-refresh)

;;; `herdrel-machines-mode' (`tabulated-list-mode')

(defvar herdrel-machines-mode-map
  (herdrel-ui--bind-keys
   `(("a" . ,#'herdrel-machine-add) ("c" . ,#'herdrel-machine-connect)
     ("r" . ,#'herdrel-machine-rename) ("D" . ,#'herdrel-machine-rm)
     ("n" . ,#'herdrel-machines-run-on) ("g" . ,#'herdrel-machines-refresh)
     ("?" . ,#'herdrel-machines-menu)))
  "Keymap for `herdrel-machines-mode'.")

;;;###autoload
(define-derived-mode herdrel-machines-mode tabulated-list-mode "Herdr-Machines"
  "Major mode listing remote Herdr Core machines.
Press `?' for an interactive keybinding menu.

\\{herdrel-machines-mode-map}"
  (setq tabulated-list-format
        [("Name" 14 t) ("State" 12 t) ("Target" 24 t)
         ("Host" 16 t) ("Version" 10 t) ("Why" 0 nil)]
        tabulated-list-padding 1
        tabulated-list-entries #'herdrel-machines--entries)
  (tabulated-list-init-header))

(defun herdrel-machines--entries ()
  "Build `tabulated-list-entries' from `herdrel--machines'."
  (mapcar (lambda (m)
            (let ((name (or (plist-get m :name) "")))
              (list name (vconcat (mapcar (lambda (k) (or (plist-get m k) ""))
                                          '(:name :state :target :host :version :why))))))
          herdrel--machines))

(defun herdrel-machines-refresh ()
  "Refresh remote machine list from Core."
  (interactive)
  (herdrel-refresh-machines)
  (when-let* ((buf (get-buffer "*herdrel-machines*")))
    (with-current-buffer buf
      (when (derived-mode-p 'herdrel-machines-mode)
        (tabulated-list-revert t)))))

(defun herdrel-machines-run-on ()
  "Start a new terminal on the machine at point."
  (interactive)
  (when-let* ((m (tabulated-list-get-id)))
    (let ((line (read-string (format "Command on %s (empty for shell): " m))))
      (herdrel-create-terminal :on m :line (herdrel--nonempty line)))))

;;;###autoload
(defun herdrel-machines ()
  "Display the Herdr Core remote machines buffer via `pop-to-buffer'."
  (interactive)
  (herdrel-ensure-connected)
  (let ((buf (get-buffer-create "*herdrel-machines*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'herdrel-machines-mode)
        (herdrel-machines-mode))
      (herdrel-machines-refresh))
    (pop-to-buffer buf)
    (message "herdrel-machines: ? menu | a add | c connect | r rename | D forget | n run")))

;;; Interactive commands: switching, navigation & attention

;;;###autoload
(defun herdrel-switch (address)
  "Switch to or attach Core terminal ADDRESS via `completing-read'."
  (interactive (list (herdrel-read-terminal "Switch to Herdr terminal: " t)))
  (herdrel-open-terminal address))

;;;###autoload
(defun herdrel-attach (address &optional resumed)
  "Attach to Core terminal ADDRESS (with prefix arg RESUMED, join passively)."
  (interactive (list (herdrel-read-terminal "Attach terminal: " t)
                     current-prefix-arg))
  (herdrel-open-terminal address :resumed (and resumed t)))

;;;###autoload
(defun herdrel-observe (address)
  "Open Core terminal ADDRESS in read-only observe mode (never takes size)."
  (interactive (list (herdrel-read-terminal "Observe terminal: " t)))
  (herdrel-open-terminal address :observe t))

;;;###autoload
(defun herdrel-next-attention ()
  "Jump to the next live terminal needing attention (blocked/error > unread done)."
  (interactive)
  (herdrel-ensure-connected)
  (let* ((cur (bound-and-true-p herdrel-vt--address))
         (cands (seq-filter (lambda (pair) (herdrel-terminal-attention-rank (car pair)))
                            (herdrel-ui-ordered-terminals t)))
         (addrs (mapcar (lambda (p) (plist-get (car p) :address))
                        (sort cands (lambda (a b)
                                      (< (herdrel-terminal-attention-rank (car a))
                                         (herdrel-terminal-attention-rank (car b))))))))
    (unless addrs (user-error "No Herdr terminals currently need attention"))
    (let ((pos (and cur (seq-position addrs cur #'equal))))
      (herdrel-open-terminal (if (and pos (< (1+ pos) (length addrs)))
                                 (nth (1+ pos) addrs)
                               (car addrs))))))

(defun herdrel--cycle (delta)
  "Cycle through live Core terminals by DELTA (+1 or -1)."
  (herdrel-ensure-connected)
  (let* ((addrs (mapcar (lambda (p) (plist-get (car p) :address))
                        (herdrel-ui-ordered-terminals t)))
         (n (length addrs)))
    (when (zerop n) (user-error "No live Herdr terminals"))
    (let* ((cur (bound-and-true-p herdrel-vt--address))
           (idx (or (and cur (seq-position addrs cur #'equal)) -1)))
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

;;; Interactive commands: terminal lifecycle

(defun herdrel-ui--read-run-machine ()
  "Prompt for a Core machine, returning nil for local execution."
  (herdrel-refresh-machines)
  (herdrel--nonempty
   (completing-read "Machine (empty for local): "
                    (cons "" (mapcar (lambda (m) (plist-get m :name)) herdrel--machines))
                    nil t)))

(defun herdrel-ui--run-machine ()
  "Choose the interactive launch machine from the current buffer."
  (cond
   (current-prefix-arg (herdrel-ui--read-run-machine))
   ((or (not herdrel-run-inherit-machine) (derived-mode-p 'herdrel-agents-mode)) nil)
   (t
    (if-let* ((address (herdrel--current-buffer-address)))
        (herdrel-address-machine address)
      (when-let* ((prefix (file-remote-p default-directory)))
        (let ((matches (cl-loop for (machine . target) in herdrel-machine-tramp-alist
                                when (and (herdrel--nonempty machine)
                                          (stringp target)
                                          (equal prefix (string-remove-suffix "/" target)))
                                collect machine)))
          (if (length= (delete-dups matches) 1)
              (car matches)
            (herdrel-ui--read-run-machine))))))))

(defun herdrel-ui--read-command (machine)
  "Read a command for MACHINE, returning nil for the default shell."
  (herdrel--nonempty
   (read-string (if machine
                      (format "Command on %s (empty for default shell): "
                              machine)
                  "Command (empty for default shell): "))))

;;;###autoload
(defun herdrel-duplicate ()
  "Start a new terminal in the current terminal's machine, group and directory.
Use the terminal row at point or the current VT buffer.  Prompt only
for a new command, leaving it empty for the default shell."
  (interactive)
  (herdrel-ensure-connected)
  (let* ((address (if (derived-mode-p 'herdrel-agents-mode)
                      (get-text-property (line-beginning-position) 'herdrel-address)
                    (herdrel--current-buffer-address)))
         (record (and address herdrel--state (herdrel-state-terminal herdrel--state address)))
         (cwd (herdrel-terminal-cwd record))
         (group (herdrel-terminal-field record 'group))
         (machine (herdrel-address-machine address)))
    (unless record
      (user-error "Select a terminal row or switch to a current Herdrel terminal"))
    (unless cwd
      (user-error "No working directory reported for %s" address))
    (herdrel--dismiss-popup-frame)
    (herdrel-create-terminal :on machine :cwd cwd :group group
                             :line (herdrel-ui--read-command machine))))

(defun herdrel-ui--read-run-args (machine &optional group)
  "Read interactive arguments for `herdrel-run' on MACHINE, defaulting to GROUP."
  (let* ((cwd (unless machine
                (read-directory-name "Working directory: "
                                     (if (file-remote-p default-directory)
                                         (expand-file-name "~/")
                                       default-directory)
                                     nil t)))
         (line (herdrel-ui--read-command machine))
         (group (or (herdrel--nonempty group)
                    (herdrel--nonempty (herdrel-ui--prompt-group "Group (optional): ")))))
    (list machine group cwd line)))

;;;###autoload
(defun herdrel-run (&optional machine group cwd line)
  "Start a new Herdr Core terminal on MACHINE, or locally if nil.
From Lisp, use GROUP, CWD and command LINE without prompting.  Omit
CWD and LINE to use the Core defaults.  A nil GROUP leaves it ungrouped.
Interactively, respect `herdrel-run-inherit-machine'.  With a prefix
argument, choose the machine explicitly, leaving it empty for local."
  (interactive
   (progn
     (herdrel-ensure-connected)
     ;; A popup must not inherit the parent buffer's remote machine.
     (herdrel-ui--read-run-args
      (if (herdrel--dismiss-popup-frame)
          (and current-prefix-arg (herdrel-ui--read-run-machine))
        (herdrel-ui--run-machine)))))
  (herdrel-create-terminal :on machine :cwd cwd :line line :group (herdrel--nonempty group)))

(defun herdrel-agents-run (&optional prompt-all)
  "Start a terminal using the overview section or row at point.
In machine view use the selected machine.  In group view use the
selected group.  Ask for missing values.  With prefix PROMPT-ALL,
or in priority view, ask for both machine and group."
  (interactive "P")
  (herdrel-ensure-connected)
  (unless herdrel--state (user-error "Herdrel terminal state is unavailable"))
  (let* ((grouping herdrel-agents--sort)
         (pos (line-beginning-position))
         (addr (get-text-property pos 'herdrel-address))
         (target (unless prompt-all
                   (if (null addr)
                       (get-text-property pos 'herdrel-agents-target)
                     (pcase grouping
                       ('machine (or (herdrel-address-machine addr) 'local))
                       ('group (when-let* ((rec (herdrel-state-terminal herdrel--state addr)))
                                 (herdrel-terminal-field rec 'group))))))))
    (herdrel--dismiss-popup-frame)
    (apply #'herdrel-run
           (herdrel-ui--read-run-args
            (if (and target (eq grouping 'machine))
                (unless (eq target 'local) target)
              (herdrel-ui--read-run-machine))
            (and (eq grouping 'group) target)))))

;;;###autoload
(defun herdrel-run-template ()
  "Start a new Core terminal from a configured `templates.list' template."
  (interactive)
  (herdrel-ensure-connected)
  (let ((valid (seq-filter (lambda (tpl) (not (plist-get tpl :error))) (herdrel-list-templates))))
    (unless valid (user-error "No valid Herdr Core templates found"))
    (herdrel--dismiss-popup-frame)
    (let* ((by-name (make-hash-table :test #'equal))
           (names (mapcar (lambda (tpl)
                            (let ((n (plist-get tpl :name)))
                              (puthash n tpl by-name)
                              n))
                          valid))
           (completion-extra-properties
            (list :annotation-function
                  (lambda (cand)
                    (when-let* ((desc (plist-get (gethash cand by-name) :description)))
                      (format "  %s" (propertize desc 'face 'shadow))))))
           (chosen (completing-read "Template: " names nil t))
           (cmd (plist-get (gethash chosen by-name) :command)))
      (herdrel-create-terminal
       :argv (when (vectorp cmd) (append cmd nil))
       :line (when (stringp cmd) cmd)
       :cwd (read-directory-name "Working directory: " default-directory nil t)
       :name chosen
       :task (herdrel--nonempty (read-string "Initial message/task (optional): "))
       :group (herdrel--nonempty (herdrel-ui--prompt-group "Group (optional): "))))))

;;;###autoload
(defun herdrel-send (address text)
  "Send TEXT to Core terminal ADDRESS via `terminal.send'."
  (interactive
   (let* ((addr (herdrel-ui--current-or-prompt-address "Send to terminal: " t))
          (msg (read-string (format "Send to %s: " addr))))
     (list addr msg)))
  (herdrel-send-text address text)
  (message "herdrel: sent to %s" address))

;;;###autoload
(defun herdrel-interrupt (address)
  "Interrupt foreground program in Core terminal ADDRESS."
  (interactive (list (herdrel-ui--current-or-prompt-address "Interrupt terminal: " t)))
  (herdrel-interrupt-terminal address)
  (message "herdrel: interrupted %s" address))

;;;###autoload
(defun herdrel-kill (address)
  "Explicitly terminate Core terminal ADDRESS after confirmation."
  (interactive (list (herdrel-ui--current-or-prompt-address "Kill terminal: " t)))
  (let* ((children (when herdrel--state
                     (seq-filter
                      (lambda (r)
                        (and (equal (plist-get r :state) "live")
                             (equal (herdrel-normalize-parent (plist-get r :parent)) address)))
                      (herdrel-state-terminals-list herdrel--state t))))
         (prompt (if children
                     (format "Kill terminal %s (and %d live sub-agent(s))? "
                             address (length children))
                   (format "Kill terminal %s? " address))))
    (when (yes-or-no-p prompt)
      (herdrel-kill-terminal address)
      (message "herdrel: killed %s" address))))

;;;###autoload
(defun herdrel-rm (address)
  "Remove finished terminal record ADDRESS from Core."
  (interactive (list (herdrel-ui--current-or-prompt-address "Remove finished terminal: " nil)))
  (herdrel-remove-terminal address)
  (message "herdrel: removed %s" address))

;;;###autoload
(defun herdrel-rename (address new-name)
  "Rename terminal ADDRESS to NEW-NAME using the `herdrel.name' label."
  (interactive
   (let* ((addr (herdrel-ui--current-or-prompt-address "Rename terminal: " nil))
          (rec (and herdrel--state (herdrel-state-terminal herdrel--state addr)))
          (cur (if rec (herdrel-terminal-display-name rec) "")))
     (list addr (read-string (format "New name for %s: " addr) cur))))
  (herdrel-rename-terminal address new-name)
  (message "herdrel: renamed %s -> %s" address new-name))

;;;###autoload
(defun herdrel-toggle-pin (address)
  "Toggle shared `herdr.pinned' state on terminal ADDRESS."
  (interactive (list (herdrel-ui--current-or-prompt-address "Pin/unpin terminal: " t)))
  (herdrel-ensure-connected)
  (let* ((rec (and herdrel--state (herdrel-state-terminal herdrel--state address)))
         (next (not (and rec (herdrel-terminal-pinned-p rec)))))
    (herdrel-set-pinned address next)
    (message "herdrel: %s %s" (if next "pinned" "unpinned") address)))

;;;###autoload
(defun herdrel-mark-unread-command (address)
  "Mark terminal ADDRESS unread (`herdr.seen=<turn - 1>')."
  (interactive (list (herdrel-ui--current-or-prompt-address "Mark unread: " t)))
  (herdrel-mark-unread address)
  (message "herdrel: marked %s unread" address))

;;; Interactive commands: logical groups & restart recovery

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
   (let* ((old (herdrel-ui--prompt-group "Rename group: " t))
          (new (read-string (format "New name for %s: " old) old)))
     (list old new)))
  (herdrel-group-rename old-name new-name)
  (message "herdrel: renamed group %s -> %s" old-name new-name))

;;;###autoload
(defun herdrel-group-remove (name)
  "Delete logical group NAME (terminals inside keep running)."
  (interactive (list (herdrel-ui--prompt-group "Delete group: " t)))
  (when (yes-or-no-p (format "Delete group %s (terminals stay alive)? " name))
    (herdrel-group-delete name)
    (message "herdrel: deleted group %s" name)))

;;;###autoload
(defun herdrel-set-group (address group)
  "Assign terminal ADDRESS to logical GROUP (empty clears group)."
  (interactive
   (let ((addr (herdrel-ui--current-or-prompt-address "Assign group for terminal: " t)))
     (list addr (herdrel-ui--prompt-group (format "Group for %s (empty clears): " addr)))))
  (herdrel-terminal-set-group address group)
  (message "herdrel: assigned %s -> %s" address (or (herdrel--nonempty group) "(none)")))

;;;###autoload
(defun herdrel-restore-group (group)
  "Passively attach (`:resumed t') all live terminals belonging to GROUP."
  (interactive (list (herdrel-ui--prompt-group "Restore group: " t)))
  (let ((matches (herdrel-ui-ordered-terminals t group)))
    (unless matches (user-error "No live terminals in group %s" group))
    (dolist (pair matches)
      (herdrel-open-terminal (plist-get (car pair) :address) :resumed t))
    (message "herdrel: restored %d terminal(s) in group %s" (length matches) group)))

;;; Interactive commands: remote machines

(defun herdrel-ui--current-or-prompt-machine (prompt)
  "Return machine at point in `*herdrel-machines*', or prompt with PROMPT."
  (or (and (derived-mode-p 'herdrel-machines-mode) (tabulated-list-get-id))
      (progn
        (herdrel-ensure-connected)
        (herdrel-refresh-machines)
        (completing-read prompt
                         (mapcar (lambda (m) (plist-get m :name)) herdrel--machines)
                         nil t))))

(defun herdrel-ui--maybe-refresh-machines ()
  "Refresh `*herdrel-machines*' buffer if open."
  (when (get-buffer "*herdrel-machines*") (herdrel-machines-refresh)))

;;;###autoload
(defun herdrel-machine-add (target &optional name via)
  "Add a remote Herdr Core machine TARGET (e.g. `ssh-host').
Optional NAME sets the display alias and VIA specifies a jump host."
  (interactive
   (list (read-string "Machine target (SSH host): ")
         (herdrel--nonempty (read-string "Display name (optional): "))
         (herdrel--nonempty (read-string "Via command (optional): "))))
  (herdrel-add-machine target :name name :via via)
  (herdrel-ui--maybe-refresh-machines)
  (message "herdrel: added machine %s" (or name target)))

;;;###autoload
(defun herdrel-machine-connect (machine)
  "Connect or reconnect remote MACHINE."
  (interactive (list (herdrel-ui--current-or-prompt-machine "Connect machine: ")))
  (herdrel-connect-machine machine)
  (herdrel-ui--maybe-refresh-machines)
  (message "herdrel: connected machine %s" machine))

;;;###autoload
(defun herdrel-machine-rename (machine new-name)
  "Rename remote MACHINE to NEW-NAME."
  (interactive
   (let ((m (herdrel-ui--current-or-prompt-machine "Rename machine: ")))
     (list m (read-string (format "New name for %s: " m) m))))
  (herdrel-rename-machine machine new-name)
  (herdrel-ui--maybe-refresh-machines)
  (message "herdrel: renamed machine %s -> %s" machine new-name))

;;;###autoload
(defun herdrel-machine-rm (machine)
  "Forget remote MACHINE (remote programs keep running)."
  (interactive (list (herdrel-ui--current-or-prompt-machine "Forget machine: ")))
  (when (yes-or-no-p (format "Forget machine %s (remote terminals stay alive)? " machine))
    (herdrel-remove-machine machine)
    (herdrel-ui--maybe-refresh-machines)
    (message "herdrel: removed machine %s" machine)))

;;; Interactive commands: files & git diff (local native + remote via Core)

(defun herdrel-ui--show-readonly-buffer (buf-name text setup-fn &optional line-num)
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

;;;###autoload
(defun herdrel-diff (address)
  "Show git diff for terminal ADDRESS's current working directory.
Runs `git diff' via Core `machine.exec' and displays it in `diff-mode'."
  (interactive (list (herdrel-ui--current-or-prompt-address "Diff for terminal: " t)))
  (herdrel-ensure-connected)
  (let* ((rec (and herdrel--state (herdrel-state-terminal herdrel--state address)))
         (cwd (and rec (herdrel-terminal-cwd rec)))
         (machine (herdrel-address-machine address))
         (res (herdrel-exec-via-core '("git" "diff") :machine machine :cwd cwd :timeout 15))
         (out (plist-get res :stdout)))
    (unless (eql (plist-get res :code) 0)
      (user-error "Git diff failed in %s: %s"
                  (or cwd address) (string-trim (or (plist-get res :stderr) ""))))
    (if (string-empty-p out)
        (message "herdrel: no unstaged git changes in %s" (or cwd address))
      (herdrel--dismiss-popup-frame)
      (herdrel-ui--show-readonly-buffer
       (format "*herdrel-diff: %s*" address) out
       (lambda ()
         (diff-mode)
         (when (and (not machine) cwd (file-directory-p cwd))
           (setq-local default-directory (file-name-as-directory cwd))))))))

(defun herdrel-ui--show-remote-file (machine path text &optional line-num)
  "Display remote file TEXT from MACHINE at PATH in a read-only buffer.
When LINE-NUM is a positive integer, move point to that line."
  (herdrel-ui--show-readonly-buffer
   (format "*herdrel-file: %s:%s*" machine path) text
   (lambda () (let ((buffer-file-name path)) (set-auto-mode t)))
   line-num))

;;;###autoload
(defun herdrel-find-file (address)
  "Open a file relative to terminal ADDRESS's working directory.
Use `find-file' locally or through a configured TRAMP mapping.
For unmapped remote machines, read files through Core in read-only mode."
  (interactive (list (herdrel-ui--current-or-prompt-address "File in terminal: " t)))
  (herdrel-ensure-connected)
  (let* ((rec (and herdrel--state (herdrel-state-terminal herdrel--state address)))
         (cwd (and rec (herdrel-terminal-cwd rec)))
         (machine (herdrel-address-machine address))
         (tramp-dir (and machine
                         (herdrel-tramp-path machine (or cwd "/")))))
    (herdrel--dismiss-popup-frame)
    (if (or (not machine) tramp-dir)
        (let ((default-directory
               (cond (tramp-dir (file-name-as-directory tramp-dir))
                     ((and cwd (file-directory-p cwd)) (file-name-as-directory cwd))
                     (t default-directory))))
          (call-interactively #'find-file))
      (let* ((path (read-string (format "Remote file on %s (cwd %s): "
                                        machine (or cwd "~"))))
             (res (herdrel-read-file-via-core path :machine machine :cwd cwd)))
        (herdrel-ui--show-remote-file machine path (plist-get res :text))))))

;;; Composable prefix keymap (user opts in; zero global bindings claimed)

(defvar herdrel-command-map
  (herdrel-ui--bind-keys
   `(("A" . ,#'herdrel-agents) ("l" . ,#'herdrel-list) ("s" . ,#'herdrel-switch)
     ("a" . ,#'herdrel-next-attention) ("n" . ,#'herdrel-next) ("p" . ,#'herdrel-prev)
     ("r" . ,#'herdrel-run) ("t" . ,#'herdrel-run-template) ("o" . ,#'herdrel-observe)
     ("S" . ,#'herdrel-send) ("w" . ,#'herdrel-send-region) ("C" . ,#'herdrel-compose)
     ("U" . ,#'herdrel-put-file) ("j" . ,#'herdrel-project-switch)
     ("J" . ,#'herdrel-project-run) ("L" . ,#'herdrel-project-list)
     ("K" . ,#'herdrel-project-run-agent)
     ("i" . ,#'herdrel-interrupt) ("k" . ,#'herdrel-kill) ("x" . ,#'herdrel-rm)
     ("R" . ,#'herdrel-rename) ("P" . ,#'herdrel-toggle-pin)
     ("u" . ,#'herdrel-mark-unread-command) ("g" . ,#'herdrel-set-group)
     ("G" . ,#'herdrel-restore-group) ("m" . ,#'herdrel-machines)
     ("d" . ,#'herdrel-diff) ("f" . ,#'herdrel-find-file)
     ("c" . ,#'herdrel-connect) ("q" . ,#'herdrel-disconnect) ("?" . ,#'herdrel-menu)))
  "Composable keymap for `herdrel' commands (not bound globally by default).
Bind it to your preferred prefix, e.g.:
  (keymap-global-set \"C-c h\" herdrel-command-map)")

;;; Built-in `transient' interactive keybinding menus (zero external deps)

;;;###autoload (autoload 'herdrel-agents-menu "herdrel-ui" nil t)
(transient-define-prefix herdrel-agents-menu ()
  "Interactive keybinding menu for `herdrel-agents-mode'."
  [["View & Filter"
    ("RET" "Open / toggle section" herdrel-agents-open)
    ("TAB" "Toggle fold (section/helpers)" herdrel-agents-toggle-fold)
    ("o"   "Observe (read-only)" herdrel-agents-observe)
    ("s"   "Cycle Priority / Group / Machine" herdrel-agents-toggle-sort)
    ("a"   "Toggle Agents-only / All" herdrel-agents-toggle-all)
    ("f"   "Toggle finished" herdrel-agents-toggle-finished)
    ("G"   "Filter by group" herdrel-agents-filter-group)]
   ["Actions"
    ("p" "Toggle pin" herdrel-toggle-pin)
    ("u" "Mark unread" herdrel-mark-unread-command)
    ("r" "Rename" herdrel-rename)
    ("m" "Set group" herdrel-set-group)
    ("S" "Send text" herdrel-send)
    ("d" "Git diff" herdrel-diff)
    ("F" "Find file" herdrel-find-file)]
   ["Lifecycle"
    ("n" "New terminal" herdrel-agents-run)
    ("N" "Duplicate terminal" herdrel-duplicate)
    ("t" "New from template" herdrel-run-template)
    ("i" "Interrupt" herdrel-interrupt)
    ("k" "Kill terminal" herdrel-kill)
    ("x" "Remove finished" herdrel-rm)
    ("g" "Refresh" herdrel-agents-refresh)
    ("q" "Quit window" herdrel-ui-quit-window)]])

(defalias 'herdrel-list-menu #'herdrel-agents-menu)

;;;###autoload (autoload 'herdrel-machines-menu "herdrel-ui" nil t)
(transient-define-prefix herdrel-machines-menu ()
  "Interactive keybinding menu for `herdrel-machines-mode'."
  [["Remote Machines"
    ("a" "Add machine" herdrel-machine-add)
    ("c" "Connect / reconnect" herdrel-machine-connect)
    ("r" "Rename machine" herdrel-machine-rename)
    ("D" "Forget machine" herdrel-machine-rm)
    ("n" "Run terminal on machine" herdrel-machines-run-on)
    ("g" "Refresh" herdrel-machines-refresh)
    ("q" "Quit window" quit-window)]])

;;;###autoload (autoload 'herdrel-menu "herdrel-ui" nil t)
(transient-define-prefix herdrel-menu ()
  "Top-level interactive command menu for `herdrel'."
  [["Navigate"
    ("A" "Agents overview" herdrel-agents)
    ("l" "List all terminals" herdrel-list)
    ("s" "Switch terminal" herdrel-switch)
    ("a" "Next needing attention" herdrel-next-attention)
    ("j" "Project switch" herdrel-project-switch)
    ("J" "Project new terminal" herdrel-project-run)
    ("K" "Project new agent" herdrel-project-run-agent)
    ("L" "Project list" herdrel-project-list)
    ("n" "Next terminal" herdrel-next)
    ("p" "Previous terminal" herdrel-prev)]
   ["Run & Collaborate"
    ("r" "New terminal" herdrel-run)
    ("t" "New from template" herdrel-run-template)
    ("o" "Observe (read-only)" herdrel-observe)
    ("C" "Compose prompt buffer" herdrel-compose)
    ("w" "Send region" herdrel-send-region)
    ("S" "Send text" herdrel-send)
    ("U" "Upload file (put)" herdrel-put-file)
    ("d" "Git diff" herdrel-diff)
    ("f" "Find file" herdrel-find-file)]
   ["Manage"
    ("P" "Toggle pin" herdrel-toggle-pin)
    ("u" "Mark unread" herdrel-mark-unread-command)
    ("R" "Rename" herdrel-rename)
    ("g" "Assign group" herdrel-set-group)
    ("G" "Restore group" herdrel-restore-group)
    ("i" "Interrupt" herdrel-interrupt)
    ("k" "Kill terminal" herdrel-kill)]
   ["Core & Machines"
    ("m" "Remote machines" herdrel-machines)
    ("c" "Connect" herdrel-connect)
    ("q" "Disconnect" herdrel-disconnect)]])

(provide 'herdrel-ui)
;;; herdrel-ui.el ends here
