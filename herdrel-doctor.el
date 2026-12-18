;;; herdrel-doctor.el --- Herdrel diagnostics -*- lexical-binding: t; -*-

;; Copyright (C) 2026
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Keep this entry point usable even when Ghostel is missing.  Requiring
;; Ghostel itself can load a native module.  Check source on disk first.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'herdrel-state)
(require 'subr-x)
(require 'lisp-mnt)
(require 'url-vars)
(require 'url-parse)

(defvar ghostel--minimum-module-version)
(defvar ghostel-enable-osc52)
(defvar ghostel-module-directory)
(defvar herdrel--buffers)
(defvar herdrel--conn)
(defvar herdrel--connect-env)
(defvar herdrel--last-connection-error)
(defvar herdrel--machines)
(defvar herdrel--reconnect-attempt)
(defvar herdrel--reconnect-timer)
(defvar herdrel--state)
(defvar herdrel-evil-setup)
(defvar herdrel-notify-mode)
(defvar herdrel-notify-sound)
(defvar herdrel-vt-osc52-agents)
(defvar url-http-end-of-headers)
(defvar url-http-response-status)
(defvar winner-mode)
(defvar winner-mode-map)

(declare-function evil-set-initial-state "evil" (mode state))
(declare-function ghostel--module-directory "ghostel-module-install" ())
(declare-function ghostel--module-version "ghostel-module" ())
(declare-function herdrel--resolve-sound "herdrel-extras" (kind))
(declare-function herdrel--sound-needs-player-p "herdrel-extras" (file))
(declare-function herdrel--sound-player "herdrel-extras" ())
(declare-function herdrel-agents--agent-p "herdrel-ui"
                  (record &optional all finished))
(declare-function herdrel-connect "herdrel-session" (&optional command))
(declare-function herdrel-connected-p "herdrel-session" ())
(declare-function herdrel-tramp-prefix "herdrel-vt" (machine))
(declare-function herdrel-vt-ghostel-compatible-p "herdrel-vt" ())

;;; Report formatting

(defvar-local herdrel-doctor--warnings 0)
(defvar-local herdrel-doctor--unknown 0)

(defvar-local herdrel-doctor--report nil
  "Sanitized lines of the displayed snapshot, in reverse order.")

(defun herdrel-doctor--heading (title)
  "Start a report section with TITLE."
  (insert "\n" (propertize title 'face 'bold) "\n")
  (push (concat "\n" title "\n") herdrel-doctor--report))

(defun herdrel-doctor--row (label value &optional hint private)
  "Display LABEL and VALUE with optional corrective HINT.
Replace PRIVATE values in the shareable report."
  (cond (hint (cl-incf herdrel-doctor--warnings))
        ((and (not private) (stringp value) (string-prefix-p "Unknown" value))
         (cl-incf herdrel-doctor--unknown)))
  (let ((prefix (format "  %-21s " label))
        (text (format "%s" value)))
    (insert prefix (propertize text 'face (if hint 'warning 'default)) "\n")
    (push (concat prefix (if private "[redacted]" text) "\n")
          herdrel-doctor--report)
    (when hint
      (insert "    " hint "\n")
      (push (concat "    " hint "\n") herdrel-doctor--report))))

(defun herdrel-doctor--version (value)
  "Keep only simple version numbers from external VALUE in reports."
  (and (stringp value)
       (let ((case-fold-search nil))
         (string-match "\\`v?[0-9]+\\(?:\\.[0-9]+\\)*\\(?:-dev\\)?\\'" value))
       (string-remove-prefix "v" value)))

(defun herdrel-doctor--older-p (actual required)
  "Compare ACTUAL and REQUIRED using the numeric baseline for dev builds."
  (version< (string-remove-suffix "-dev" actual)
            (string-remove-suffix "-dev" required)))

;;; Core release checks

(defcustom herdrel-doctor-update-timeout 10
  "Positive number of seconds to wait for a manual Core release check."
  :type 'number
  :group 'herdrel)

(defvar-local herdrel-doctor--request nil
  "Pending check as (TIMER . RESPONSE-BUFFER), also used as its identity.")

(defvar-local herdrel-doctor--release nil
  "Last checked (VERSION . GENERATION), an error string, or nil.")

(defun herdrel-doctor--release-url ()
  "Build the Core manifest URL using the same release base as hc."
  (let* ((override (getenv "HERDR_RELEASES_URL"))
         (base (if (and override (not (string-empty-p override)))
                   override "https://releases.herdr.dev"))
         (url (url-generic-parse-url base)))
    (unless (and (member (url-type url) '("http" "https"))
                 (not (string-empty-p (or (url-host url) "")))
                 (not (string-match-p "[?#[:space:]]" base)))
      (user-error "Expected an HTTP(S) base in HERDR_RELEASES_URL"))
    (concat (replace-regexp-in-string "/+\\'" "" base) "/core/latest.json")))

(defun herdrel-doctor--read-release ()
  "Read the release version and generation from an HTTP response buffer."
  (when (and (eq url-http-response-status 200) url-http-end-of-headers)
    (goto-char url-http-end-of-headers)
    (let* ((data (json-parse-buffer))
           (version (herdrel-doctor--version (gethash "version" data)))
           (generation (gethash "generation" data)))
      (when (and version (natnump generation))
        (cons version generation)))))

(defun herdrel-doctor--cancel-check ()
  "Invalidate a pending check before releasing its timer and network buffer."
  (when-let* ((request herdrel-doctor--request))
    (setq herdrel-doctor--request nil)
    (cancel-timer (car request))
    (when (buffer-live-p (cdr request))
      (when-let* ((process (get-buffer-process (cdr request))))
        (set-process-sentinel process #'ignore)
        (delete-process process))
      (kill-buffer (cdr request)))))

(defun herdrel-doctor--refresh-in-place ()
  "Refresh the report while preserving the current line and column."
  (let ((line (line-number-at-pos)) (column (current-column)))
    (herdrel-doctor--refresh)
    (forward-line (1- line))
    (move-to-column column)))

(defun herdrel-doctor--finish-check (buffer request result)
  "Display RESULT only for the current REQUEST in Doctor BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and (derived-mode-p 'herdrel-doctor-mode)
                 (eq request herdrel-doctor--request))
        (herdrel-doctor--cancel-check)
        (setq herdrel-doctor--release result)
        (herdrel-doctor--refresh-in-place)))))

(defun herdrel-doctor--received (status buffer request)
  "Handle URL STATUS for Doctor BUFFER and REQUEST."
  (let ((response (current-buffer)))
    (unwind-protect
        (progn
          ;; URL owns any keep-alive process after successful delivery.
          (setcdr request nil)
          (herdrel-doctor--finish-check
           buffer request
           (if (plist-get status :error) "Request failed"
             (or (ignore-errors (herdrel-doctor--read-release))
                 "Invalid response"))))
      (when (buffer-live-p response) (kill-buffer response)))))

(defun herdrel-doctor-check-update ()
  "Check the latest Herdr Core release without installing it."
  (interactive)
  (unless (derived-mode-p 'herdrel-doctor-mode)
    (user-error "Run M-x herdrel-doctor first"))
  (when herdrel-doctor--request
    (user-error "Already checking for a Core update"))
  (unless (and (numberp herdrel-doctor-update-timeout)
               (> herdrel-doctor-update-timeout 0))
    (user-error
     "Set herdrel-doctor-update-timeout to a positive number of seconds"))
  (let* ((url (herdrel-doctor--release-url))
         (buffer (current-buffer))
         (request (cons nil nil))
         (url-request-method "GET")
         (url-request-data nil)
         (url-request-extra-headers nil))
    (setcar request (run-at-time herdrel-doctor-update-timeout nil
                                 #'herdrel-doctor--finish-check
                                 buffer request "Timed out"))
    (setq herdrel-doctor--request request)
    (herdrel-doctor--refresh-in-place)
    (let ((response (ignore-errors
                      (url-retrieve url #'herdrel-doctor--received
                                    (list buffer request) t t))))
      (cond ((not (eq request herdrel-doctor--request))
             (when (buffer-live-p response) (kill-buffer response)))
            ((buffer-live-p response) (setcdr request response))
            (t
             (herdrel-doctor--finish-check buffer request "Request failed"))))))

(defun herdrel-doctor--update-row (version generation)
  "Compare the checked release with connected Core VERSION and GENERATION."
  (let ((release herdrel-doctor--release))
    (cond
     (herdrel-doctor--request
      (herdrel-doctor--row "Core release" "Checking..."))
     ((stringp release)
      (herdrel-doctor--row "Core release" release "Press u to retry."))
     (release
      (herdrel-doctor--row "Latest Core release" (car release))
      (cond
       ((and generation (not (equal generation (cdr release))))
        (herdrel-doctor--row
         "Protocol generation" "Different"
         "Check client compatibility before updating Core."))
       ((not version)
        (herdrel-doctor--row "Comparison" "Connect to compare Core versions."))
       ((herdrel-doctor--older-p version (car release))
        (herdrel-doctor--row "Core update"
                             "Available. Run hc update in a terminal."))
       (t (herdrel-doctor--row "Core update" "No newer release")))))))

;;; Local installation

(defun herdrel-doctor--source (library)
  "Locate the local Lisp source of LIBRARY without loading it."
  (when-let* ((file (locate-library library))
              ((not (file-remote-p file))))
    ;; Let Emacs resolve compressed sources in the selected installation.
    (locate-library (concat library ".el") nil
                    (list (file-name-directory file)))))

(defun herdrel-doctor--package-version (library)
  "Read the version of LIBRARY without executing package code."
  (when-let* ((source (herdrel-doctor--source library)))
    (ignore-errors
      (with-temp-buffer
        (insert-file-contents source nil 0 4096)
        (herdrel-doctor--version
         (or (lm-header "package-version") (lm-header "version")))))))

(defun herdrel-doctor--button (label action)
  "Insert a local-only LABEL for an explicit ACTION."
  (insert "    ")
  (insert-text-button label 'action (lambda (_) (funcall action))
                      'follow-link t)
  (insert "\n"))

(defun herdrel-doctor--environment ()
  "Inspect the local Emacs and executable search path."
  (herdrel-doctor--heading "Environment")
  (herdrel-doctor--row
   "Herdrel"
   (or (herdrel-doctor--package-version "herdrel") "Unknown"))
  (herdrel-doctor--row "Emacs" (format "%s (%s)" emacs-version system-type)
                       (when (version< emacs-version "28.1")
                         "Use Emacs 28.1 or newer."))
  (if (bound-and-true-p module-file-suffix)
      (herdrel-doctor--row "Dynamic modules" "Supported")
    (herdrel-doctor--row "Dynamic modules" "Unavailable"
                         "Use Emacs built with modules."))
  (if-let* ((hc (ignore-errors (herdrel-transport-find-hc))))
      (herdrel-doctor--row "hc executable" hc nil t)
    (herdrel-doctor--row
     "hc executable" "Not found"
     "Install hc or set herdrel-hc-executable to its absolute path.")
    (herdrel-doctor--button
     "Customize herdrel-hc-executable"
     (lambda () (customize-option 'herdrel-hc-executable)))))

;;; Ghostel compatibility

(defun herdrel-doctor--disk-bridge ()
  "Recognize known Ghostel source signatures without loading a module."
  (when-let* ((file (herdrel-doctor--source "ghostel")))
    (ignore-errors
      (with-temp-buffer
        (insert-file-contents file)
        (when (re-search-forward
               "^(\\(?:cl-\\)?defun ghostel-make-terminal[[:space:]]+" nil t)
          (let* ((read-circle nil)
                 (args (read (current-buffer)))
                 (keys (memq '&key args)))
            (cond
             (keys
              (let ((names (mapcar (lambda (arg) (if (consp arg) (car arg) arg))
                                   (cdr keys))))
                (when (seq-every-p (lambda (key) (memq key names))
                                   '(send resize size send-files))
                  'keyword)))
             ((and (consp args) (not (memq '&rest args))) 'legacy))))))))

(defun herdrel-doctor--disk-minimum ()
  "Read a literal minimum native version from Ghostel's installer source."
  (when-let* ((file (herdrel-doctor--source "ghostel-module-install")))
    (ignore-errors
      (with-temp-buffer
        (insert-file-contents file nil 0 16384)
        (when (re-search-forward
               (concat "^(defconst ghostel--minimum-module-version[[:space:]]+"
                       "\"\\([0-9.]+\\(?:-dev\\)?\\)\"") nil t)
          (match-string 1))))))

(defun herdrel-doctor--module-dir ()
  "Find the configured or conventional local Ghostel module directory."
  (let ((dir (or (bound-and-true-p ghostel-module-directory)
                 (and (featurep 'ghostel-module-install)
                      (fboundp 'ghostel--module-directory)
                      (ignore-errors (ghostel--module-directory)))
                 (when-let* ((lib (locate-library "ghostel"))
                             (base (file-name-directory lib)))
                   (if (and (string-suffix-p "/lisp/" base)
                            (file-directory-p (expand-file-name "../etc" base)))
                       (expand-file-name ".." base)
                     base)))))
    (and dir (not (file-remote-p dir)) dir)))

(defun herdrel-doctor--disk-version (dir)
  "Read the module sidecar in DIR without loading native code."
  (ignore-errors
    (with-temp-buffer
      (insert-file-contents (expand-file-name "ghostel-module.version" dir)
                            nil 0 128)
      (string-trim (buffer-string)))))

(defun herdrel-doctor--ghostel (loaded module-loaded)
  "Check the bridge when LOADED and native version when MODULE-LOADED."
  (herdrel-doctor--heading "Ghostel")
  (let* ((library (or (and loaded (symbol-file 'ghostel-make-terminal 'defun))
                      (locate-library "ghostel")))
         (version (herdrel-doctor--package-version "ghostel"))
         (disk (and (not loaded) library (herdrel-doctor--disk-bridge))))
    (herdrel-doctor--row "Package on disk"
                         (if library (or version "Unknown") "Missing")
                         (unless library "Install Ghostel 0.65.0 or newer."))
    (when library (herdrel-doctor--row "Library" library nil t))
    (cond
     ((eq disk 'keyword)
      (herdrel-doctor--row "Bridge API" "Keyword signature on disk (unloaded)"))
     ((eq disk 'legacy)
      (herdrel-doctor--row
       "Bridge API" "Legacy positional API on disk"
       "Upgrade Ghostel to 0.65.0+ and restart Emacs."))
     ((not loaded)
      (herdrel-doctor--row "Bridge API" "Unknown (Ghostel not loaded)"))
     (t
      (require 'herdrel-vt)
      (if (herdrel-vt-ghostel-compatible-p)
          (herdrel-doctor--row "Bridge API" "Compatible")
        (herdrel-doctor--row
         "Bridge API" "Incompatible"
         (concat "Upgrade to Ghostel 0.65.0+ with the keyword bridge "
                 "and restart Emacs."))))))
  (herdrel-doctor--module module-loaded))

(defun herdrel-doctor--module (module-loaded)
  "Report the native module on disk or in memory when MODULE-LOADED."
  ;; Optional Ghostel internals are hints only.  Never invoke the installer.
  (let* ((dir (herdrel-doctor--module-dir))
         (path (and dir (bound-and-true-p module-file-suffix)
                    (expand-file-name
                     (concat "ghostel-module" module-file-suffix) dir)))
         (present (and path (file-regular-p path)))
         (version (herdrel-doctor--version
                   (cond
                    (module-loaded
                     (and (fboundp 'ghostel--module-version)
                          (ignore-errors (ghostel--module-version))))
                    (present (herdrel-doctor--disk-version dir)))))
         (minimum (herdrel-doctor--version
                   (or (bound-and-true-p ghostel--minimum-module-version)
                       (herdrel-doctor--disk-minimum)))))
    (herdrel-doctor--row "Native module"
                         (if module-loaded "Loaded" "Not loaded"))
    (when path
      (herdrel-doctor--row "Module file" path
                           (unless (or present module-loaded)
                             (concat "File missing. Install the native module "
                                     "for this Ghostel release."))
                           t))
    (herdrel-doctor--row (if module-loaded "Loaded version" "On-disk version")
                         (or version "Unknown"))
    (herdrel-doctor--row "Required module" (or minimum "Unknown"))
    (when (and path (not present) (not module-loaded))
      (herdrel-doctor--button
       "Ghostel module installation instructions"
       (lambda ()
         (browse-url "https://github.com/dakra/ghostel#installation"))))
    (cond
     ((not (and version minimum))
      (herdrel-doctor--row "Module check" "Unknown"))
     ((herdrel-doctor--older-p version minimum)
      (herdrel-doctor--row
       "Module check" "Outdated"
       "Update the Ghostel native module and restart Emacs."))
     (t (herdrel-doctor--row "Module check" "Meets minimum")))))

;;; Local settings

(defun herdrel-doctor--settings ()
  "Inspect local input, clipboard and notification settings."
  (herdrel-doctor--heading "Local settings")
  (let ((winner (and (bound-and-true-p winner-mode)
                     (bound-and-true-p winner-mode-map)
                     (lookup-key winner-mode-map (kbd "C-c")))))
    (herdrel-doctor--row
     "Winner C-c" (if winner "Bound" "Free")
     (when winner
       (concat "May intercept SIGINT. After enabling Winner, use "
               "(define-key winner-mode-map (kbd \"C-c\") nil)."))))
  (herdrel-doctor--row
   "OSC 52 in Herdrel"
   (cond ((bound-and-true-p herdrel-vt-osc52-agents) "Agent allowlist")
         ((bound-and-true-p ghostel-enable-osc52) "Globally enabled")
         (t "Disabled by default")))
  (herdrel-doctor--notifications))

(defun herdrel-doctor--notifications ()
  "Report notification and sound settings."
  (herdrel-doctor--row "Notifications"
                       (if (bound-and-true-p herdrel-notify-mode) "On" "Off"))
  (herdrel-doctor--row
   "Sound" (cond ((getenv "HERDR_APP_NO_SOUND") "Muted by HERDR_APP_NO_SOUND")
                 ((not (bound-and-true-p herdrel-notify-sound)) "Off")
                 ((not (bound-and-true-p herdrel-notify-mode))
                  "Inactive (notifications off)")
                 (t "On")))
  (when (bound-and-true-p herdrel-notify-sound)
    (cond
     ((not (featurep 'herdrel-extras))
      (herdrel-doctor--row "External player" "Unknown"))
     ((herdrel--sound-player)
      (herdrel-doctor--row "External player" "Found"))
     (t
      (herdrel-doctor--row
       "External player" "None found"
       (when (and (bound-and-true-p herdrel-notify-mode)
                  (not (getenv "HERDR_APP_NO_SOUND"))
                  (seq-some #'herdrel-doctor--needs-player-p '(done blocked)))
         (concat "Configure herdrel-notify-sound-players "
                 "or set the affected sound to bell.")))))))

(defun herdrel-doctor--needs-player-p (kind)
  "Return non-nil if the enabled sound for KIND needs an external player."
  (and (memq herdrel-notify-sound (list t kind))
       (herdrel--sound-needs-player-p (herdrel--resolve-sound kind))))

;;; Core session

(defun herdrel-doctor--views (conn)
  "Count live terminal buffers attached to CONN, observers and detached views."
  (let ((attached 0) (observers 0) (detached 0))
    (when (bound-and-true-p herdrel--buffers)
      (maphash
       (lambda (_ buf)
         (when (buffer-live-p buf)
           (if (and conn (eq conn (buffer-local-value 'herdrel-vt--conn buf))
                    (buffer-local-value 'herdrel-vt--channel buf))
               (progn (cl-incf attached)
                      (when (buffer-local-value 'herdrel-vt--observe-p buf)
                        (cl-incf observers)))
             (cl-incf detached))))
       herdrel--buffers))
    (herdrel-doctor--row "Terminal buffers"
                         (format "%d attached (%d observing), %d detached"
                                 attached observers detached))))

(defun herdrel-doctor--connect ()
  "Connect only on explicit request and update the report after the attempt."
  (let ((buffer (current-buffer)))
    (require 'herdrel-session)
    (unwind-protect
        (unless (herdrel-connected-p) (herdrel-connect))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (when (derived-mode-p 'herdrel-doctor-mode)
            (herdrel-doctor--refresh)))))))

(defun herdrel-doctor--connection ()
  "Report the existing Core connection and cached state without RPC."
  (let* ((conn (bound-and-true-p herdrel--conn))
         (live (and conn (jsonrpc-running-p conn)))
         (hello (and live (herdrel-rpc-hello-result conn)))
         (version (herdrel-doctor--version (plist-get hello :version)))
         (state (and live (bound-and-true-p herdrel--state)))
         (events (and live (fboundp 'herdrel-connected-p)
                      (herdrel-connected-p)))
         (env (and live (bound-and-true-p herdrel--connect-env))))
    (herdrel-doctor--heading "Connection")
    (herdrel-doctor--row "Core" (if live "Connected" "Disconnected"))
    (if live
        (herdrel-doctor--row
         "Core version" (or version "Unknown")
         (when (and version
                    (herdrel-doctor--older-p version "0.1.23"))
           "Below the tested baseline. Upgrade Core to 0.1.23 or newer."))
      (when-let* ((failure (bound-and-true-p herdrel--last-connection-error))
                  (details (substring-no-properties (cdr failure))))
        (herdrel-doctor--row
         "Last error" (car failure)
         "Check the session settings and the local details below.")
        (herdrel-doctor--row
         "Local details"
         (truncate-string-to-width
          (replace-regexp-in-string "[[:cntrl:]]+" " " details) 400 nil nil t)
         nil t))
      (when (and (locate-library "ghostel")
                 (ignore-errors (herdrel-transport-find-hc)))
        (herdrel-doctor--button "Connect to Core" #'herdrel-doctor--connect)))
    (herdrel-doctor--update-row version (plist-get hello :generation))
    (when (bound-and-true-p herdrel--reconnect-timer)
      (herdrel-doctor--row
       "Reconnect"
       (format "Scheduled (attempt %d)" herdrel--reconnect-attempt)))
    (dolist (key '("HC_SESSION" "HC_SOCKET"))
      (let ((value (if env (cdr (assoc key env)) (getenv key))))
        (herdrel-doctor--row key (or value "Default") nil value)))
    (herdrel-doctor--row "Event subscription" (if events "Active" "Inactive")
                         (when (and live (not events))
                           "Reconnect with M-x herdrel-connect."))
    (herdrel-doctor--capabilities conn hello)
    (herdrel-doctor--runtime (and live conn) (and events state))))

(defun herdrel-doctor--capabilities (conn hello)
  "Report features of CONN advertised by the HELLO response."
  (herdrel-doctor--heading "Capabilities")
  (dolist (item '(("Automatic input" :features "automatic_input")
                  ("Resize notifications" :features "resize_notifications")
                  ("Size control" :features "size_control")
                  ("Chunked uploads" :features "put_chunks")
                  ("Remote machines" :methods "machine.list")))
    (herdrel-doctor--row
     (car item)
     (cond ((not (vectorp (plist-get hello (cadr item)))) "Unknown")
           ((herdrel-rpc--hello-has-p conn (cadr item) (caddr item))
            "Supported")
           (t "Not advertised")))))

(defun herdrel-doctor--runtime (conn state)
  "Report terminal buffers for CONN and counts from subscribed STATE."
  (herdrel-doctor--heading "Runtime")
  (herdrel-doctor--views conn)
  (if (not state)
      (herdrel-doctor--row "Snapshot" "Unavailable")
    (require 'herdrel-ui)
    (let* ((records (herdrel-state-terminals-list state t))
           (agents (seq-count #'herdrel-agents--agent-p records)))
      (herdrel-doctor--row "Live terminals" (length records))
      (herdrel-doctor--row "Live agents" agents)
      (when (and records (zerop agents))
        (herdrel-doctor--row
         "Agents view"
         (concat "No agent status or template. Press a in Agents "
                 "to include all terminals.")))
      (herdrel-doctor--row "Cached machines" (length herdrel--machines))
      (when herdrel--machines
        (let ((mapped (seq-count (lambda (machine)
                                   (herdrel-tramp-prefix
                                    (plist-get machine :name)))
                                 herdrel--machines)))
          (herdrel-doctor--row
           "TRAMP mappings"
           (format "%d mapped, %d unmapped" mapped
                   (- (length herdrel--machines) mapped))))))))

;;; Diagnostic buffer

(defun herdrel-doctor-copy ()
  "Copy the displayed report without private paths or session values."
  (interactive)
  (unless (and (derived-mode-p 'herdrel-doctor-mode) herdrel-doctor--report)
    (user-error "Run M-x herdrel-doctor first"))
  (kill-new (apply #'concat (reverse herdrel-doctor--report)))
  (message "Copied sanitized Herdrel diagnostics"))

(defun herdrel-doctor--refresh (&rest _)
  "Refresh the current diagnostic snapshot."
  (unless (derived-mode-p 'herdrel-doctor-mode)
    (user-error "Not a Herdrel Doctor buffer"))
  (let ((inhibit-read-only t))
    (erase-buffer)
    (setq herdrel-doctor--warnings 0
          herdrel-doctor--unknown 0
          herdrel-doctor--report nil)
    (insert (propertize "Herdrel Doctor" 'face 'bold)
            "    g refresh    u check Core update"
            "    w copy sanitized report    q quit\n")
    (herdrel-doctor--environment)
    (herdrel-doctor--ghostel (featurep 'ghostel) (featurep 'ghostel-module))
    (herdrel-doctor--settings)
    (herdrel-doctor--connection)
    (when-let* ((lib (locate-library "herdrel"))
                (guide (expand-file-name "docs/troubleshooting.md"
                                         (file-name-directory lib)))
                ((file-readable-p guide)))
      (herdrel-doctor--button "Open troubleshooting guide"
                              (lambda () (view-file guide))))
    (goto-char (point-min))
    (forward-line 1)
    (let ((summary (format "Warnings: %d    Unknown: %d\n"
                           herdrel-doctor--warnings herdrel-doctor--unknown)))
      (insert (propertize summary 'face
                          (if (> herdrel-doctor--warnings 0) 'warning 'bold)))
      (setq herdrel-doctor--report
            (append herdrel-doctor--report (list summary "Herdrel Doctor\n"))))
    (goto-char (point-min))
    (set-buffer-modified-p nil)))

(defvar herdrel-doctor-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map "u" #'herdrel-doctor-check-update)
    (define-key map "w" #'herdrel-doctor-copy)
    map)
  "Keymap for Herdrel diagnostics.")

;;;###autoload
(define-derived-mode herdrel-doctor-mode special-mode "Herdrel Doctor"
  "Inspect Herdrel without starting a connection or a terminal."
  (dolist (hook '(kill-buffer-hook change-major-mode-hook quit-window-hook))
    (add-hook hook #'herdrel-doctor--cancel-check nil t))
  (setq-local revert-buffer-function #'herdrel-doctor--refresh))

(with-eval-after-load 'evil
  (when (or (not (boundp 'herdrel-evil-setup)) herdrel-evil-setup)
    (evil-set-initial-state 'herdrel-doctor-mode 'emacs)))

;;;###autoload
(defun herdrel-doctor ()
  "Display local diagnostics and the current Core snapshot."
  (interactive)
  (let ((buffer (get-buffer-create "*herdrel-doctor*")))
    (with-current-buffer buffer
      (unless (derived-mode-p 'herdrel-doctor-mode) (herdrel-doctor-mode))
      (herdrel-doctor--refresh))
    (pop-to-buffer buffer)))

(provide 'herdrel-doctor)
;;; herdrel-doctor.el ends here
