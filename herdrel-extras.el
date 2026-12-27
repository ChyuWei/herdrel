;;; herdrel-extras.el --- Emacs ecosystem integrations for herdrel (P2) -*- lexical-binding: t; -*-

;; Copyright (C) 2026
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; P2 Emacs ecosystem integrations built purely on Emacs built-ins
;; (zero extra external dependencies):
;; - P2.1: `herdrel-send-region' & `herdrel-compose' (Editor <-> Agent workflow)
;; - P2.2: `project.el' workflow (`herdrel-project-run/run-agent/switch/list')
;; - P2.3: `bookmark.el' & `desktop.el' session persistence
;; - P2.4: `herdrel-mode-line-mode' (`global-mode-string') & `herdrel-notify-mode'
;; - P2.5: `terminal.put_*' file upload, read-mode jump helpers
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
(require 'herdrel-core)
(require 'herdrel-ui)

(declare-function ghostel-desktop-restore-buffer "ghostel" (file-name buffer-name misc-data))

;;; Customization

(defcustom herdrel-project-auto-group t
  "When non-nil, `herdrel-project-run' tags new terminals with the project name."
  :type 'boolean
  :group 'herdrel)

(defcustom herdrel-agent-command "opencode"
  "Command for `herdrel-project-run-agent' and initial input for context Run.
Set this to a command string or an argv list such as
`(\"codex\" \"--no-daemon\")'.  An empty string or list starts a plain
shell when used by `herdrel-project-run-agent'."
  :type '(choice (string :tag "Shell command line")
                 (repeat :tag "Program and arguments" string))
  :group 'herdrel)

