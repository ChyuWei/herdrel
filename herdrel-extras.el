;;; herdrel-extras.el --- Emacs ecosystem integrations for herdrel (P2) -*- lexical-binding: t; -*-

;; Copyright (C) 2026

;;; Commentary:

;; P2 Emacs ecosystem integrations built purely on Emacs built-ins
;; (zero extra external dependencies):
;; - P2.1: `herdrel-send-region' & `herdrel-compose' (Editor <-> Agent workflow)
;; - P2.2: `project.el' workflow (`herdrel-project-run/switch/list')
;; - P2.3: `bookmark.el' & `desktop.el' session persistence
;; - P2.4: `herdrel-mode-line-mode' (`global-mode-string') & `herdrel-notify-mode'
;; - P2.5: TRAMP mapping, `terminal.put_*' file upload, read-mode jump helpers
;; - P2.6: Optional `with-eval-after-load 'evil' adaptation

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'project)
(require 'bookmark)
(require 'desktop)
(require 'goto-addr)
(require 'ffap)
(require 'notifications)
(require 'herdrel-session)
(require 'herdrel-ui)

(declare-function ghostel-desktop-restore-buffer "ghostel" (file-name buffer-name misc-data))

;;; Customization

(defcustom herdrel-project-auto-group t
  "When non-nil, `herdrel-project-run' tags new terminals with the project name."
  :type 'boolean
  :group 'herdrel)

(defcustom herdrel-mode-line-show-when-idle nil
  "When non-nil, show `[H: 0]' in `global-mode-string' even when idle."
  :type 'boolean
  :group 'herdrel)

(defcustom herdrel-machine-tramp-alist nil
  "Optional alist mapping Core machine names to TRAMP prefixes.
Each entry is `(MACHINE . TRAMP-PREFIX)', e.g. `((\"box\" . \"/ssh:box:\"))'.
When configured, remote terminals on MACHINE sync `default-directory' to
TRAMP and `herdrel-find-file' opens writable TRAMP files instead of read-only
Core `file.read'."
  :type '(alist :key-type (string :tag "Core machine name")
                :value-type (string :tag "TRAMP prefix (e.g. /ssh:host:)"))
  :group 'herdrel)

(defcustom herdrel-put-chunk-size (* 512 1024)
  "Raw byte chunk size for `terminal.put_chunk' uploads (max 1 MiB)."
  :type 'integer
  :group 'herdrel)

(defcustom herdrel-vt-readonly-goto-address t
  "When non-nil, enable `goto-address-mode' in `herdrel' read-only modes."
  :type 'boolean
  :group 'herdrel)

(defcustom herdrel-evil-setup t
  "When non-nil, configure Evil keybindings when `evil' is loaded."
  :type 'boolean
  :group 'herdrel)

(defcustom herdrel-notify-sound nil
  "Optional sound alerts played by `herdrel-notify-mode'.
- nil (default): silent (no sound played).
- t: play sounds on both turn completion (`done') and `blocked'/`error'.
- `done': play only when an agent completes a turn.
- `blocked': play only when an agent becomes `blocked' or `error'."
  :type '(choice (const :tag "Disabled (silent)" nil)
                 (const :tag "Done and Blocked (Herdr App sounds)" t)
                 (const :tag "Done only" done)
                 (const :tag "Blocked/error only" blocked))
  :group 'herdrel)

(defcustom herdrel-notify-sound-when-visible nil
  "When non-nil, play `herdrel-notify-sound' even if the terminal is focused."
  :type 'boolean
  :group 'herdrel)

(defcustom herdrel-notify-sound-done 'bundled
  "Sound played when an agent completes a turn.
`bundled' uses Herdr App's bundled `assets/sounds/done.mp3'; `bell' calls
`ding'; a file path plays that custom audio file (falling back to bundled
if missing); nil disables the done sound."
  :type '(choice (const :tag "Bundled Herdr App done.mp3" bundled)
                 (const :tag "Emacs bell (ding)" bell)
                 (file :tag "Custom audio file")
                 (const :tag "Disabled" nil))
  :group 'herdrel)

(defcustom herdrel-notify-sound-blocked 'bundled
  "Sound played when an agent becomes `blocked' or `error'.
`bundled' uses Herdr App's bundled `assets/sounds/request.mp3'; `bell'
calls `ding'; a file path plays that custom audio file (falling back to
bundled if missing); nil disables the blocked sound."
  :type '(choice (const :tag "Bundled Herdr App request.mp3" bundled)
                 (const :tag "Emacs bell (ding)" bell)
                 (file :tag "Custom audio file")
                 (const :tag "Disabled" nil))
  :group 'herdrel)

(defcustom herdrel-notify-sound-players
  (append (when (eq system-type 'darwin) '(("afplay")))
          '(("paplay")
            ("pw-play")
            ("ffplay" "-nodisp" "-autoexit" "-loglevel" "quiet")
            ("mpg123" "-q")
            ("mpv" "--no-video" "--really-quiet")))
  "Ordered list of `(PROGRAM . ARGS)' MP3-capable audio players to try.
Matches Herdr App's player preference order and runs asynchronously."
  :type '(repeat (cons (string :tag "Executable")
                       (repeat (string :tag "Argument"))))
  :group 'herdrel)

(defconst herdrel--sounds-dir
  (expand-file-name
   "assets/sounds"
   (file-name-directory (or load-file-name buffer-file-name default-directory)))
  "Directory containing bundled Herdr App attention sounds.")

;;; =====================================================================
;;; P2.1: Editor <-> Agent Collaboration (`send-region` & Compose buffer)
;;; =====================================================================

(defun herdrel--mode-fence-lang ()
  "Derive a short Markdown code-fence language name from `major-mode'."
  (pcase (replace-regexp-in-string "\\(?:-ts\\)?-mode\\'" "" (symbol-name major-mode))
    ("emacs-lisp" "elisp")
    ((or "fundamental" "text") "")
    (lang lang)))

(defun herdrel-format-region-context (beg end &optional instruction)
  "Format region BEG..END with file path, line range, and fenced code block.
When INSTRUCTION is non-empty, prepend it above the code block."
  (let* ((l1 (line-number-at-pos beg))
         (l2 (line-number-at-pos (if (and (> end beg) (eq (char-before end) ?\n))
                                     (1- end) end)))
         (code (string-trim-right (buffer-substring-no-properties beg end) "\n"))
         (file (buffer-file-name))
         (root (and file (when-let* ((p (ignore-errors (project-current nil))))
                           (project-root p))))
         (label (cond ((and file root (file-in-directory-p file root))
                       (file-relative-name file root))
                      (file (abbreviate-file-name file))
                      (t (buffer-name))))
         (block (format "`%s:L%d%s`\n```%s\n%s\n```"
                        label l1 (if (= l1 l2) "" (format "-L%d" l2))
                        (herdrel--mode-fence-lang) code))
         (inst (and (stringp instruction) (string-trim instruction))))
    (if (and inst (not (string-empty-p inst)))
        (concat inst "\n\n" block)
      block)))

;;;###autoload
(defun herdrel-send-region (beg end address &optional instruction)
  "Send region BEG..END (with path & line numbers) to Core terminal ADDRESS.
With prefix arg, also prompt for an accompanying INSTRUCTION."
  (interactive
   (if (use-region-p)
       (list (region-beginning)
             (region-end)
             (herdrel-read-terminal "Send region to terminal: " t)
             (when current-prefix-arg
               (read-string "Instruction (optional): ")))
     (user-error "No active region to send")))
  (let ((payload (herdrel-format-region-context beg end instruction)))
    (herdrel-send-text address payload)
    (message "herdrel: sent region (%d chars) to %s" (length payload) address)))

;;; Dedicated Compose buffer (`herdrel-compose-mode')

(defvar-local herdrel-compose--target nil
  "Target Core terminal address for the current compose buffer.")
(defvar-local herdrel-compose--core-id nil
  "Core instance ID bound to `herdrel-compose--target'.")

(defvar herdrel-compose-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'herdrel-compose-send)
    (define-key map (kbd "C-c C-k") #'herdrel-compose-cancel)
    (define-key map (kbd "C-c C-t") #'herdrel-compose-change-target)
    map)
  "Keymap for `herdrel-compose-mode'.")

;;;###autoload
(define-derived-mode herdrel-compose-mode text-mode "Herdr-Compose"
  "Major mode for drafting multi-line prompts to send to a Herdr Agent.
\\{herdrel-compose-mode-map}"
  (herdrel-compose--update-header))

(defun herdrel-compose--update-header ()
  "Update `header-line-format' in the current compose buffer."
  (setq-local
   header-line-format
   (format " Herdr Compose -> %s  |  C-c C-c: send  |  C-c C-k: cancel  |  C-c C-t: target"
           (or herdrel-compose--target "(none)"))))

(defun herdrel-compose-change-target (address)
  "Switch the target Core terminal of the current compose buffer to ADDRESS."
  (interactive (list (herdrel-read-terminal "New target terminal: " t)))
  (setq herdrel-compose--target address
        herdrel-compose--core-id herdrel--core-id)
  (herdrel-compose--update-header)
  (message "herdrel: compose target -> %s" address))

(defun herdrel-compose-send ()
  "Send the current compose buffer contents to its target terminal and close."
  (interactive)
  (herdrel-ensure-connected)
  (unless herdrel-compose--target
    (setq herdrel-compose--target (herdrel-read-terminal "Send to terminal: " t)
          herdrel-compose--core-id herdrel--core-id))
  (when (and herdrel-compose--core-id herdrel--core-id
             (not (equal herdrel-compose--core-id herdrel--core-id)))
    (user-error
     "Compose target %s belongs to Core %s, not active Core %s (use C-c C-t to rebind)"
     herdrel-compose--target herdrel-compose--core-id herdrel--core-id))
  (let ((addr herdrel-compose--target)
        (text (string-trim (buffer-substring-no-properties (point-min) (point-max)))))
    (when (string-empty-p text)
      (user-error "Compose buffer is empty"))
    (herdrel-send-text addr text)
    (kill-buffer (current-buffer))
    (message "herdrel: sent prompt (%d chars) to %s" (length text) addr)))

(defun herdrel-compose-cancel ()
  "Discard the current compose buffer without sending."
  (interactive)
  (kill-buffer (current-buffer))
  (message "herdrel: compose canceled"))

;;;###autoload
(defun herdrel-compose (&optional address)
  "Open a dedicated compose buffer to draft a prompt for terminal ADDRESS.
If a region is active, pre-populates the buffer with the formatted region."
  (interactive
   (list (or (herdrel--current-buffer-address)
             (herdrel-read-terminal "Compose prompt for terminal: " t))))
  (let* ((core-id (or (and (boundp 'herdrel-vt--core-id) herdrel-vt--core-id)
                      herdrel--core-id))
         (prefill (when (use-region-p)
                    (concat (herdrel-format-region-context
                             (region-beginning) (region-end))
                            "\n\n")))
         (buf (get-buffer-create (format "*herdrel-compose: %s*" address))))
    (with-current-buffer buf
      (herdrel-compose-mode)
      (setq herdrel-compose--target address
            herdrel-compose--core-id core-id)
      (herdrel-compose--update-header)
      (when prefill
        (erase-buffer)
        (insert prefill)
        (goto-char (point-max))))
    (pop-to-buffer buf)))

;;; =====================================================================
;;; P2.2: `project.el' Workflow
;;; =====================================================================

(defun herdrel-project-root (&optional dir)
  "Return expanded root directory of the `project.el' project at DIR, or nil."
  (when-let* ((proj (ignore-errors (project-current nil dir))))
    (file-name-as-directory (expand-file-name (project-root proj)))))

(defun herdrel-project-name (&optional root)
  "Return short project name for ROOT (defaults to current project root)."
  (when-let* ((r (or root (herdrel-project-root))))
    (file-name-nondirectory (directory-file-name r))))

(defun herdrel--path-under-p (path dir)
  "Return non-nil if PATH is equal to or inside DIR (handles symlinks cleanly)."
  (let* ((p (file-name-as-directory (expand-file-name path)))
         (d (file-name-as-directory (expand-file-name dir)))
         (pt (file-name-as-directory (file-truename (directory-file-name p))))
         (dt (file-name-as-directory (file-truename (directory-file-name d)))))
    (or (string-prefix-p d p)
        (string-prefix-p dt pt))))

(defun herdrel-project-terminals (&optional root live-only)
  "Return ordered terminal `(RECORD . DEPTH)' pairs inside project ROOT.
When LIVE-ONLY is non-nil, include only live terminals."
  (let ((target (and root (file-name-as-directory (expand-file-name root)))))
    (if (null target)
        nil
      (seq-filter
       (lambda (pair)
         (let* ((rec (car pair))
                (addr (plist-get rec :address))
                (cwd (herdrel-terminal-cwd rec)))
           (and (not (herdrel-address-machine addr))
                (stringp cwd)
                (herdrel--path-under-p cwd target))))
       (herdrel-ui-ordered-terminals live-only)))))

;;;###autoload
(defun herdrel-project-run ()
  "Start a new Herdr Core terminal in the current `project.el' root."
  (interactive)
  (herdrel-ensure-connected)
  (let* ((root (or (herdrel-project-root)
                   (user-error "Not inside a `project.el' project")))
         (pname (herdrel-project-name root))
         (line (read-string (format "Command in %s (empty for shell): " pname))))
    (herdrel-create-terminal :cwd root
                             :line (unless (string-empty-p line) line)
                             :group (when herdrel-project-auto-group pname))))

;;;###autoload
(defun herdrel-project-switch ()
  "Switch to a live Herdr terminal belonging to the current `project.el' project."
  (interactive)
  (herdrel-ensure-connected)
  (let* ((root (or (herdrel-project-root)
                   (user-error "Not inside a `project.el' project")))
         (matches (herdrel-project-terminals root t)))
    (if (null matches)
        (if (yes-or-no-p (format "No live terminals in %s; start one? "
                                 (herdrel-project-name root)))
            (herdrel-project-run)
          (message "herdrel: canceled"))
      (let ((addr (completing-read
                   (format "Herdr terminal (%s): " (herdrel-project-name root))
                   (herdrel-ui--completion-table matches)
                   nil t)))
        (herdrel-open-terminal addr)))))

;;;###autoload
(defun herdrel-project-list ()
  "Open `*herdrel-agents*' filtered to the current `project.el' project group."
  (interactive)
  (let ((pname (or (herdrel-project-name)
                   (user-error "Not inside a `project.el' project"))))
    (herdrel-list :group pname)))

;;; =====================================================================
;;; P2.3: `bookmark.el' & `desktop.el' Session Persistence
;;; =====================================================================

;;;###autoload
(defun herdrel-bookmark-make-record ()
  "Create a `bookmark.el' record for the current `herdrel' terminal buffer."
  (let* ((addr (or herdrel-vt--address
                   (error "Buffer is not a live herdrel terminal")))
         (rec (and herdrel--state (herdrel-state-terminal herdrel--state addr)))
         (grp (and rec (herdrel-terminal-group rec))))
    `(,(format "herdrel:%s" addr)
      (herdrel-address . ,addr)
      (herdrel-core-id . ,herdrel-vt--core-id)
      (herdrel-observe . ,(and herdrel-vt--observe-p t))
      (herdrel-group . ,grp)
      (handler . herdrel-bookmark-jump))))

;;;###autoload
(defun herdrel-bookmark-jump (bookmark)
  "Restore and display the Herdr Core terminal stored in BOOKMARK."
  (let ((addr (bookmark-prop-get bookmark 'herdrel-address))
        (core-id (bookmark-prop-get bookmark 'herdrel-core-id))
        (obs (bookmark-prop-get bookmark 'herdrel-observe)))
    (unless (stringp addr)
      (error "Invalid herdrel bookmark: missing `herdrel-address'"))
    (herdrel-ensure-connected)
    (when (and core-id herdrel--core-id (not (equal core-id herdrel--core-id)))
      (user-error "Bookmark %s belongs to Core %s, not active Core %s"
                  addr core-id herdrel--core-id))
    (herdrel-open-terminal addr :observe obs :resumed (not obs))))

;;;###autoload
(defun herdrel-desktop-save-buffer (_desktop-dirname)
  "Return auxiliary `desktop.el' save data for the current `herdrel' VT buffer."
  (when herdrel-vt--address
    (list :address herdrel-vt--address
          :observe (and herdrel-vt--observe-p t)
          :core-id herdrel-vt--core-id)))

;;;###autoload
(defun herdrel-desktop-restore-buffer (file-name buffer-name misc-data)
  "Restore a saved `herdrel' terminal buffer from `desktop.el' MISC-DATA.
Delegates FILE-NAME, BUFFER-NAME, and MISC-DATA to
`ghostel-desktop-restore-buffer' when MISC-DATA is not a `herdrel' record."
  (if-let* ((addr (and (listp misc-data) (plist-get misc-data :address))))
      (condition-case err
          (let ((core-id (plist-get misc-data :core-id)))
            (herdrel-ensure-connected)
            (when (and core-id herdrel--core-id (not (equal core-id herdrel--core-id)))
              (error "Saved terminal %s belongs to Core %s, not active Core %s"
                     addr core-id herdrel--core-id))
            (herdrel-open-terminal addr
                                   :observe (plist-get misc-data :observe)
                                   :resumed (not (plist-get misc-data :observe))))
        (error
         (message "herdrel: could not restore terminal %s (%s)"
                  addr (error-message-string err))
         nil))
    (when (fboundp 'ghostel-desktop-restore-buffer)
      (ghostel-desktop-restore-buffer file-name buffer-name misc-data))))

(add-to-list 'desktop-buffer-mode-handlers
             '(ghostel-mode . herdrel-desktop-restore-buffer))

;;; =====================================================================
;;; P2.4: Global Mode-Line Indicator & `notifications.el' Alerts
;;; =====================================================================

(defvar herdrel-mode-line-string ""
  "Propertized status summary string for `global-mode-string'.")
(put 'herdrel-mode-line-string 'risky-local-variable t)

(defvar herdrel--mode-line-keymap
  (let ((map (make-sparse-keymap)))
    (define-key map [mode-line mouse-1] #'herdrel-next-attention)
    (define-key map [mode-line mouse-3] #'herdrel-list)
    map)
  "Mouse keymap for the `herdrel-mode-line-string' indicator.")

(defun herdrel-mode-line-counts (&optional state)
  "Return plist `(:urgent N :done N :working N)' across live terminals in STATE."
  (let ((st (or state herdrel--state))
        (urgent 0)
        (done 0)
        (working 0))
    (when st
      (dolist (rec (herdrel-state-terminals-list st t))
        (pcase (herdrel-terminal-status-word rec)
          ((or "blocked" "error") (setq urgent (1+ urgent)))
          ("done" (setq done (1+ done)))
          ("working" (setq working (1+ working))))))
    (list :urgent urgent :done done :working working)))

(defun herdrel-mode-line-format (&optional state)
  "Build the mode-line status summary string for STATE."
  (if (herdrel-connected-p)
      (let* ((c (herdrel-mode-line-counts state))
             (urgent (plist-get c :urgent))
             (done (plist-get c :done))
             (working (plist-get c :working))
             (parts
              (delq nil
                    (list (when (> urgent 0)
                            (propertize (format "%d!" urgent)
                                        'face 'herdrel-status-blocked))
                          (when (> done 0)
                            (propertize (format "%d✓" done)
                                        'face 'herdrel-status-done))
                          (when (> working 0)
                            (propertize (format "%d…" working)
                                        'face 'herdrel-status-working))))))
        (cond
         (parts (propertize (format " [H:%s]" (string-join parts " "))
                            'mouse-face 'mode-line-highlight
                            'help-echo "Herdr: mouse-1 next attention, mouse-3 list"
                            'local-map herdrel--mode-line-keymap))
         (herdrel-mode-line-show-when-idle
          (propertize " [H:0]"
                      'face 'shadow
                      'mouse-face 'mode-line-highlight
                      'help-echo "Herdr: idle (mouse-3 list)"
                      'local-map herdrel--mode-line-keymap))
         (t "")))
    ""))

(defun herdrel--update-mode-line ()
  "Refresh `herdrel-mode-line-string' and request mode-line redisplay."
  (setq herdrel-mode-line-string (herdrel-mode-line-format))
  (force-mode-line-update t))

;;;###autoload
(define-minor-mode herdrel-mode-line-mode
  "Show live Herdr Core agent status counts in `global-mode-string'."
  :global t
  :group 'herdrel
  (if herdrel-mode-line-mode
      (progn
        (add-to-list 'global-mode-string '("" herdrel-mode-line-string) t)
        (add-hook 'herdrel-ui-refresh-hook #'herdrel--update-mode-line)
        (herdrel--update-mode-line))
    (setq global-mode-string
          (delete '("" herdrel-mode-line-string) global-mode-string))
    (remove-hook 'herdrel-ui-refresh-hook #'herdrel--update-mode-line)
    (setq herdrel-mode-line-string "")
    (force-mode-line-update t)))

(defun herdrel--resolve-sound (kind)
  "Resolve configured sound for KIND (`done' or `blocked').
Returns `bell', a readable audio file path, or nil."
  (let* ((spec (if (eq kind 'blocked) herdrel-notify-sound-blocked herdrel-notify-sound-done))
         (bundled (expand-file-name (if (eq kind 'blocked) "request.mp3" "done.mp3")
                                    herdrel--sounds-dir))
         (bundled-ok (and (file-readable-p bundled) bundled)))
    (cond
     ((null spec) nil)
     ((eq spec 'bell) 'bell)
     ((eq spec 'bundled) bundled-ok)
     ((stringp spec) (if (file-readable-p (expand-file-name spec))
                         (expand-file-name spec) bundled-ok)))))

(defun herdrel--play-sound-file (file)
  "Play audio FILE asynchronously without blocking Emacs."
  (when (and (stringp file) (file-readable-p file))
    (if-let* ((player (seq-find (lambda (e) (executable-find (car e)))
                                herdrel-notify-sound-players)))
        (ignore-errors
          (make-process :name "herdrel-sound"
                        :command (append (list (executable-find (car player)))
                                         (cdr player)
                                         (list file))
                        :buffer nil :stderr nil :noquery t :connection-type 'pipe))
      (when (and (fboundp 'play-sound-file)
                 (not (string-suffix-p ".mp3" (downcase file))))
        (ignore-errors (play-sound-file file))))))

;;;###autoload
(defun herdrel-play-sound (kind)
  "Play the configured attention sound for KIND (`done' or `blocked')."
  (interactive (list (intern (completing-read "Play sound: " '("done" "blocked") nil t))))
  (unless (getenv "HERDR_APP_NO_SOUND")
    (pcase (herdrel--resolve-sound kind)
      ('bell (ding t))
      ((and (pred stringp) target) (herdrel--play-sound-file target)))))

(defun herdrel--notify-event (address kind title body urgency)
  "Send desktop notification and optional KIND sound for ADDRESS.
TITLE, BODY, and URGENCY are forwarded to `notifications-notify'."
  (let* ((buf (gethash address herdrel--buffers))
         (visible (and buf (herdrel--buffer-visible-in-focused-frame-p buf))))
    (when (and (or (eq herdrel-notify-sound t) (eq herdrel-notify-sound kind))
               (or herdrel-notify-sound-when-visible (not visible)))
      (herdrel-play-sound kind))
    (unless visible
      (ignore-errors (notifications-notify :title title :body body :urgency urgency)))))

(defun herdrel--notify-on-status (address _old new record)
  "Notify user when background terminal ADDRESS transitions to status NEW.
RECORD provides display metadata for the notification title."
  (when (member new '("blocked" "error"))
    (herdrel--notify-event
     address 'blocked
     (format "Herdr: %s (%s)" (or (plist-get record :name) address) new)
     (format "Terminal %s needs attention (%s)" address new)
     'critical)))

(defun herdrel--notify-on-turn (address turn record)
  "Notify user when background terminal ADDRESS completes TURN.
RECORD provides display metadata for the notification title."
  (when (and (integerp turn) (> turn 0))
    (herdrel--notify-event
     address 'done
     (format "Herdr: %s done" (or (plist-get record :name) address))
     (format "Terminal %s completed turn %d" address turn)
     'normal)))

;;;###autoload
(define-minor-mode herdrel-notify-mode
  "Send desktop notifications via `notifications.el' for background Herdr agents."
  :global t
  :group 'herdrel
  (if herdrel-notify-mode
      (progn
        (add-hook 'herdrel-status-change-hook #'herdrel--notify-on-status)
        (add-hook 'herdrel-turn-finished-hook #'herdrel--notify-on-turn))
    (remove-hook 'herdrel-status-change-hook #'herdrel--notify-on-status)
    (remove-hook 'herdrel-turn-finished-hook #'herdrel--notify-on-turn)))

;;; =====================================================================
;;; P2.5: TRAMP Mapping, `terminal.put_*` Upload & Read-Mode Navigation
;;; =====================================================================

(defun herdrel-tramp-prefix (machine)
  "Return configured TRAMP prefix for Core MACHINE, or nil if unmapped."
  (when (stringp machine)
    (cdr (assoc machine herdrel-machine-tramp-alist))))

(defun herdrel-tramp-path (machine path)
  "Build TRAMP path for PATH on Core MACHINE, or nil if MACHINE is unmapped."
  (when-let* ((prefix (herdrel-tramp-prefix machine)))
    (let ((clean-prefix (string-remove-suffix "/" prefix))
          (clean-path (if (string-prefix-p "/" path) path (concat "/" path))))
      (concat clean-prefix clean-path))))

(defun herdrel--random-hex-id ()
  "Generate a 32-char lowercase hex transfer ID for `terminal.put_begin'."
  (mapconcat (lambda (_) (format "%08x" (random #x100000000))) '(1 2 3 4) ""))

(defun herdrel-put-bytes (address filename raw-bytes)
  "Upload unibyte RAW-BYTES named FILENAME to Core terminal ADDRESS.
Uses chunked `terminal.put_begin/chunk/finish' for local terminals when
`put_chunks' is advertised, else `terminal.put'.  Returns `PutResult'."
  (herdrel-ensure-connected)
  (let* ((raw (herdrel-transport--as-unibyte raw-bytes))
         (total (string-bytes raw))
         (use-chunks (and (not (herdrel-address-machine address))
                          (herdrel-rpc-feature-p herdrel--conn "put_chunks")
                          (> total 0))))
    (when (> total (* 8 1024 1024))
      (user-error "File %s (%d bytes) exceeds Core 8 MiB upload limit" filename total))
    (if use-chunks
        (let ((transfer (herdrel--random-hex-id))
              (chunk-sz (min (* 1024 1024) (max 1024 herdrel-put-chunk-size)))
              (offset 0)
              (finished nil))
          (herdrel--rpc 'terminal.put_begin
                        (list :terminal address :name filename
                              :bytes total :transfer transfer))
          (unwind-protect
              (progn
                (while (< offset total)
                  (let ((end (min total (+ offset chunk-sz))))
                    (herdrel--rpc 'terminal.put_chunk
                                  (list :transfer transfer :offset offset
                                        :data (base64-encode-string
                                               (substring raw offset end) t))
                                  30)
                    (setq offset end)))
                (prog1 (herdrel--rpc 'terminal.put_finish
                                     (list :transfer transfer) 30)
                  (setq finished t)))
            (unless finished
              (ignore-errors
                (herdrel--rpc 'terminal.put_abort (list :transfer transfer))))))
      (herdrel--rpc 'terminal.put
                    (list :terminal address :name filename
                          :data (base64-encode-string raw t))
                    30))))

(defun herdrel-put-local-file (address local-file)
  "Upload LOCAL-FILE to Core terminal ADDRESS and return `PutResult' plist."
  (let* ((expanded (expand-file-name local-file))
         (fname (file-name-nondirectory expanded))
         (bytes (with-temp-buffer
                  (set-buffer-multibyte nil)
                  (insert-file-contents-literally expanded)
                  (buffer-string))))
    (herdrel-put-bytes address fname bytes)))

;;;###autoload
(defun herdrel-put-file (address local-file &optional insert-path)
  "Upload LOCAL-FILE to Core terminal ADDRESS via `terminal.put_*'.
When INSERT-PATH is non-nil (default interactively), sends the uploaded
remote path into the terminal."
  (interactive
   (list (herdrel-ui--current-or-prompt-address "Upload file to terminal: " t)
         (read-file-name "Local file to upload: " nil nil t)
         t))
  (let* ((res (herdrel-put-local-file address local-file))
         (path (plist-get res :path)))
    (when (and insert-path (stringp path))
      (herdrel-send-text address (shell-quote-argument path)))
    (message "herdrel: uploaded %s -> %s (%d bytes)"
             (file-name-nondirectory local-file)
             (or path "")
             (or (plist-get res :bytes) 0))
    res))

;;;###autoload
(defun herdrel--handle-dropped-files (files)
  "Handler for `ghostel-send-files-function' uploading dropped/pasted FILES."
  (when-let* ((addr (herdrel--current-buffer-address)))
    (unless (and herdrel-vt--conn herdrel-vt--channel
                 (eq herdrel-vt--conn herdrel--conn)
                 (not herdrel-vt--observe-p))
      (user-error "Terminal %s is detached, read-only, or on an inactive Core" addr))
    (let ((paths nil))
      (dolist (f files)
        (when (file-readable-p f)
          (let* ((res (herdrel-put-local-file addr f))
                 (p (plist-get res :path)))
            (when (stringp p)
              (push (shell-quote-argument p) paths)))))
      (when paths
        (let ((joined (string-join (nreverse paths) " ")))
          (when (and herdrel-vt--conn herdrel-vt--channel
                     (eq herdrel-vt--conn herdrel--conn)
                     (not herdrel-vt--observe-p))
            (herdrel-transport-send-data
             (herdrel-rpc--transport herdrel-vt--conn)
             herdrel-vt--channel
             (encode-coding-string joined 'utf-8))))))))

;;; Read-mode `file:line` & URL navigation

(defun herdrel-vt--setup-readonly-navigation ()
  "Enable lightweight URL highlighting in `herdrel' read-only terminal modes."
  (when (and herdrel-vt-readonly-goto-address
             (boundp 'herdrel-vt--address)
             herdrel-vt--address)
    (goto-address-mode 1)))

(add-hook 'ghostel-readonly-enter-hook #'herdrel-vt--setup-readonly-navigation)

;;;###autoload
(defun herdrel-open-at-point ()
  "Open URL or `file:line' reference at point in a `herdrel' terminal buffer.
Resolves local paths against `default-directory'; for unmapped remote
terminals reads via Core `file.read'."
  (interactive)
  (if-let* ((url (thing-at-point 'url t)))
      (browse-url url)
    (let* ((raw (or (ffap-string-at-point) ""))
           (line-str (buffer-substring-no-properties (line-beginning-position) (line-end-position)))
           (file (and (not (string-empty-p raw))
                      (if (string-match "\\`\\([^:\n]+\\):\\([0-9]+\\)" raw)
                          (match-string 1 raw) raw)))
           (line-num (cond ((string-match "\\`[^:\n]+:\\([0-9]+\\)" raw)
                            (string-to-number (match-string 1 raw)))
                           ((and file
                                 (string-match
                                  (concat (regexp-quote file) ":\\([0-9]+\\)")
                                  line-str))
                            (string-to-number (match-string 1 line-str))))))
      (unless file (user-error "No URL or file reference at point"))
      (let* ((addr (herdrel--current-buffer-address))
             (mach (and addr (herdrel-address-machine addr)))
             (cwd (and addr herdrel--state
                       (when-let* ((r (herdrel-state-terminal herdrel--state addr)))
                         (herdrel-terminal-cwd r))))
             (tramp (and mach (herdrel-tramp-path mach (or cwd "/")))))
        (if (or (not mach) tramp)
            (progn
              (find-file-other-window (expand-file-name file (or tramp default-directory)))
              (when (and line-num (> line-num 0))
                (goto-char (point-min))
                (forward-line (1- line-num))))
          (let ((res (herdrel-read-file-via-core file :machine mach :cwd cwd)))
            (herdrel-ui--show-remote-file mach file (plist-get res :text) line-num)))))))

;;; =====================================================================
;;; P2.6: Optional Evil Modal-Editing Adaptation (Zero Hard Dependency)
;;; =====================================================================

(declare-function evil-set-initial-state "evil" (mode state))
(declare-function evil-define-key* "evil" (state keymap key def &rest bindings))

(defun herdrel--setup-evil ()
  "Configure non-conflicting Evil bindings for `herdrel' modes when `evil' loads."
  (when herdrel-evil-setup
    (evil-set-initial-state 'herdrel-compose-mode 'insert)
    (dolist (spec
             `((,herdrel-agents-mode-map
                ("RET" . ,#'herdrel-agents-open)
                ("TAB" . ,#'herdrel-agents-toggle-fold)
                ("<tab>" . ,#'herdrel-agents-toggle-fold)
                ("o" . ,#'herdrel-agents-observe)
                ("s" . ,#'herdrel-agents-toggle-sort)
                ("a" . ,#'herdrel-agents-toggle-all)
                ("f" . ,#'herdrel-agents-toggle-finished)
                ("gG" . ,#'herdrel-agents-filter-group)
                ("m" . ,#'herdrel-set-group)
                ("n" . ,#'herdrel-run)
                ("t" . ,#'herdrel-run-template)
                ("p" . ,#'herdrel-toggle-pin)
                ("u" . ,#'herdrel-mark-unread-command)
                ("r" . ,#'herdrel-rename)
                ("S" . ,#'herdrel-send)
                ("d" . ,#'herdrel-diff)
                ("F" . ,#'herdrel-find-file)
                ("I" . ,#'herdrel-interrupt)
                ("D" . ,#'herdrel-kill)
                ("x" . ,#'herdrel-rm)
                ("gr" . ,#'herdrel-agents-refresh)
                ("g?" . ,#'herdrel-agents-menu)
                ("H" . ,#'herdrel-agents-menu)
                ("q" . ,#'herdrel-ui-quit-window))
               (,herdrel-machines-mode-map
                ("a" . ,#'herdrel-machine-add)
                ("c" . ,#'herdrel-machine-connect)
                ("r" . ,#'herdrel-machine-rename)
                ("D" . ,#'herdrel-machine-rm)
                ("N" . ,#'herdrel-machines-run-on)
                ("gr" . ,#'herdrel-machines-refresh)
                ("g?" . ,#'herdrel-machines-menu)
                ("H" . ,#'herdrel-machines-menu)
                ("q" . ,#'quit-window))))
      (let ((map (car spec)))
        (dolist (pair (cdr spec))
          (evil-define-key* '(normal motion) map (kbd (car pair)) (cdr pair)))))))

(with-eval-after-load 'evil
  (herdrel--setup-evil))

(provide 'herdrel-extras)
;;; herdrel-extras.el ends here
