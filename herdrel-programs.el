;;; herdrel-programs.el --- Resolve program names -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Adapted from Herdr App's src/programs.rs (Apache-2.0, see docs/third-party.md).
;; Only display metadata is inferred.  Never use it for status or permissions.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'herdrel-transport)

(defcustom herdrel-programs-file nil
  "Optional local Herdr App programs.json overlay for program recognition.
Set this to an absolute path.  After editing the file, run
`herdrel-programs-reload'.  Only display metadata is read."
  :type '(choice (const :tag "Built-in programs only" nil) file)
  :group 'herdrel)

(defconst herdrel-programs--assets
  (expand-file-name
   "assets/"
   (file-name-directory
    (or load-file-name
        (bound-and-true-p byte-compile-current-file)
        (locate-library "herdrel-programs.el")
        buffer-file-name
        default-directory)))
  "Directory containing the bundled program definitions.")

(defvar herdrel-programs--table nil
  "Program entries indexed by lowercase keys and aliases.")

(defvar herdrel-programs--shells nil
  "Shell names recognized when unwrapping launch commands.")

(defvar herdrel-programs--interpreters nil
  "Interpreter names whose arguments may identify a script.")

(defvar herdrel-programs--loaded-file nil
  "Value of `herdrel-programs-file' used for the last load attempt.")

(defun herdrel-programs--read (file)
  "Read program data from local FILE."
  (unless (and (file-name-absolute-p file) (not (file-remote-p file)))
    (error "Expected an absolute local programs file"))
  (with-temp-buffer
    (insert-file-contents file)
    (let ((data (json-parse-buffer :array-type 'list :null-object nil)))
      (dolist (key '("interpreters" "shells"))
        (unless (cl-every #'stringp (gethash key data))
          (error "Expected a list of names for %s" key)))
      data)))

(defun herdrel-programs--index (base overlay)
  "Index BASE and optional OVERLAY by program key and alias."
  (let ((entries (make-hash-table :test #'equal))
        (index (make-hash-table :test #'equal)))
    (dolist (data (delq nil (list base overlay)))
      (maphash
       (lambda (key spec)
         (let* ((id (downcase key))
                (old (gethash id entries)))
           (unless (and (stringp (gethash "name" spec key))
                        (cl-every #'stringp (gethash "match" spec)))
             (error "Invalid program entry for %s" key))
           (puthash id
                    (list :key id
                          :name (or (gethash "name" spec)
                                    (plist-get old :name)
                                    key)
                          :match (or (gethash "match" spec)
                                     (plist-get old :match)))
                    entries)))
       (gethash "programs" data (make-hash-table))))
    ;; Direct keys win except for the generic agent key (Cursor's CLI).
    (maphash (lambda (key entry) (puthash key entry index)) entries)
    (dolist (key (sort (hash-table-keys entries) #'string<))
      (let ((entry (gethash key entries)))
        (dolist (alias (plist-get entry :match))
          (let* ((id (downcase alias))
                 (old (gethash id index)))
            (when (or (null old) (equal (plist-get old :key) "agent"))
              (puthash id entry index))))))
    index))

;;;###autoload
(defun herdrel-programs-reload ()
  "Reload built-in program names and `herdrel-programs-file'."
  (interactive)
  (let* ((file (expand-file-name "programs.json" herdrel-programs--assets))
         (base (when (file-readable-p file) (herdrel-programs--read file)))
         (extra (and herdrel-programs-file
                     (herdrel-programs--read herdrel-programs-file))))
    (setq herdrel-programs--table (herdrel-programs--index base extra)
          herdrel-programs--shells
          (append (and base (gethash "shells" base))
                  (and extra (gethash "shells" extra)))
          herdrel-programs--interpreters
          (append (and base (gethash "interpreters" base))
                  (and extra (gethash "interpreters" extra)))
          herdrel-programs--loaded-file herdrel-programs-file)))

(defun herdrel-programs--base (word)
  "Return the executable part of WORD on Unix or Windows."
  (let ((case-fold-search t)
        (base (replace-regexp-in-string ".*[/\\\\]" "" word)))
    (string-remove-prefix "-" (replace-regexp-in-string "\\.exe\\'" "" base))))

(defconst herdrel-programs--powershell-word
  " *['‘’‚‛]\\(\\(?:[^'‘’‚‛]\\|['‘’‚‛]['‘’‚‛]\\)*\\)['‘’‚‛] *"
  "Match one PowerShell word, capturing its single-quoted contents.")

(defun herdrel-programs--powershell (line)
  "Read the quoted words in Herdr App's PowerShell LINE without evaluating it."
  (when (string-prefix-p "& " line)
    (let ((pos 2)
          words)
      (while (and (< pos (length line))
                  (string-match herdrel-programs--powershell-word line pos)
                  (= pos (match-beginning 0)))
        (setq pos (match-end 0))
        (push (replace-regexp-in-string
               "['‘’‚‛]\\(['‘’‚‛]\\)" "\\1" (match-string 1 line))
              words))
      (and (= pos (length line)) (nreverse words)))))

(defun herdrel-programs--unwrap (args)
  "Strip known Herdr App shell wrappers from ARGS."
  (let ((cmd (nth 2 args))
        rest)
    (when (and cmd
               (member (herdrel-programs--base (car args))
                       herdrel-programs--shells))
      (cond
       ((and (nth 4 args)
             (string-prefix-p "-" (nth 1 args))
             (string-suffix-p "c" (nth 1 args))
             (or (string-search "\"$@\"" cmd)
                 (member cmd '("command $argv[2..]; exec $argv[1] -i"
                               "command $argv[2..]; exec $argv[1] -li"))))
        (setq rest (nthcdr 4 args)))
       ((and (= (length args) 4)
             (equal (nth 1 args) "-NoExit")
             (equal cmd "-Command"))
        (setq rest (herdrel-programs--powershell (nth 3 args))))))
    (if rest (herdrel-programs--unwrap rest) args)))

(defun herdrel-programs--script (args)
  "Find the first known non-interpreter program in ARGS."
  (cl-loop for arg in args unless (string-prefix-p "-" arg)
           thereis
           (let* ((stem (replace-regexp-in-string
                         "\\.\\(?:[cm]?js\\|ts\\|py\\|rb\\)\\'" ""
                         (herdrel-programs--base arg)))
                  (entry (gethash (downcase stem) herdrel-programs--table)))
             (unless (member (plist-get entry :key)
                             herdrel-programs--interpreters)
               entry))))

(defun herdrel-programs-name (record app)
  "Resolve the display name for RECORD using reported APP when available."
  (unless (and herdrel-programs--table
               (equal herdrel-programs-file herdrel-programs--loaded-file))
    (condition-case err
        (herdrel-programs-reload)
      (error
       (display-warning 'herdrel (error-message-string err))
       (let ((herdrel-programs-file nil))
         (herdrel-programs-reload))
       (setq herdrel-programs--loaded-file herdrel-programs-file))))
  (if app
      (or (plist-get (gethash (downcase app) herdrel-programs--table) :name)
          app)
    (let* ((fg (plist-get record :foreground))
           (args (herdrel-programs--unwrap
                  (or (append (plist-get fg :argv) nil)
                      (append (plist-get record :argv) nil))))
           (first (if args
                      (herdrel-programs--base (car args))
                    (plist-get fg :name)))
           (script (and (member first herdrel-programs--interpreters)
                        (herdrel-programs--script (cdr args)))))
      (or (plist-get script :name)
          (and first
               (plist-get (gethash (downcase first) herdrel-programs--table)
                          :name))
          first
          (plist-get (gethash "shell" herdrel-programs--table) :name)
          "Shell"))))

(provide 'herdrel-programs)
;;; herdrel-programs.el ends here