(defcustom herdrel-mode-line-show-when-idle nil
  "When non-nil, show `[H: 0]' in `global-mode-string' even when idle."
  :type 'boolean
  :group 'herdrel)

(defcustom herdrel-vt-readonly-goto-address t
  "When non-nil, enable `goto-address-mode' in `herdrel' read-only modes."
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
  (let ((payload (herdrel-send-buffer-context :beg beg :end end :target address
                                              :content 'code :delivery 'submit
                                              :path-base 'project :instruction instruction)))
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
(defun herdrel-compose (&optional address draft fresh)
  "Open and return an editable prompt buffer for terminal ADDRESS.
Use the string DRAFT as initial text without sending it.  If DRAFT is
nil, prefill from the active region when available.  An explicit draft
opens separately if the target already has unsent text.
With FRESH, always create a separate draft."
  (interactive
   (list (or (herdrel-terminal-at-point)
             (herdrel-current-terminal)
             (herdrel-read-terminal "Compose prompt for terminal: " t))))
  (when draft (cl-check-type draft string))
  (let* ((core-id (or (and (boundp 'herdrel-vt--core-id) herdrel-vt--core-id)
                      herdrel--core-id))
         (prefill (if draft (substring-no-properties draft)
                    (when (use-region-p)
                      (concat (herdrel-format-region-context
                               (region-beginning) (region-end))
                              "\n\n"))))
         (name (format "*herdrel-compose: %s*" address))
         (existing (get-buffer name))
         (buf (if (or fresh (and draft existing (> (buffer-size existing) 0)))
                  (generate-new-buffer name)
                (get-buffer-create name))))
    (with-current-buffer buf
      (herdrel-compose-mode)
      (setq herdrel-compose--target address
            herdrel-compose--core-id core-id)
      (herdrel-compose--update-header)
      (when prefill
        (erase-buffer)
        (insert prefill)
        (goto-char (point-max))))
    (when (called-interactively-p 'any)
      (herdrel--dismiss-popup-frame))
    (pop-to-buffer buf)))

;;; Sending editor context

(defcustom herdrel-context-instructions '("Explain this code" "Review for bugs" "Add tests")
  "Suggested instructions for `herdrel-send-context'."
  :type '(repeat string)
  :group 'herdrel)

(defcustom herdrel-context-reference-prefix ""
  "Text before a file reference, for example \"@\"."
  :type 'string
  :group 'herdrel)

(defcustom herdrel-context-reference-quoting 'auto
  "How to quote paths with whitespace in references.
Auto uses double quotes without a prefix and backslashes with one."
  :type '(choice (const auto) (const double) (const escape) (const literal))
  :group 'herdrel)

(defvar herdrel-context--last nil
  "Last context destination as (CORE-ID ROOT ADDRESS).")

(defun herdrel-context--file ()
  "Return the source file, including for indirect buffers."
  (buffer-file-name (or (buffer-base-buffer) (current-buffer))))

(defun herdrel-context--same-machine-p (record remote)
  "Check that RECORD or launch parameters match the machine identified by REMOTE."
  (if-let* ((machine (or (plist-get record :on)
                         (herdrel-address-machine (plist-get record :address)))))
      (and remote (equal remote (string-remove-suffix "/" (or (herdrel-tramp-prefix machine) ""))))
    (null remote)))

(defun herdrel-context--relative-path (file dir local)
  "Return FILE relative to DIR if below it, resolving symlinks only when LOCAL."
  (when dir
    (setq dir (file-name-as-directory dir))
    (when (and local (not (string-prefix-p dir file)))
      (setq file (file-truename file) dir (file-truename dir)))
    (when (string-prefix-p dir file) (substring file (length dir)))))

(defun herdrel-context--path (record &optional file-name)
  "Return a label for FILE-NAME or the current file in RECORD's filesystem."
  (when-let* ((source (or file-name (herdrel-context--file)))
              (same (herdrel-context--same-machine-p record (file-remote-p source)))
              (file (file-local-name source)))
    (or (herdrel-context--relative-path file (herdrel-terminal-cwd record)
                                       (not (file-remote-p source)))
        file)))

(defun herdrel-context--quote (path)
  "Quote PATH for the configured reference syntax."
  (let ((style (if (eq herdrel-context-reference-quoting 'auto)
                   (if (string-empty-p herdrel-context-reference-prefix) 'double 'escape)
                 herdrel-context-reference-quoting)))
    (cond ((eq style 'escape)
           (replace-regexp-in-string "[[:space:]\"\\\\]" (lambda (c) (concat "\\" c)) path t t))
          ((and (eq style 'double) (string-match-p "[[:space:]\"]" path))
           (prin1-to-string path))
          (t path))))

(defun herdrel-context--lines (beg end)
  "Return the inclusive line range for BEG to END, ignoring narrowing."
  (cons (line-number-at-pos beg t) (line-number-at-pos (max beg (1- end)) t)))

(defun herdrel-context--reference (beg end record &optional whole hunk)
  "Format BEG to END or HUNK relative to RECORD, omitting lines for WHOLE files."
  (let* ((file (or (plist-get hunk :source) (herdrel-context--file)
                   (user-error "References require a file buffer")))
         (path (or (herdrel-context--path record file)
                   (user-error "File and target are on different or unmapped machines")))
         (lines (or (plist-get hunk :lines) (herdrel-context--lines beg end))))
    (concat herdrel-context-reference-prefix
            (herdrel-context--quote path)
            (unless whole
              (if (= (car lines) (cdr lines)) (format ":%d" (car lines))
                (format ":%d-%d" (car lines) (cdr lines))))
            (when (and (not whole) (plist-get hunk :old)) " (old)")
            " ")))

(defun herdrel-context--range (lines)
  "Format inclusive LINES without repeating a single line."
  (if (= (car lines) (cdr lines)) (format "L%d" (car lines))
    (format "L%d-L%d" (car lines) (cdr lines))))

(defun herdrel-context--source-label (record)
  "Keep project directories when sending code across machines to RECORD."
  (or (herdrel-context--path record)
      (when-let* ((file (herdrel-context--file)))
        (let ((root (herdrel-project-root)))
          (or (herdrel-context--relative-path file root
                                               (not (or (file-remote-p file)
                                                        (and root (file-remote-p root)))))
              (file-local-name file))))
      (buffer-name)))

(defun herdrel-context--code (beg end record &optional hunk)
  "Fence BEG to END for RECORD, using HUNK as a diff location if given."
  (let ((body (buffer-substring-no-properties beg end))
        (label (or (plist-get hunk :label) (concat (herdrel-context--source-label record) ":"
                                (herdrel-context--range (herdrel-context--lines beg end)))))
        (width 3) (pos 0))
    (while (string-match "`+" body pos)
      (setq pos (match-end 0) width (max width (1+ (- pos (match-beginning 0))))))
    (let ((fence (make-string width ?`)))
      (format "`%s`\n%s%s\n%s\n%s" label fence (if hunk "diff" (herdrel--mode-fence-lang))
              (string-remove-suffix "\n" body) fence))))

(defun herdrel-context--project-p (record root)
  "Check RECORD's machine and working directory against project ROOT."
  (when-let* ((cwd (and root (herdrel-terminal-cwd record)))
              (remote-ok (herdrel-context--same-machine-p record (file-remote-p root))))
    (if (file-remote-p root)
        (string-prefix-p (file-name-as-directory (file-local-name root))
                         (file-name-as-directory cwd))
      (herdrel--path-under-p cwd root))))

(defun herdrel-context--paste-problem (record &optional brief)
  "Return a reason RECORD cannot receive a paste, or nil.  BRIEF shortens it."
  (let ((buf (herdrel--live-buffer (plist-get record :address))))
    (cond ((not (herdrel--terminal-attachable-p record)) "terminal is not ready")
          ((equal (herdrel-terminal-raw-status record) "blocked")
           (if brief "blocked" "blocked, resolve the agent prompt first"))
          ((and buf (buffer-local-value 'herdrel-vt--observe-p buf)) "read-only observer")
          ((and buf (not (herdrel-vt-paste-ready-p buf herdrel--conn)))
           (if brief "read-only" "read-only, exit copy mode or reattach the terminal")))))

(defun herdrel-context--target-label (record)
  "Show the terminal name and address of RECORD without duplication."
  (let ((addr (plist-get record :address))
        (name (herdrel-terminal-display-name record)))
    (if (equal addr name) addr (format "%s (%s)" name addr))))

(defun herdrel-context--target (pairs default root)
  "Choose from PAIRS, preferring the last eligible target in ROOT over DEFAULT."
  (unless pairs (user-error "No eligible terminals for this action"))
  (let* ((last (and (equal (list herdrel--core-id root) (butlast herdrel-context--last))
                    (caddr herdrel-context--last)))
         (find (lambda (addr)
                 (and addr (car (seq-find (lambda (p) (equal addr (plist-get (car p) :address)))
                                          pairs)))))
         (record (or (funcall find last) (funcall find default)))
         (addr (plist-get record :address))
         (prompt (if addr (format "Send to [RET: %s]: " (herdrel-context--target-label record))
                   "Send context to: "))
         (choice (completing-read prompt (herdrel--completion-table pairs) nil t nil nil addr)))
    (if (equal choice "") (user-error "No terminal selected") choice)))

(defvar herdrel-context--pending nil
  "Background paste destinations currently waiting for terminal replay.")

(defun herdrel-context--background-paste (conn addr text &optional warning)
  "Paste TEXT into ADDR on CONN after replay, retaining WARNING on success."
  (let* ((info (herdrel-rpc-request conn 'terminal.get (list :terminal addr)))
         (key (cons conn addr))
         (cols (plist-get info :cols)) (rows (plist-get info :rows)))
    (unless (and (eq conn herdrel--conn) (> (or cols 0) 0) (> (or rows 0) 0)
                 (not (herdrel-context--paste-problem info)))
      (user-error "Cannot attach to %s: %s" addr
                  (or (herdrel-context--paste-problem info) "terminal changed")))
    (let ((buf (generate-new-buffer " *herdrel-paste*"))
          (deadline (+ (float-time) 1))
          (multiline (string-match-p "[\n\t]" text)))
      (push key herdrel-context--pending)
      (cl-labels
          ((finish ()
             (setq herdrel-context--pending (delete key herdrel-context--pending))
             (when (buffer-live-p buf) (kill-buffer buf)))
           (step ()
             (unless (and (eq conn herdrel--conn) (herdrel-vt-paste-ready-p buf conn))
               (user-error "Terminal disconnected"))
             (when-let* ((reason (herdrel-context--paste-problem
                                  (car (herdrel-terminals :address addr :live t)))))
               (user-error "%s" reason))
             (if (and multiline (not (herdrel-vt-bracketed-paste-p buf)))
                 (if (< (float-time) deadline)
                     (run-at-time 0.04 nil #'retry)
                   (user-error "Bracketed paste unavailable, use Compose"))
               (herdrel-vt-paste buf conn text)
               (finish)
               (message "herdrel: pasted to %s%s.  M-x herdrel-switch to inspect"
                        addr (or warning ""))))
           (retry ()
             (condition-case err (step)
               ((error quit)
                (finish)
                (message "herdrel: paste to %s failed: %s" addr (error-message-string err))))))
        (condition-case err
            (progn
              (herdrel-vt-attach conn addr :buffer buf :resumed t :history 0
                                 :cols cols :rows rows)
              (step)
              (when (member key herdrel-context--pending)
                (message "herdrel: waiting for bracketed paste on %s…" addr)))
          ((error quit) (finish) (signal (car err) (cdr err))))))))

(defun herdrel-context--paste (conn record text &optional warning)
  "Paste TEXT to RECORD on CONN, including WARNING in the final message."
  (herdrel-vt-check-paste-text text)
  (let ((addr (plist-get record :address)))
    (when (member (cons conn addr) herdrel-context--pending)
      (user-error "A paste to %s is still pending" addr))
    (when-let* ((reason (herdrel-context--paste-problem record)))
      (user-error "%s: %s" addr reason))
    (if-let* ((buf (herdrel--live-buffer addr)))
        (progn (herdrel-vt-paste buf conn text)
               (message "herdrel: paste → %s%s" addr (or warning "")))
      (herdrel-context--background-paste conn addr text warning))))

(defvar-local herdrel-context--reference-tick nil
  "Modification tick just after inserting an inline reference.")

(defun herdrel-context--compose (addr text &optional reference fresh)
  "Append TEXT for ADDR or start a FRESH draft.  Join consecutive REFERENCEs."
  (let ((draft (unless fresh
                 (seq-find (lambda (buf)
                             (with-current-buffer buf
                               (and (derived-mode-p 'herdrel-compose-mode)
                                    (equal herdrel-compose--target addr)
                                    (equal herdrel-compose--core-id herdrel--core-id))))
                           (buffer-list)))))
    (if draft
        (progn
          (pop-to-buffer draft)
          (goto-char (point-max))
          (unless (or (bobp) (and reference (equal herdrel-context--reference-tick
                                                  (buffer-chars-modified-tick))))
            (unless (bolp) (insert "\n"))
            (unless (eq (char-before (1- (point))) ?\n) (insert "\n")))
          (insert text))
      (let ((herdrel-vt--core-id herdrel--core-id))
        (if fresh (herdrel-compose addr text t) (herdrel-compose addr text))))
    (when (derived-mode-p 'herdrel-compose-mode)
      (setq herdrel-context--reference-tick (and reference (buffer-chars-modified-tick))))))

(declare-function diff-bounds-of-hunk "diff-mode" ())
(declare-function diff-hunk-file-names "diff-mode" (&optional old))

(defun herdrel-context--diff-path (path)
  "Decode a Git double-quoted PATH, including octal UTF-8 bytes."
  (if (and path (string-prefix-p "\"" path) (string-suffix-p "\"" path))
      (decode-coding-string (read path) 'utf-8)
    path))

(defun herdrel-context--hunk (&optional from to)
  "Return current hunk bounds and source location in `diff-mode'.
With FROM and TO, map only the selected lines within that hunk."
  (save-excursion
    (when from (goto-char from))
    (let (beg end file old)
      (save-restriction
        ;; Look up headers outside narrowing, then check both bounds below.
        (widen)
        (let ((buffer-read-only t))
          (pcase-setq `(,beg ,end) (diff-bounds-of-hunk))
          (goto-char beg)
          (setq file (herdrel-context--diff-path (car (diff-hunk-file-names)))
                old (herdrel-context--diff-path (car (diff-hunk-file-names t))))))
      (unless (and beg end (<= (point-min) beg) (<= end (point-max)))
        (user-error "No complete hunk in this range"))
      (goto-char beg)
      (unless (looking-at "^@@ -\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? \\+\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? @@")
        (user-error "Expected a unified diff hunk"))
      (let* ((deleted (equal (match-string 4) "0"))
             (start (string-to-number (match-string (if deleted 1 3))))
             (count (string-to-number (or (match-string (if deleted 2 4)) "1"))))
        (when from
          (unless (and (<= beg from) (<= to end)) (user-error "Selection spans hunks"))
          (let* ((old-start (string-to-number (match-string 1)))
                 (body (line-beginning-position 2))
                 (first (max body (progn (goto-char from) (line-beginning-position))))
                 (after (progn (goto-char (max from (1- to))) (line-beginning-position 2))))
            (unless (< first after) (user-error "No source lines selected"))
            (setq count (count-matches "^[ +]" first after)
                  deleted (zerop count))
            (when deleted
              (setq count (count-matches "^[ -]" first after) start old-start))
            (when (zerop count) (user-error "No source lines selected"))
            (cl-incf start (count-matches (if deleted "^[ -]" "^[ +]") body first))))
        (unless (stringp file) (user-error "Missing source path for this hunk"))
        (let* ((git (and (or (string-prefix-p "a/" (or old "")) (equal old "/dev/null"))
                         (or (string-prefix-p "b/" file) (equal file "/dev/null"))))
               (file (if (and deleted old) old file))
               (file (if git (substring file 2) file))
               (lines (cons start (+ start count -1)))
               (label (format "%s:%s (%s)" file (herdrel-context--range lines)
                              (if deleted "old" "new"))))
          (list beg end (list :label label :path file :git git :lines lines :old deleted)))))))

(defun herdrel-context--read-content (label &optional ref)
  "Read a format for LABEL, offering references when REF is non-nil."
  (pcase (read-char-choice
          (format "%s:%s [t]ext [c]ode [b]uffer " label (if ref " [r]ef [f]ile" ""))
          (if ref '(?r ?f ?t ?c ?b) '(?t ?c ?b)))
    (?r 'reference) (?f 'file) (?t 'raw) (?c 'code) (?b 'buffer)))

(defun herdrel-context--bounds ()
  "Return the active region or the current line as a pair of positions."
  (if (use-region-p) (cons (region-beginning) (region-end))
    (cons (line-beginning-position) (line-end-position))))

(defun herdrel-context--project-pairs (pairs root)
  "Keep terminal PAIRS belonging to ROOT."
  (seq-filter (lambda (p) (herdrel-context--project-p (car p) root)) pairs))

(defun herdrel-context--project-agent (pairs)
  "Return the sole agent in project PAIRS, or nil."
  (let ((agents (seq-filter (lambda (p) (plist-get (car p) :status)) pairs)))
    (and (length= agents 1) (caar agents))))

(defun herdrel-context--source (hunk)
  "Resolve the file for a reference to HUNK or the current buffer."
  (if hunk
      (progn
        (when herdrel-diff-unmapped-p (user-error "Unmapped remote diff"))
        (expand-file-name (plist-get hunk :path)
                          (or (and (plist-get hunk :git)
                                   (locate-dominating-file default-directory ".git"))
                              default-directory)))
    (or (herdrel-context--file) (user-error "References require a file buffer"))))

(defun herdrel-context--check-text (beg end)
  "Reject empty text between BEG and END."
  (when (save-excursion (goto-char beg) (not (re-search-forward "[^[:space:]]" end t)))
    (user-error "No text to send")))

(defun herdrel-context--read-run-args ()
  "Read ordinary launch arguments with a required agent command."
  (pcase-let ((`(,machine ,group ,cwd ,_)
               (herdrel-read-run-args :line nil :prompt-all nil)))
    (list machine group cwd
          (read-string "Agent command: "
                       (herdrel--agent-command-line herdrel-agent-command)))))

(defun herdrel-context--run (conn args text warning)
  "Launch ARGS on CONN and submit TEXT once ready, including WARNING in feedback."
  (pcase-let* ((`(,machine ,group ,cwd ,line) args)
               (`(,addr . ,buf) (herdrel-run machine group cwd line))
               (channel (buffer-local-value 'herdrel-vt--channel buf)))
    (message "herdrel: waiting for %s to report ready%s" addr (or warning ""))
    ;; Keep both requests on the original connection.  Never retry a send
    ;; after a lost reply, or deliver to a replacement terminal attachment.
    (herdrel-rpc-async-request
     conn 'terminal.wait (list :terminal addr :timeout 30) :timeout 35
     :error-fn (lambda (err) (message "herdrel: task not sent to %s: %s" addr err))
     :timeout-fn (lambda () (message "herdrel: %s readiness timed out, task not sent" addr))
     :success-fn
     (lambda (result)
       (if (and (eq conn herdrel--conn)
                (eq buf (herdrel--live-buffer addr))
                channel (eql channel (buffer-local-value 'herdrel-vt--channel buf))
                (equal (plist-get result :reason) "status")
                (member (plist-get result :status) '("idle" "done")))
           (herdrel-rpc-async-request
            conn 'terminal.send (list :terminal addr :text text)
            :success-fn (lambda (_) (message "herdrel: submitted to %s%s" addr (or warning "")))
            :error-fn (lambda (err) (message "herdrel: submission to %s failed: %s" addr err))
            :timeout-fn (lambda () (message "herdrel: check %s, delivery unknown" addr)))
         (message "herdrel: %s not ready (%s), task not sent" addr
                  (or (plist-get result :status) (plist-get result :reason))))))))

;;;###autoload
(cl-defun herdrel-send-buffer-context (&key content delivery target beg end instruction run-args
                                       (path-base 'terminal) (hunk nil supplied-p))
  "Format editor context and deliver it without prompting.  Return the text.
CONTENT is `reference', `file', `raw' or `code'.  DELIVERY is `paste',
`submit', `compose' (append), `new' (fresh draft) or `run' (launch agent).
For `run', supply RUN-ARGS as (MACHINE GROUP CWD COMMAND) instead of TARGET.
Other actions take a terminal address as TARGET or require a unique
project agent when omitted.
BEG and END default to the active region or current line.  INSTRUCTION
is optional.  For code, PATH-BASE defaults to `terminal'.  Use
`project' for the original `herdrel-format-region-context' format.
HUNK is optional source metadata from `herdrel-context--hunk'."
  (unless (and (memq content '(reference file raw code))
               (memq delivery '(paste submit compose new run))
               (memq path-base '(terminal project)))
    (user-error "Invalid context content, delivery or path base"))
  (if (eq delivery 'run)
      (unless (and (not target) (proper-list-p run-args) (length= run-args 4)
                   (stringp (nth 3 run-args)) (not (string-blank-p (nth 3 run-args))))
        (user-error "Run requires an agent command and no existing target"))
    (when run-args (user-error "Use :run-args only with Run")))
  (when (xor beg end) (user-error "Supply both :beg and :end"))
  (unless beg
    (let ((bounds (herdrel-context--bounds)))
      (setq beg (car bounds) end (cdr bounds))))
  (when (> beg end) (cl-rotatef beg end))
  (let* ((ref (memq content '(reference file)))
         (project-code (and (eq content 'code) (eq path-base 'project)))
         (hunk (cond (supplied-p hunk)
                     ((not (derived-mode-p 'diff-mode)) nil)
                     (ref (nth 2 (herdrel-context--hunk beg end)))
                     ((and (eq content 'code) (not project-code))
                      (ignore-errors (nth 2 (herdrel-context--hunk beg end))))))
         (file (and ref (herdrel-context--source hunk)))
         ;; Explicit project-relative submissions need no terminal metadata.
         ;; Let terminal.send resolve the address, as send-region always did.
         (direct (and target project-code (eq delivery 'submit)))
         (conn (unless direct (herdrel-ensure-connected)))
         (record (cond
                  (run-args
                   ;; Resolve references before starting the process.
                   (list :on (car run-args) :cwd (nth 2 run-args)))
                  (direct nil)
                  (target (or (car (herdrel-terminals :address target :live t))
                              (user-error "Terminal is no longer live")))
                  (t (herdrel-context--project-agent
                      (herdrel-context--project-pairs
                       (herdrel--ordered-terminals t) (herdrel-project-root)))))))
    (unless (or target run-args)
      (setq target (or (plist-get record :address)
                       (user-error "Specify :target (no unique project agent)"))))
    (when (and ref hunk) (setq hunk (plist-put hunk :source file)))
    (unless (or ref project-code) (herdrel-context--check-text beg end))
    (let* ((body (pcase content
                   ((or 'file 'reference)
                    (herdrel-context--reference beg end record (eq content 'file) hunk))
                   ('raw (string-remove-suffix "\n" (buffer-substring-no-properties beg end)))
                   ('code (if project-code (herdrel-format-region-context beg end instruction)
                            (herdrel-context--code beg end record hunk)))))
           (plain (or project-code (null instruction) (string-blank-p instruction)))
           (inline (and (eq delivery 'paste) (not (string-match-p "\n" body))))
           (text (if plain body (concat instruction (if inline " " "\n\n") body)))
           (warning (and ref (if hunk
                                 (when-let* ((source (get-file-buffer file)))
                                   (buffer-modified-p source))
                               (buffer-modified-p))
                         " (unsaved edits are invisible on disk)")))
      (pcase delivery
        ('run (herdrel-context--run conn run-args text warning))
        ('paste (herdrel-context--paste conn record text warning))
        ('submit
         (herdrel-send-text target text)
         ;; The compatibility command reports its own character count.
         (unless direct
           (message "herdrel: submitted to %s%s"
                    (herdrel-context--target-label record) (or warning ""))))
        ((or 'compose 'new)
         (herdrel-context--compose target (if (eq content 'code) (concat text "\n\n") text)
                                   (and plain ref) (eq delivery 'new))
         (when warning (message "herdrel: %s%s" target warning))))
      text)))

(defun herdrel-context--read-action (label agent note &optional run-only)
  "Show actions for LABEL, default AGENT and NOTE, or just Run if RUN-ONLY."
  (let* ((addr (plist-get agent :address))
         (name (and agent (herdrel-terminal-display-name agent)))
         (problem (and agent (herdrel-context--paste-problem agent t)))
         (status (cond (problem (concat " " problem))
                       ((and addr (not (herdrel--live-buffer addr))) " background")
                       (t "")))
         (target (if (or (null addr) (equal addr name)) (or addr "pick")
                   (format "%s %s" addr (truncate-string-to-width name 10 nil nil "…"))))
         (tick (if (and note (not (string-blank-p note))) "✓" ""))
         (width (min 90 (window-body-width (minibuffer-window))))
         (dest (if run-only "new agent" (concat target status)))
         (pick (if addr " P/C/N" ""))
         (full (format "[p]aste [s]ubmit [c]ompose [n]ew [r]un [i]note%s%s" tick pick))
         (actions (cond
                   (run-only (concat "[r]un [i]note" tick))
                   ((<= (+ 6 (string-width full) (string-width dest)
                           (string-width label)) width) full)
                   (t (format "p/s/c/n [r]un [i]%s%s" tick pick))))
         (room (- width (string-width actions) 6))
         (short (truncate-string-to-width dest (max 6 (- room 12)) nil nil "…"))
         (space (max 6 (- room (string-width short)))))
    (read-char-choice
     (format "%s → %s: %s "
             (if (and (> (string-width label) space) (string-match-p ":L[0-9]" label))
                 (concat "…" (truncate-string-to-width
                              label (string-width label) (1+ (- (string-width label) space))))
               (truncate-string-to-width label space nil nil "…"))
             short actions)
     (if run-only '(?r ?i) '(?p ?P ?s ?c ?C ?n ?N ?r ?i)))))

(defun herdrel-context--instruction ()
  "Read a free-form instruction with optional completion on TAB."
  (minibuffer-with-setup-hook
      (lambda ()
        (use-local-map (copy-keymap (current-local-map)))
        (local-set-key (kbd "SPC") #'self-insert-command))
    (completing-read "Instruction (optional): " herdrel-context-instructions)))

;;;###autoload
(defun herdrel-send-context ()
  "Choose content, delivery and target for `herdrel-send-buffer-context'.
Use i to add an instruction, uppercase P, C or N for manual selection.
Submit always prompts for a target.  A prefix asks for an instruction
for Paste, Submit and Run.  Run starts an agent and waits for readiness.
Use the active region or the current line,
or press b to send the entire accessible buffer as code."
  (interactive)
  (let* ((conn (herdrel-ensure-connected))
         (core herdrel--core-id)
         (live (herdrel--ordered-terminals t))
         (root (herdrel-project-root))
         (scope (or root default-directory))
         (bounds (herdrel-context--bounds))
         (lines (herdrel-context--lines (car bounds) (cdr bounds)))
         (label (if (use-region-p) (concat "Selection " (herdrel-context--range lines))
                  (format "Line %d" (car lines))))
         (beg (car bounds))
         (end (cdr bounds))
         (diff (derived-mode-p 'diff-mode))
         (hunk (and diff (ignore-errors (nth 2 (herdrel-context--hunk beg end)))))
         (ref (if diff (and hunk (not herdrel-diff-unmapped-p)) (herdrel-context--file)))
         (content (if (and (not live) (not ref) (= (point-min) (point-max)))
                      (user-error "No text to send")
                    (herdrel-context--read-content label ref)))
         instruction)
    (when (and hunk (memq content '(reference code)))
      (setq label (plist-get hunk :label)))
    (when (eq content 'buffer)
      (setq content 'code beg (point-min) end (point-max) hunk nil
            label (concat (if (buffer-narrowed-p) "Narrowed buffer " "Whole buffer ")
                          (herdrel-context--range (herdrel-context--lines beg end)))))
    (if (memq content '(file reference))
        (let* ((file (herdrel-context--source hunk))
               (remote (file-remote-p file)))
          (when (eq content 'file) (setq label (file-name-nondirectory file)))
          (setq live (seq-filter (lambda (p) (herdrel-context--same-machine-p (car p) remote)) live)))
      (herdrel-context--check-text beg end))
    (let* ((project (herdrel-context--project-pairs live root))
           (agent (herdrel-context--project-agent project))
           (auto (plist-get agent :address))
           (key (herdrel-context--read-action label agent nil (null live)))
           delivery)
      (while (eq key ?i)
        (setq instruction (herdrel-context--instruction)
              key (herdrel-context--read-action label agent instruction (null live))))
      (setq delivery (pcase key ((or ?p ?P) 'paste) (?s 'submit) (?r 'run)
                            ((or ?n ?N) 'new) (_ 'compose))
            live (append project (seq-difference live project #'eq)))
      (when (eq delivery 'paste)
        (let ((first (or agent (caar live))))
          (setq live (seq-remove (lambda (p) (herdrel-context--paste-problem (car p))) live))
          (unless live
            (user-error "%s: %s" (plist-get first :address) (herdrel-context--paste-problem first)))
          (when (and agent (herdrel-context--paste-problem agent)) (setq auto nil))))
      (when (and current-prefix-arg (not instruction) (memq delivery '(paste submit run)))
        (setq instruction (herdrel-context--instruction)))
      (let* ((run-args (when (eq delivery 'run)
                         (save-current-buffer (herdrel-context--read-run-args))))
             (target (unless run-args
                       (or (and (memq key '(?p ?c ?n)) auto)
                           (herdrel-context--target live auto scope)))))
        (unless (and (eq conn (herdrel-ensure-connected)) (equal core herdrel--core-id))
          (user-error "Core changed, select the target again"))
        (herdrel-send-buffer-context :content content :delivery delivery :target target
                                     :beg beg :end end :instruction instruction :hunk hunk
                                     :run-args run-args)
        (when target (setq herdrel-context--last (list core scope target)))))))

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
       (herdrel--ordered-terminals live-only)))))

(defun herdrel--agent-command-line (command)
  "Return agent COMMAND as a shell command line.
COMMAND may be a string or a list of argv strings."
  (cond
   ((stringp command) command)
   ((and (listp command) (seq-every-p #'stringp command))
    (mapconcat #'shell-quote-argument command " "))
   (t (user-error "Expected an agent command string or argv list"))))

;;;###autoload
(cl-defun herdrel-project-run (&optional (line nil line-p))
  "Start a new Herdr Core terminal in the current `project.el' root.
Use LINE when supplied.  LINE may also be a list of argv strings.
An empty string or list starts a plain shell.
For a TRAMP root, use its unique remote machine mapping or ask for one."
  (interactive)
  (herdrel-ensure-connected)
  (let* ((root (or (herdrel-project-root)
                   (user-error "Not inside a `project.el' project")))
         (pname (herdrel-project-name root))
         (prefix (file-remote-p root))
         (cwd (or (file-remote-p root 'localname) root)))
    (herdrel--dismiss-popup-frame)
    (let ((machine (when prefix
                     (or (herdrel--tramp-machine prefix)
                         (herdrel-read-machine (format "Remote machine for %s: " prefix) t))))
          (command (if line-p line
                     (read-string (format "Command in %s (empty for shell): " pname))))
          (group (when herdrel-project-auto-group pname)))
      (if (listp command)
          (progn
            (unless (seq-every-p #'stringp command)
              (user-error "Expected argv to contain only strings"))
            (if command
                (herdrel-create-terminal :on machine :cwd cwd :argv command :group group)
              (herdrel-create-terminal :on machine :cwd cwd :group group)))
        (herdrel-create-terminal :on machine :cwd cwd :line (herdrel--nonempty command)
                                 :group group)))))

;;;###autoload
(defun herdrel-project-run-agent ()
  "Start the project agent from `herdrel-agent-command'.
The terminal is created in the current `project.el' root and tagged
with the project name like `herdrel-project-run'.  With a prefix
argument, prompt for the command instead of using the default."
  (interactive)
  (if current-prefix-arg
      (herdrel-project-run)
    (herdrel-project-run herdrel-agent-command)))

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
      (let ((addr (herdrel-ui--read-switch
                   (format "Herdr terminal (%s): " (herdrel-project-name root))
                   matches)))
        (herdrel-ui--open-terminal addr)))))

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
    (herdrel-ui--open-terminal addr :observe obs :resumed (not obs))))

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

(defun herdrel--sound-player ()
  "Return the first available external sound player and its arguments."
  (seq-find (lambda (entry) (executable-find (car entry)))
            herdrel-notify-sound-players))

(defun herdrel--sound-needs-player-p (file)
  "Return non-nil when FILE cannot use the built-in sound fallback."
  (and (stringp file)
       (or (string-suffix-p ".mp3" file t) (not (fboundp 'play-sound-file)))))

(defun herdrel--play-sound-file (file)
  "Play audio FILE asynchronously without blocking Emacs."
  (when (and (stringp file) (file-readable-p file))
    (if-let* ((player (herdrel--sound-player)))
        (ignore-errors
          (make-process :name "herdrel-sound"
                        :command (append (list (executable-find (car player)))
                                         (cdr player)
                                         (list file))
                        :buffer nil :stderr nil :noquery t :connection-type 'pipe))
      (unless (herdrel--sound-needs-player-p file)
        (ignore-errors (play-sound-file file))))))

;;;###autoload
(defun herdrel-play-sound (kind)
  "Play the configured attention sound for KIND (`done' or `blocked')."
  (interactive (list (intern (completing-read "Play sound: " '("done" "blocked") nil t))))
  (unless (getenv "HERDR_APP_NO_SOUND")
    (pcase (herdrel--resolve-sound kind)
      ('bell (ding t))
      ((and (pred stringp) target) (herdrel--play-sound-file target)))))

(cl-defun herdrel--notify-event (address kind &key title body urgency)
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
     :title (format "Herdr: %s (%s)" (or (plist-get record :name) address) new)
     :body (format "Terminal %s needs attention (%s)" address new)
     :urgency 'critical)))

(defun herdrel--notify-on-turn (address turn record)
  "Notify user when background terminal ADDRESS completes TURN.
RECORD provides display metadata for the notification title."
  (when (and (integerp turn) (> turn 0))
    (herdrel--notify-event
     address 'done
     :title (format "Herdr: %s done" (or (plist-get record :name) address))
     :body (format "Terminal %s completed turn %d" address turn)
     :urgency 'normal)))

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
;;; P2.5: `terminal.put_*` Upload & Read-Mode Navigation
;;; =====================================================================

;;;###autoload
(defun herdrel-put-file (address local-file &optional insert-path)
  "Upload LOCAL-FILE to Core terminal ADDRESS via `terminal.put_*'.
When INSERT-PATH is non-nil (default interactively), sends the uploaded
remote path into the terminal."
  (interactive
   (list (herdrel--current-or-read-terminal "Upload file to terminal: " t t)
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

(defun herdrel--handle-dropped-files (files)
  "Upload FILES dropped or pasted into a bridged terminal."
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

(defvar-local herdrel-vt--managed-goto-address nil
  "Non-nil when `herdrel' enabled `goto-address-mode' for read-only mode.")

(defun herdrel-vt--setup-readonly-navigation ()
  "Enable lightweight URL highlighting in `herdrel' read-only terminal modes."
  (when (and herdrel-vt-readonly-goto-address
             (boundp 'herdrel-vt--address)
             herdrel-vt--address
             (not (bound-and-true-p goto-address-mode)))
    (goto-address-mode 1)
    (setq herdrel-vt--managed-goto-address t)))

(defun herdrel-vt--teardown-readonly-navigation ()
  "Disable `herdrel'-managed `goto-address-mode' upon leaving read-only mode.
Turns `jit-lock-mode' back off during live terminal output so redraw
anchoring and redisplay do not re-run URL fontification on every frame."
  (when (and (not buffer-read-only)
             herdrel-vt--managed-goto-address)
    (setq herdrel-vt--managed-goto-address nil)
    (when (bound-and-true-p goto-address-mode)
      (goto-address-mode -1))))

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
            (herdrel--show-remote-file mach file (plist-get res :text) line-num)))))))

;;; =====================================================================
;;; P2.6: Optional Evil Modal-Editing Adaptation (Zero Hard Dependency)
;;; =====================================================================

(declare-function evil-set-initial-state "evil" (mode state))

(with-eval-after-load 'evil
  (when herdrel-evil-setup
    (evil-set-initial-state 'herdrel-compose-mode 'insert)))

(provide 'herdrel-extras)
;;; herdrel-extras.el ends here
