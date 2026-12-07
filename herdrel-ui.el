;;; herdrel-ui.el --- Native Emacs UI & interactive commands for herdrel -*- lexical-binding: t; -*-

;; Copyright (C) 2026

;;; Commentary:

;; Provides Emacs-native workflows over Herdr Core without external UI
;; dependencies:
;; - `herdrel-list': `tabulated-list-mode' overview of terminals & agents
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
(declare-function herdrel-tramp-path "herdrel-extras" (machine path))
(declare-function herdrel-send-region "herdrel-extras" (beg end address &optional instruction))
(declare-function herdrel-compose "herdrel-extras" (&optional address))
(declare-function herdrel-put-file "herdrel-extras" (address local-file &optional insert-path))
(declare-function herdrel-project-run "herdrel-extras" ())
(declare-function herdrel-project-switch "herdrel-extras" ())
(declare-function herdrel-project-list "herdrel-extras" ())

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

;;; Formatting & Ordering helpers (pure, unit-testable)

(defun herdrel-ui--format-status (record)
  "Return a propertized status string for terminal RECORD."
  (let* ((state (plist-get record :state))
         (reason (plist-get record :reason))
         (word (herdrel-terminal-status-word record))
         (turn (or (plist-get record :turn) 0)))
    (cond
     ((equal state "finished")
      (propertize (format "fin:%s" (or reason "exit")) 'face 'herdrel-status-idle))
     ((equal reason "signaled")
      (propertize "lost" 'face 'herdrel-status-blocked))
     ((equal reason "spawn_pending")
      (propertize "spawning" 'face 'herdrel-status-working))
     ((member word '("blocked" "error"))
      (propertize word 'face 'herdrel-status-blocked))
     ((equal word "working")
      (propertize "working" 'face 'herdrel-status-working))
     ((equal word "done")
      (propertize (format "done#%d" turn) 'face 'herdrel-status-done))
     ((and word (not (string-empty-p word)))
      (propertize word 'face 'herdrel-status-idle))
     (t
      (propertize "live" 'face 'herdrel-status-idle)))))

(defun herdrel-ui--sort-key (record)
  "Return numeric priority key for sorting RECORD (pinned & urgent first)."
  (let ((pinned (if (herdrel-terminal-pinned-p record) 0 1))
        (live (if (equal (plist-get record :state) "live") 0 1))
        (rank (pcase (herdrel-terminal-status-word record)
                ("blocked" 0)
                ("error" 0)
                ("done" 1)
                ("working" 2)
                (_ 3))))
    (+ (* pinned 100) (* live 10) rank)))

(defun herdrel-ui-ordered-terminals (&optional live-only group-filter status-filter)
  "Return sorted terminal records, placing sub-agents under parents.
When LIVE-ONLY is non-nil, include only live terminals.  Optional
GROUP-FILTER and STATUS-FILTER restrict results by group or status word."
  (let* ((all (if herdrel--state
                  (herdrel-state-terminals-list herdrel--state live-only)
                nil))
         (filtered
          (seq-filter
           (lambda (r)
             (and (or (null group-filter)
                      (equal (herdrel-terminal-group r) group-filter))
                  (or (null status-filter)
                      (equal (herdrel-terminal-status-word r) status-filter))))
           all))
         (by-addr (make-hash-table :test 'equal))
         (children (make-hash-table :test 'equal))
         (roots nil))
    (dolist (r filtered)
      (puthash (plist-get r :address) r by-addr))
    (dolist (r filtered)
      (let ((parent (herdrel-normalize-parent (plist-get r :parent))))
        (if (and parent (gethash parent by-addr))
            (push r (gethash parent children))
          (push r roots))))
    (setq roots (sort roots (lambda (a b)
                              (< (herdrel-ui--sort-key a)
                                 (herdrel-ui--sort-key b)))))
    (let (result)
      (cl-labels ((walk (rec depth)
                    (push (cons rec depth) result)
                    (let ((kids (sort (copy-sequence
                                       (gethash (plist-get rec :address) children))
                                      (lambda (a b)
                                        (< (herdrel-ui--sort-key a)
                                           (herdrel-ui--sort-key b))))))
                      (dolist (k kids)
                        (walk k (1+ depth))))))
        (dolist (r roots)
          (walk r 0)))
      (nreverse result))))

;;; Rich `completion-metadata' for `completing-read'

(defun herdrel-ui--completion-table (records)
  "Build a `completing-read' table from RECORDS with `herdrel-terminal' metadata."
  (let ((by-addr (make-hash-table :test 'equal))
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
                            (cwd (if rec (abbreviate-file-name (or (herdrel-terminal-cwd rec) "")) ""))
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
  (or (and (derived-mode-p 'herdrel-list-mode) (tabulated-list-get-id))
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

;;; `herdrel-list-mode' (`tabulated-list-mode')

(defcustom herdrel-list-subagent-prefix "└─ "
  "Prefix shown before sub-agent addresses in `herdrel-list'."
  :type 'string
  :group 'herdrel)

(defun herdrel-list--col-pin (rec _depth)
  "Format pinned indicator column for terminal REC."
  (if (herdrel-terminal-pinned-p rec)
      (propertize "★" 'face 'herdrel-pinned)
    ""))

(defun herdrel-list--col-status (rec _depth)
  "Format OSC 7501 status column for terminal REC."
  (herdrel-ui--format-status rec))

(defun herdrel-list--col-address (rec depth)
  "Format Core address column for terminal REC at tree DEPTH."
  (let ((addr (or (plist-get rec :address) "")))
    (if (> depth 0)
        (concat (make-string (* 2 (1- depth)) ?\s)
                herdrel-list-subagent-prefix
                addr)
      addr)))

(defun herdrel-list--col-agent (rec _depth)
  "Format agent/program name column for terminal REC."
  (let* ((status (plist-get rec :status))
         (app (and (listp status) (plist-get status :app)))
         (tpl (plist-get rec :template))
         (fg (plist-get (plist-get rec :foreground) :name)))
    (or (and (stringp app) (not (string-empty-p app)) app)
        (and (stringp tpl) (not (string-empty-p tpl)) tpl)
        (and (stringp fg) (not (string-empty-p fg)) fg)
        "")))

(defun herdrel-list--col-group (rec _depth)
  "Format logical group column for terminal REC."
  (or (herdrel-terminal-group rec) ""))

(defun herdrel-list--col-workspace (rec _depth)
  "Format read-only workspace/space column for terminal REC."
  (or (herdrel-terminal-workspace rec) ""))

(defun herdrel-list--col-name (rec _depth)
  "Format display name/title column for terminal REC."
  (herdrel-terminal-display-name rec))

(defun herdrel-list--col-machine (rec _depth)
  "Format Core machine column for terminal REC."
  (or (herdrel-address-machine (plist-get rec :address)) "local"))

(defun herdrel-list--col-foreground (rec _depth)
  "Format foreground process name column for terminal REC."
  (let ((fg (plist-get (plist-get rec :foreground) :name)))
    (if (stringp fg) fg "")))

(defun herdrel-list--col-cwd (rec _depth)
  "Format working directory column for terminal REC."
  (propertize (abbreviate-file-name (or (herdrel-terminal-cwd rec) ""))
              'face 'shadow))

(defun herdrel-list--col-foreground-cwd (rec _depth)
  "Format combined foreground process and CWD column for terminal REC."
  (let* ((fg (plist-get (plist-get rec :foreground) :name))
         (cwd (abbreviate-file-name (or (herdrel-terminal-cwd rec) ""))))
    (if (and (stringp fg) (not (string-empty-p fg)))
        (format "%s  %s" fg (propertize cwd 'face 'shadow))
      (propertize cwd 'face 'shadow))))

(defvar herdrel-list-column-specs
  `((pin            . ("P" 2 t ,#'herdrel-list--col-pin))
    (status         . ("Status" 11 t ,#'herdrel-list--col-status))
    (address        . ("Address" 16 t ,#'herdrel-list--col-address))
    (agent          . ("Agent" 12 t ,#'herdrel-list--col-agent))
    (workspace      . ("Workspace" 16 t ,#'herdrel-list--col-workspace))
    (group          . ("Group" 12 t ,#'herdrel-list--col-group))
    (name           . ("Name / Title" 26 t ,#'herdrel-list--col-name))
    (machine        . ("Machine" 10 t ,#'herdrel-list--col-machine))
    (foreground     . ("Foreground" 14 t ,#'herdrel-list--col-foreground))
    (cwd            . ("CWD" 0 nil ,#'herdrel-list--col-cwd))
    (foreground-cwd . ("Foreground / CWD" 0 nil ,#'herdrel-list--col-foreground-cwd)))
  "Built-in column definitions for `herdrel-list-columns'.
Each entry is `(KEY . (TITLE WIDTH SORTABLE FORMAT-FN))' where FORMAT-FN
is called with `(RECORD DEPTH)' and returns a display string.")

(defcustom herdrel-list-columns
  '(pin status address group name machine foreground-cwd)
  "Ordered columns displayed in `herdrel-list'.
Each element may be:
- A built-in column key from `herdrel-list-column-specs': `pin', `status',
  `address', `agent', `workspace', `group', `name', `machine', `foreground',
  `cwd', or `foreground-cwd'.
- A cons `(KEY . WIDTH)' overriding the width of a built-in column.
- A custom list `(TITLE WIDTH SORTABLE FORMAT-FN)' where FORMAT-FN takes
  `(RECORD DEPTH)' and returns a string."
  :type '(repeat
          (choice
           (const :tag "Pinned star" pin)
           (const :tag "Status" status)
           (const :tag "Address" address)
           (const :tag "Agent" agent)
           (const :tag "Workspace" workspace)
           (const :tag "Group" group)
           (const :tag "Name / Title" name)
           (const :tag "Machine" machine)
           (const :tag "Foreground" foreground)
           (const :tag "CWD" cwd)
           (const :tag "Foreground / CWD" foreground-cwd)
           (cons :tag "Built-in column with custom width" symbol integer)
           (list :tag "Custom column"
                 (string :tag "Title")
                 (integer :tag "Width")
                 (boolean :tag "Sortable")
                 (function :tag "Formatter (REC DEPTH)"))))
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'herdrel-list-refresh)
           (herdrel-list-refresh)))
  :group 'herdrel)

(defvar-local herdrel-list--live-only t "When non-nil, hide finished terminals.")
(defvar-local herdrel-list--group-filter nil "Active logical group filter, or nil.")
(defvar-local herdrel-list--status-filter nil "Active status word filter, or nil.")
(defvar-local herdrel-list--column-formatters nil
  "List of resolved `(REC DEPTH)' column formatter functions.")

(defun herdrel-list--resolve-column (spec)
  "Resolve column SPEC into `(TITLE WIDTH SORTABLE FORMAT-FN)'."
  (cond
   ((symbolp spec)
    (or (alist-get spec herdrel-list-column-specs)
        (error "Herdrel-list: unknown column %S" spec)))
   ((and (consp spec) (symbolp (car spec)) (integerp (cdr spec)))
    (let ((base (or (alist-get (car spec) herdrel-list-column-specs)
                    (error "Herdrel-list: unknown column %S" (car spec)))))
      (list (nth 0 base) (cdr spec) (nth 2 base) (nth 3 base))))
   ((and (listp spec) (= (length spec) 4)
         (stringp (nth 0 spec)) (integerp (nth 1 spec))
         (functionp (nth 3 spec)))
    spec)
   (t
    (error "Herdrel-list: invalid column specification %S" spec))))

(defun herdrel-list--sync-columns ()
  "Synchronize `tabulated-list-format' and formatters with `herdrel-list-columns'."
  (let* ((specs (mapcar #'herdrel-list--resolve-column
                        (or herdrel-list-columns '(address))))
         (fmt (vconcat (mapcar (lambda (s) (list (nth 0 s) (nth 1 s) (nth 2 s)))
                               specs)))
         (fns (mapcar (lambda (s) (nth 3 s)) specs)))
    (setq herdrel-list--column-formatters fns)
    (unless (equal tabulated-list-format fmt)
      (setq tabulated-list-format fmt)
      (tabulated-list-init-header))))

(defvar herdrel-list-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'herdrel-list-open)
    (define-key map (kbd "o") #'herdrel-list-observe)
    (define-key map (kbd "n") #'herdrel-run)
    (define-key map (kbd "t") #'herdrel-run-template)
    (define-key map (kbd "p") #'herdrel-toggle-pin)
    (define-key map (kbd "u") #'herdrel-mark-unread-command)
    (define-key map (kbd "i") #'herdrel-interrupt)
    (define-key map (kbd "k") #'herdrel-kill)
    (define-key map (kbd "x") #'herdrel-rm)
    (define-key map (kbd "r") #'herdrel-rename)
    (define-key map (kbd "m") #'herdrel-set-group)
    (define-key map (kbd "S") #'herdrel-send)
    (define-key map (kbd "d") #'herdrel-diff)
    (define-key map (kbd "F") #'herdrel-find-file)
    (define-key map (kbd "f") #'herdrel-list-toggle-finished)
    (define-key map (kbd "G") #'herdrel-list-filter-group)
    (define-key map (kbd "s") #'herdrel-list-filter-status)
    (define-key map (kbd "g") #'herdrel-list-refresh)
    (define-key map (kbd "?") #'herdrel-list-menu)
    map)
  "Keymap for `herdrel-list-mode'.")

;;;###autoload
(define-derived-mode herdrel-list-mode tabulated-list-mode "Herdr-List"
  "Major mode listing Herdr Core terminals and OSC 7501 agent statuses.
Press `?' for an interactive keybinding menu.

\\{herdrel-list-mode-map}"
  (setq tabulated-list-padding 1)
  (setq tabulated-list-entries #'herdrel-list--entries)
  (herdrel-list--sync-columns)
  (add-hook 'herdrel-ui-refresh-hook #'herdrel-list--auto-refresh))

(defun herdrel-list--entries ()
  "Build `tabulated-list-entries' from `herdrel--state'."
  (unless herdrel-list--column-formatters
    (herdrel-list--sync-columns))
  (let ((fns herdrel-list--column-formatters))
    (mapcar
     (lambda (pair)
       (let* ((rec (car pair))
              (depth (cdr pair))
              (addr (plist-get rec :address)))
         (list addr (vconcat (mapcar (lambda (fn) (or (funcall fn rec depth) ""))
                                     fns)))))
     (herdrel-ui-ordered-terminals herdrel-list--live-only
                                   herdrel-list--group-filter
                                   herdrel-list--status-filter))))

(defun herdrel-list-refresh ()
  "Refresh the `*herdrel-list*' buffer."
  (interactive)
  (when-let* ((buf (get-buffer "*herdrel-list*")))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'herdrel-list-mode)
          (herdrel-list--sync-columns)
          (setq mode-name
                (format "Herdr-List[%s%s%s]"
                        (if (herdrel-connected-p) "on" "off")
                        (if herdrel-list--group-filter
                            (concat " g:" herdrel-list--group-filter) "")
                        (if herdrel-list--status-filter
                            (concat " s:" herdrel-list--status-filter) "")))
          (tabulated-list-revert t))))))

(defun herdrel-list--auto-refresh ()
  "Refresh `*herdrel-list*' if open when Core state changes."
  (when (get-buffer "*herdrel-list*")
    (herdrel-list-refresh)))

(defun herdrel-list-open ()
  "Attach to and display the terminal on the current row."
  (interactive)
  (when-let* ((addr (tabulated-list-get-id)))
    (herdrel-open-terminal addr)))

(defun herdrel-list-observe ()
  "Open the terminal on the current row in read-only observe mode."
  (interactive)
  (when-let* ((addr (tabulated-list-get-id)))
    (herdrel-open-terminal addr :observe t)))

(defun herdrel-list-toggle-finished ()
  "Toggle visibility of finished terminals in `*herdrel-list*'."
  (interactive)
  (setq herdrel-list--live-only (not herdrel-list--live-only))
  (herdrel-list-refresh))

(defun herdrel-list-filter-group (group)
  "Filter `*herdrel-list*' by logical GROUP (empty clears filter)."
  (interactive
   (list (completing-read "Filter group (empty for all): "
                          (cons "" (herdrel-group-names)) nil nil)))
  (setq herdrel-list--group-filter (unless (string-empty-p group) group))
  (herdrel-list-refresh))

(defun herdrel-list-filter-status (status)
  "Filter `*herdrel-list*' by OSC 7501 STATUS (empty clears filter)."
  (interactive
   (list (completing-read "Filter status (empty for all): "
                          '("" "blocked" "error" "done" "working" "idle") nil t)))
  (setq herdrel-list--status-filter (unless (string-empty-p status) status))
  (herdrel-list-refresh))

;;;###autoload
(defun herdrel-list ()
  "Display the Herdr Core terminal & agent overview buffer via `pop-to-buffer'."
  (interactive)
  (herdrel-ensure-connected)
  (let ((buf (get-buffer-create "*herdrel-list*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'herdrel-list-mode)
        (herdrel-list-mode))
      (herdrel-list-refresh))
    (pop-to-buffer buf)
    (message "herdrel-list: ? menu | RET open | o observe | n new | p pin | u unread | m group | d diff")))

;;; `herdrel-machines-mode' (`tabulated-list-mode')

(defvar herdrel-machines-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "a") #'herdrel-machine-add)
    (define-key map (kbd "c") #'herdrel-machine-connect)
    (define-key map (kbd "r") #'herdrel-machine-rename)
    (define-key map (kbd "D") #'herdrel-machine-rm)
    (define-key map (kbd "n") #'herdrel-machines-run-on)
    (define-key map (kbd "g") #'herdrel-machines-refresh)
    (define-key map (kbd "?") #'herdrel-machines-menu)
    map)
  "Keymap for `herdrel-machines-mode'.")

;;;###autoload
(define-derived-mode herdrel-machines-mode tabulated-list-mode "Herdr-Machines"
  "Major mode listing remote Herdr Core machines.
Press `?' for an interactive keybinding menu.

\\{herdrel-machines-mode-map}"
  (setq tabulated-list-format
        [("Name" 14 t)
         ("State" 12 t)
         ("Target" 24 t)
         ("Host" 16 t)
         ("Version" 10 t)
         ("Why" 0 nil)])
  (setq tabulated-list-padding 1)
  (setq tabulated-list-entries #'herdrel-machines--entries)
  (tabulated-list-init-header))

(defun herdrel-machines--entries ()
  "Build `tabulated-list-entries' from `herdrel--machines'."
  (mapcar
   (lambda (m)
     (let ((name (or (plist-get m :name) "")))
       (list name
             (vector name
                     (or (plist-get m :state) "")
                     (or (plist-get m :target) "")
                     (or (plist-get m :host) "")
                     (or (plist-get m :version) "")
                     (or (plist-get m :why) "")))))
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
      (herdrel-create-terminal :on m :line (unless (string-empty-p line) line)))))

;;;###autoload
(defun herdrel-machines ()
  "Display the Herdr Core remote machines buffer via `pop-to-buffer'."
  (interactive)
  (herdrel-ensure-connected)
  (herdrel-refresh-machines)
  (let ((buf (get-buffer-create "*herdrel-machines*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'herdrel-machines-mode)
        (herdrel-machines-mode))
      (tabulated-list-revert t))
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
  (let* ((cur (and (boundp 'herdrel-vt--address) herdrel-vt--address))
         (cands (seq-filter
                 (lambda (pair) (herdrel-terminal-attention-rank (car pair)))
                 (herdrel-ui-ordered-terminals t)))
         (sorted (sort cands
                       (lambda (a b)
                         (< (herdrel-terminal-attention-rank (car a))
                            (herdrel-terminal-attention-rank (car b))))))
         (addrs (mapcar (lambda (p) (plist-get (car p) :address)) sorted)))
    (unless addrs
      (user-error "No Herdr terminals currently need attention"))
    (let* ((pos (and cur (seq-position addrs cur #'equal)))
           (next (if (and pos (< (1+ pos) (length addrs)))
                     (nth (1+ pos) addrs)
                   (car addrs))))
      (herdrel-open-terminal next))))

(defun herdrel--cycle (delta)
  "Cycle through live Core terminals by DELTA (+1 or -1)."
  (herdrel-ensure-connected)
  (let* ((addrs (mapcar (lambda (p) (plist-get (car p) :address))
                        (herdrel-ui-ordered-terminals t)))
         (n (length addrs)))
    (when (zerop n)
      (user-error "No live Herdr terminals"))
    (let* ((cur (and (boundp 'herdrel-vt--address) herdrel-vt--address))
           (idx (or (and cur (seq-position addrs cur #'equal)) -1))
           (next (nth (mod (+ idx delta) n) addrs)))
      (herdrel-open-terminal next))))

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

;;;###autoload
(defun herdrel-run (&optional machine)
  "Start a new Herdr Core terminal (with prefix arg, select remote MACHINE)."
  (interactive
   (list (when current-prefix-arg
           (herdrel-ensure-connected)
           (herdrel-refresh-machines)
           (let ((names (cons "" (mapcar (lambda (m) (plist-get m :name)) herdrel--machines))))
             (let ((chosen (completing-read "Machine (empty for local): " names nil t)))
               (unless (string-empty-p chosen) chosen))))))
  (herdrel-ensure-connected)
  (let* ((cwd (unless machine (read-directory-name "Working directory: " default-directory nil t)))
         (line (read-string "Command (empty for default shell): "))
         (group (completing-read "Group (optional): " (cons "" (herdrel-group-names)) nil nil)))
    (herdrel-create-terminal :on machine
                             :cwd cwd
                             :line (unless (string-empty-p line) line)
                             :group (unless (string-empty-p group) group))))

;;;###autoload
(defun herdrel-run-template ()
  "Start a new Core terminal from a configured `templates.list' template."
  (interactive)
  (herdrel-ensure-connected)
  (let* ((templates (herdrel-list-templates))
         (valid (seq-filter (lambda (tpl) (not (plist-get tpl :error))) templates)))
    (unless valid
      (user-error "No valid Herdr Core templates found"))
    (let* ((by-name (make-hash-table :test 'equal))
           (names (mapcar (lambda (tpl)
                            (let ((n (plist-get tpl :name)))
                              (puthash n tpl by-name)
                              n))
                          valid))
           (completion-extra-properties
            (list :annotation-function
                  (lambda (cand)
                    (when-let* ((tpl (gethash cand by-name))
                                (desc (plist-get tpl :description)))
                      (format "  %s" (propertize desc 'face 'shadow))))))
           (chosen (completing-read "Template: " names nil t))
           (tpl (gethash chosen by-name))
           (cmd (plist-get tpl :command))
           (cwd (read-directory-name "Working directory: " default-directory nil t))
           (task (read-string "Initial message/task (optional): "))
           (group (completing-read "Group (optional): " (cons "" (herdrel-group-names)) nil nil)))
      (herdrel-create-terminal :argv (when (vectorp cmd) (append cmd nil))
                               :line (when (stringp cmd) cmd)
                               :cwd cwd
                               :name chosen
                               :task (unless (string-empty-p task) task)
                               :group (unless (string-empty-p group) group)))))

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
   (progn
     (herdrel-ensure-connected)
     (let* ((old (completing-read "Rename group: " (herdrel-group-names) nil t))
            (new (read-string (format "New name for %s: " old) old)))
       (list old new))))
  (herdrel-group-rename old-name new-name)
  (message "herdrel: renamed group %s -> %s" old-name new-name))

;;;###autoload
(defun herdrel-group-remove (name)
  "Delete logical group NAME (terminals inside keep running)."
  (interactive
   (progn
     (herdrel-ensure-connected)
     (list (completing-read "Delete group: " (herdrel-group-names) nil t))))
  (when (yes-or-no-p (format "Delete group %s (terminals stay alive)? " name))
    (herdrel-group-delete name)
    (message "herdrel: deleted group %s" name)))

;;;###autoload
(defun herdrel-set-group (address group)
  "Assign terminal ADDRESS to logical GROUP (empty clears group)."
  (interactive
   (progn
     (herdrel-ensure-connected)
     (let* ((addr (herdrel-ui--current-or-prompt-address "Assign group for terminal: " t))
            (grp (completing-read (format "Group for %s (empty clears): " addr)
                                  (cons "" (herdrel-group-names)) nil nil)))
       (list addr grp))))
  (herdrel-terminal-set-group address group)
  (message "herdrel: assigned %s -> %s" address (if (string-empty-p group) "(none)" group)))

;;;###autoload
(defun herdrel-restore-group (group)
  "Passively attach (`:resumed t') all live terminals belonging to GROUP."
  (interactive
   (progn
     (herdrel-ensure-connected)
     (list (completing-read "Restore group: " (herdrel-group-names) nil t))))
  (let* ((matches (herdrel-ui-ordered-terminals t group))
         (count 0))
    (unless matches
      (user-error "No live terminals in group %s" group))
    (dolist (pair matches)
      (let ((addr (plist-get (car pair) :address)))
        (herdrel-open-terminal addr :resumed t)
        (setq count (1+ count))))
    (message "herdrel: restored %d terminal(s) in group %s" count group)))

;;; Interactive commands: remote machines

;;;###autoload
(defun herdrel-machine-add (target &optional name via)
  "Add a remote Herdr Core machine TARGET (e.g. `ssh-host').
Optional NAME sets the display alias and VIA specifies a jump host."
  (interactive
   (list (read-string "Machine target (SSH host): ")
         (let ((n (read-string "Display name (optional): ")))
           (unless (string-empty-p n) n))
         (let ((v (read-string "Via command (optional): ")))
           (unless (string-empty-p v) v))))
  (herdrel-add-machine target :name name :via via)
  (when (get-buffer "*herdrel-machines*") (herdrel-machines-refresh))
  (message "herdrel: added machine %s" (or name target)))

;;;###autoload
(defun herdrel-machine-connect (machine)
  "Connect or reconnect remote MACHINE."
  (interactive
   (list (or (and (derived-mode-p 'herdrel-machines-mode) (tabulated-list-get-id))
             (progn
               (herdrel-ensure-connected)
               (herdrel-refresh-machines)
               (completing-read "Connect machine: "
                                (mapcar (lambda (m) (plist-get m :name)) herdrel--machines)
                                nil t)))))
  (herdrel-connect-machine machine)
  (when (get-buffer "*herdrel-machines*") (herdrel-machines-refresh))
  (message "herdrel: connected machine %s" machine))

;;;###autoload
(defun herdrel-machine-rename (machine new-name)
  "Rename remote MACHINE to NEW-NAME."
  (interactive
   (let* ((m (or (and (derived-mode-p 'herdrel-machines-mode) (tabulated-list-get-id))
                 (progn
                   (herdrel-ensure-connected)
                   (herdrel-refresh-machines)
                   (completing-read "Rename machine: "
                                    (mapcar (lambda (x) (plist-get x :name)) herdrel--machines)
                                    nil t))))
          (n (read-string (format "New name for %s: " m) m)))
     (list m n)))
  (herdrel-rename-machine machine new-name)
  (when (get-buffer "*herdrel-machines*") (herdrel-machines-refresh))
  (message "herdrel: renamed machine %s -> %s" machine new-name))

;;;###autoload
(defun herdrel-machine-rm (machine)
  "Forget remote MACHINE (remote programs keep running)."
  (interactive
   (list (or (and (derived-mode-p 'herdrel-machines-mode) (tabulated-list-get-id))
             (progn
               (herdrel-ensure-connected)
               (herdrel-refresh-machines)
               (completing-read "Forget machine: "
                                (mapcar (lambda (m) (plist-get m :name)) herdrel--machines)
                                nil t)))))
  (when (yes-or-no-p (format "Forget machine %s (remote terminals stay alive)? " machine))
    (herdrel-remove-machine machine)
    (when (get-buffer "*herdrel-machines*") (herdrel-machines-refresh))
    (message "herdrel: removed machine %s" machine)))

;;; Interactive commands: files & git diff (local native + remote via Core)

;;;###autoload
(defun herdrel-diff (address)
  "Show git diff for terminal ADDRESS's current working directory.
Runs `git diff' via Core `machine.exec' (works uniformly for local & remote)
and displays the result in built-in `diff-mode' via `pop-to-buffer'."
  (interactive (list (herdrel-ui--current-or-prompt-address "Diff for terminal: " t)))
  (herdrel-ensure-connected)
  (let* ((rec (and herdrel--state (herdrel-state-terminal herdrel--state address)))
         (cwd (and rec (herdrel-terminal-cwd rec)))
         (machine (herdrel-address-machine address))
         (res (herdrel-exec-via-core '("git" "diff")
                                     :machine machine :cwd cwd :timeout 15))
         (out (plist-get res :stdout))
         (err (plist-get res :stderr))
         (code (plist-get res :code)))
    (unless (eql code 0)
      (user-error "Git diff failed in %s: %s" (or cwd address) (string-trim err)))
    (if (string-empty-p out)
        (message "herdrel: no unstaged git changes in %s" (or cwd address))
      (let ((buf (get-buffer-create (format "*herdrel-diff: %s*" address))))
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert out))
          (diff-mode)
          (when (and (not machine) cwd (file-directory-p cwd))
            (setq-local default-directory (file-name-as-directory cwd)))
          (setq buffer-read-only t)
          (goto-char (point-min)))
        (pop-to-buffer buf)))))

;;;###autoload
(defun herdrel-find-file (address)
  "Open a file relative to terminal ADDRESS's working directory.
Local terminals use standard `find-file'; remote terminals read read-only
through Core `file.read' and display via `pop-to-buffer'."
  (interactive (list (herdrel-ui--current-or-prompt-address "File in terminal: " t)))
  (herdrel-ensure-connected)
  (let* ((rec (and herdrel--state (herdrel-state-terminal herdrel--state address)))
         (cwd (and rec (herdrel-terminal-cwd rec)))
         (machine (herdrel-address-machine address)))
    (let ((tramp-dir (and machine (fboundp 'herdrel-tramp-path)
                          (herdrel-tramp-path machine (or cwd "/")))))
      (cond
       ((not machine)
        (let ((default-directory (if (and cwd (file-directory-p cwd))
                                     (file-name-as-directory cwd)
                                   default-directory)))
          (call-interactively #'find-file)))
       (tramp-dir
        (let ((default-directory (file-name-as-directory tramp-dir)))
          (call-interactively #'find-file)))
       (t
        (let* ((path (read-string (format "Remote file on %s (cwd %s): "
                                          machine (or cwd "~"))))
               (res (herdrel-read-file-via-core path :machine machine :cwd cwd))
               (text (or (plist-get res :text) ""))
               (buf (get-buffer-create (format "*herdrel-file: %s:%s*" machine path))))
          (with-current-buffer buf
            (let ((inhibit-read-only t))
              (erase-buffer)
              (insert text))
            (let ((buffer-file-name path))
              (set-auto-mode t))
            (setq buffer-read-only t)
            (goto-char (point-min)))
          (pop-to-buffer buf)))))))

;;; Composable prefix keymap (user opts in; zero global bindings claimed)

(defvar herdrel-command-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "l") #'herdrel-list)
    (define-key map (kbd "s") #'herdrel-switch)
    (define-key map (kbd "a") #'herdrel-next-attention)
    (define-key map (kbd "n") #'herdrel-next)
    (define-key map (kbd "p") #'herdrel-prev)
    (define-key map (kbd "r") #'herdrel-run)
    (define-key map (kbd "t") #'herdrel-run-template)
    (define-key map (kbd "o") #'herdrel-observe)
    (define-key map (kbd "S") #'herdrel-send)
    (define-key map (kbd "w") #'herdrel-send-region)
    (define-key map (kbd "C") #'herdrel-compose)
    (define-key map (kbd "U") #'herdrel-put-file)
    (define-key map (kbd "j") #'herdrel-project-switch)
    (define-key map (kbd "J") #'herdrel-project-run)
    (define-key map (kbd "L") #'herdrel-project-list)
    (define-key map (kbd "i") #'herdrel-interrupt)
    (define-key map (kbd "k") #'herdrel-kill)
    (define-key map (kbd "x") #'herdrel-rm)
    (define-key map (kbd "R") #'herdrel-rename)
    (define-key map (kbd "P") #'herdrel-toggle-pin)
    (define-key map (kbd "u") #'herdrel-mark-unread-command)
    (define-key map (kbd "g") #'herdrel-set-group)
    (define-key map (kbd "G") #'herdrel-restore-group)
    (define-key map (kbd "m") #'herdrel-machines)
    (define-key map (kbd "d") #'herdrel-diff)
    (define-key map (kbd "f") #'herdrel-find-file)
    (define-key map (kbd "c") #'herdrel-connect)
    (define-key map (kbd "q") #'herdrel-disconnect)
    (define-key map (kbd "?") #'herdrel-menu)
    map)
  "Composable keymap for `herdrel' commands (not bound globally by default).
Bind it to your preferred prefix, e.g.:
  (keymap-global-set \"C-c h\" herdrel-command-map)")

;;; Built-in `transient' interactive keybinding menus (zero external deps)

;;;###autoload (autoload 'herdrel-list-menu "herdrel-ui" nil t)
(transient-define-prefix herdrel-list-menu ()
  "Interactive keybinding menu for `herdrel-list-mode'."
  [["View"
    ("RET" "Open / attach" herdrel-list-open)
    ("o"   "Observe (read-only)" herdrel-list-observe)
    ("d"   "Git diff" herdrel-diff)
    ("F"   "Find file" herdrel-find-file)]
   ["Agent & Group"
    ("p" "Toggle pin" herdrel-toggle-pin)
    ("u" "Mark unread" herdrel-mark-unread-command)
    ("r" "Rename" herdrel-rename)
    ("m" "Set group" herdrel-set-group)
    ("S" "Send text" herdrel-send)]
   ["Lifecycle"
    ("n" "New terminal" herdrel-run)
    ("t" "New from template" herdrel-run-template)
    ("i" "Interrupt" herdrel-interrupt)
    ("k" "Kill terminal" herdrel-kill)
    ("x" "Remove finished" herdrel-rm)]
   ["Filter & List"
    ("f" "Toggle finished" herdrel-list-toggle-finished)
    ("G" "Filter by group" herdrel-list-filter-group)
    ("s" "Filter by status" herdrel-list-filter-status)
    ("g" "Refresh" herdrel-list-refresh)
    ("q" "Quit window" quit-window)]])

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
    ("l" "List terminals" herdrel-list)
    ("s" "Switch terminal" herdrel-switch)
    ("a" "Next needing attention" herdrel-next-attention)
    ("j" "Project switch" herdrel-project-switch)
    ("J" "Project new terminal" herdrel-project-run)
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
