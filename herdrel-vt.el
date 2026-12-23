;;; herdrel-vt.el --- Ghostel-bridged VT buffer for Herdr Core attach streams -*- lexical-binding: t; -*-

;; Copyright (C) 2026
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Bridges a Herdr Core framed `terminal.attach' channel to an Emacs buffer
;; backed by `ghostel's public Bridged Terminal API (selected in P0.1,
;; see docs/p0.1-vt-evaluation.md).
;;
;; Key guarantees:
;; - 1 Core terminal = 1 Emacs buffer, zero local OS subprocesses.
;; - Kill buffer detaches (`CLOSE') cleanly without ending the Core program.
;; - Unified FIFO receive queue enforces strict stream order between
;;   `SIZE_CONTROL' / observer `RESIZE' frames and `DATA' bytes, while
;;   draining in bounded byte slices to keep single-threaded Emacs responsive.
;; - Batched `CREDIT' is returned strictly after bytes are consumed by VT.
;; - Source-level `AUTOMATIC_INPUT' (kind 6) vs user `DATA' (kind 0) split
;;   by marking synchronous replies during output and resize.
;; - Single leader-window arbitration prevents multi-window resize ping-pong.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'ghostel)
(require 'herdrel-color)
(require 'herdrel-transport)
(require 'herdrel-rpc)
(require 'herdrel-state)

(declare-function herdrel-bookmark-make-record "herdrel-extras" ())
(declare-function herdrel-desktop-save-buffer "herdrel-extras" (desktop-dirname))
(declare-function herdrel--handle-dropped-files "herdrel-extras" (files))
(declare-function herdrel-vt--setup-readonly-navigation "herdrel-extras" ())
(declare-function herdrel-vt--teardown-readonly-navigation "herdrel-extras" ())
(autoload 'herdrel--handle-dropped-files "herdrel-extras")

(defvar evil-default-cursor)
(defvar evil-emacs-state-cursor)

;;; Customization

(defcustom herdrel-machine-tramp-alist nil
  "Optional alist mapping Core machine names to TRAMP prefixes.
Each entry is `(MACHINE . TRAMP-PREFIX)', e.g. `((\"box\" . \"/ssh:box:\"))'.
When configured, remote terminals on MACHINE sync `default-directory' to
TRAMP and `herdrel-find-file' opens writable TRAMP files instead of read-only
Core `file.read'."
  :type '(alist :key-type (string :tag "Core machine name")
                :value-type (string :tag "TRAMP prefix (e.g. /ssh:host:)"))
  :group 'herdrel)

(defcustom herdrel-vt-chunk-budget (* 32 1024)
  "Maximum unibyte bytes fed to VT per event-loop slice before yielding."
  :type 'integer
  :group 'herdrel)

(defcustom herdrel-vt-credit-batch (* 32 1024)
  "Consumed bytes threshold for sending a batched CREDIT frame to Core."
  :type 'integer
  :group 'herdrel)

(defcustom herdrel-vt-resize-debounce 0.15
  "Seconds to debounce window resize notifications sent to Core."
  :type 'number
  :group 'herdrel)

(defcustom herdrel-vt-main-screen-rows-resize 'grow-only
  "How to handle height-only (same width) window changes on the main screen.
Many CLI agents render on the main screen rather than the alternate screen
and repaint their entire UI on every SIGWINCH, duplicating scrollback when
a transient menu, minibuffer, or bottom popup temporarily shrinks height.
- `grow-only' (default): ignore height shrinks on the main screen so popups
  never trigger SIGWINCH (and restoring to the original height is a no-op),
  while still allowing height growth when maximizing a small window; entering
  alt-screen (`vim', `less', `htop') automatically syncs the true height.
- `ignore': skip all automatic rows-only RESIZE on the main screen.
- `always': resize on any rows or cols change (still skipping transient
  minibuffer height changes).
- A positive number of seconds: defer rows-only resizes on the main screen
  by that delay so transient popups cancel out without sending RESIZE."
  :type '(choice (const :tag "Grow only on main screen (recommended)" grow-only)
                 (const :tag "Ignore rows-only resize on main screen" ignore)
                 (const :tag "Always resize" always)
                 (number :tag "Defer rows-only resize (seconds)"))
  :group 'herdrel)

(defcustom herdrel-vt-attach-history 2000
  "Number of scrollback history lines requested on `terminal.attach'."
  :type 'integer
  :group 'herdrel)

(defcustom herdrel-vt-buffer-name-fields '(name program address)
  "Ordered fields for the label in `herdrel-vt-buffer-name-format'.
Missing values are skipped.  The address is used if the label is empty.
Fields such as `title' and `cwd' can change while a terminal runs.
Manual buffer renames take precedence."
  :type `(repeat (choice ,@herdrel-terminal-field-choices))
  :group 'herdrel)

(defcustom herdrel-vt-buffer-name-format "*herdrel: %s*"
  "Format string for terminal buffer names (`%s' is the terminal label)."
  :type 'string
  :group 'herdrel)

(defcustom herdrel-vt-buffer-name-function nil
  "Optional function that returns a complete terminal buffer name.
Called with ADDRESS and RECORD, the Core terminal plist or nil.
Use `herdrel-terminal-field' to read the shared display fields.
Return nil to use `herdrel-vt-buffer-name-fields' and
`herdrel-vt-buffer-name-format'.  The function may run repeatedly
as metadata changes.  Manual buffer renames take precedence."
  :type '(choice (const :tag "Use fields and format" nil) function)
  :group 'herdrel)

(defcustom herdrel-vt-minimum-contrast 4.5
  "Minimum WCAG contrast ratio enforced for terminal text, or nil to disable.
When set to a number greater than 1.0 (default 4.5, WCAG AA), foreground
colors with insufficient contrast against their cell or buffer background
are automatically darkened on light themes or lightened on dark themes while
preserving hue.  This keeps CLI output legible on light Emacs backgrounds
without turning the terminal background dark."
  :type '(choice (const :tag "Disabled" nil)
                 (number :tag "WCAG ratio (e.g. 4.5)"))
  :group 'herdrel)

(defcustom herdrel-vt-hide-cursor-while-streaming 0.15
  "Hide the Emacs cursor during active terminal output bursts, or nil.
When set to a positive number of seconds (default 0.15), suppresses the
Emacs cursor while non-interactive terminal output is actively streaming so
a hopping block cursor never flashes across the buffer during TUI updates.
The cursor is restored once output pauses for this duration, immediately
when the user types, or upon entering copy/Emacs read-only mode."
  :type '(choice (const :tag "Disabled" nil)
                 (number :tag "Quiet seconds before restoring cursor"))
  :group 'herdrel)

(defcustom herdrel-vt-osc52-agents nil
  "List of agent/program names allowed to write clipboard via OSC 52, or nil.
When non-nil (e.g. `(\"codex\" \"claude\")'), enables `ghostel-enable-osc52'
buffer-locally for terminals matching `status.app', `template', or
`foreground.name' (case-insensitively), and disables it for other terminals.
When nil, leaves `ghostel-enable-osc52' untouched."
  :type '(choice (const :tag "Use `ghostel-enable-osc52' as-is" nil)
                 (repeat :tag "Allowed agent/program names" string))
  :group 'herdrel)

;;; Buffer-local state

(defvar herdrel-vt--next-attach-id 0 "Monotonic attach stream counter.")
(defvar-local herdrel-vt--contrast-tick nil "Last `buffer-modified-tick' contrast-checked.")
(defvar-local herdrel-vt--contrast-covered nil
  "Sorted list of `(BEG . END)' ranges already contrast-checked at current tick.")
(defvar-local herdrel-vt--contrast-key nil
  "Color key `(FG BG RATIO)' for `herdrel-vt--contrast-covered'.")
(defvar-local herdrel-vt--last-alt-screen-p nil "Last observed `ghostel-alt-screen-p' state.")
(defvar-local herdrel-vt--streaming-cursor-hidden nil
  "Non-nil while cursor is hidden during streaming.")
(defvar-local herdrel-vt--saved-ignore-cursor-change nil
  "Saved `ghostel-ignore-cursor-change'.")
(defvar-local herdrel-vt--saved-cursor-type nil
  "Saved `cursor-type' before streaming suppression.")
(defvar-local herdrel-vt--cursor-restore-timer nil
  "Timer restoring cursor after streaming pauses.")
(defvar-local herdrel-vt--last-user-input-time nil
  "Float time of last user input sent to Core.")
(defvar-local herdrel-vt--conn nil "Active `herdrel-rpc-connection'.")
(defvar-local herdrel-vt--core-id nil
  "Core instance ID (`hello.core.id') owning this buffer.")
(defvar-local herdrel-vt--address nil
  "Core terminal address (e.g. \"t1\" or \"box/t7\").")
(defvar-local herdrel-vt--channel nil
  "Active attach stream channel u32, or nil if detached.")
(defvar-local herdrel-vt--attach-id nil
  "Monotonic integer ID of the active attach stream.")
(defvar-local herdrel-vt--observe-p nil
  "Non-nil when attached in read-only observe mode.")
(defvar-local herdrel-vt--automatic-input-p nil
  "Non-nil when path negotiated `automatic_input'.")
(defvar-local herdrel-vt--size-control-p nil
  "Non-nil when path negotiated `size_control'.")
(defvar-local herdrel-vt--resize-notifications-p nil
  "Non-nil when observer negotiated `resize_notifications'.")
(defvar-local herdrel-vt--leads-p nil
  "Non-nil when Core reports this viewer leads size control.")
(defvar-local herdrel-vt--leader-window nil
  "Single Emacs window currently owning size requests.")
(defvar-local herdrel-vt--last-sent-size nil
  "Last (COLS . ROWS) sent via RESIZE or FACTS.size.")
(defvar-local herdrel-vt--last-facts nil "Last FACTS plist sent to Core.")
(defvar-local herdrel-vt--focus-state nil "Last FOCUS boolean sent to Core.")
(defvar-local herdrel-vt--passive-focus-pending nil
  "Non-nil until `:resumed t' initial focus is recorded.")
(defvar-local herdrel-vt--managed-buffer-name nil
  "Last auto-generated name so manual renames stick.")
(defvar-local herdrel-vt--rx-queue nil "FIFO queue of stream items awaiting VT consumption.")
(defvar-local herdrel-vt--rx-tail nil "Last cons cell of `herdrel-vt--rx-queue' for O(1) append.")
(defvar-local herdrel-vt--rx-bytes 0 "Total queued DATA bytes awaiting VT consumption.")
(defvar-local herdrel-vt--drain-timer nil "0-second yield timer draining `herdrel-vt--rx-queue'.")
(defvar-local herdrel-vt--uncredited-bytes 0 "Consumed DATA bytes pending CREDIT return.")
(defvar-local herdrel-vt--resize-timer nil "Debounce timer for outbound RESIZE / FACTS.size.")
(defvar-local herdrel-vt--pending-resize nil "Debounced (COLS . ROWS) awaiting send.")
(defvar-local herdrel-vt--reattach-on-close nil
  "Connection for which a subsequent Core CLOSE should trigger reattach.")
(defvar-local herdrel-vt--on-close-fn nil "Optional callback (fn BUF REASON) on stream CLOSE.")
(defvar-local herdrel-vt--on-lost-fn nil "Optional callback (fn BUF EVENT) on transport loss.")

;;; Hooks

(defvar herdrel-vt-close-hook nil
  "Hook run with (BUFFER REASON-PLIST) when Core closes an attach stream.")

(defvar herdrel-vt-lost-hook nil
  "Hook run with (BUFFER EVENT) when the Core connection drops while attached.")

(defvar herdrel-vt-size-control-hook nil
  "Hook run with (BUFFER COLS ROWS LEADS) when a SIZE_CONTROL frame is applied.")

;;; Color & FACTS helpers

(defmacro herdrel-vt--cancel-timer (var)
  "Cancel timer stored in variable VAR and set VAR to nil."
  (declare (debug (symbolp)))
  `(when ,var
     (cancel-timer ,var)
     (setq ,var nil)))

(defun herdrel-vt--active-transport (&optional allow-observe)
  "Return live `herdrel-transport' for current buffer's attach stream, or nil.
Unless ALLOW-OBSERVE is non-nil, returns nil in read-only observe mode."
  (when (and herdrel-vt--conn herdrel-vt--channel
             (or allow-observe (not herdrel-vt--observe-p)))
    (let ((tr (herdrel-rpc--transport herdrel-vt--conn)))
      (when (herdrel-transport-live-p tr) tr))))

(defun herdrel-vt--default-colors (&optional frame)
  "Return (FG-HEX . BG-HEX) for `ghostel-default' on FRAME."
  (let* ((fr (or frame (selected-frame)))
         (light (eq (and (frame-live-p fr) (frame-parameter fr 'background-mode)) 'light)))
    (cons (or (herdrel-color-to-hex (face-attribute 'ghostel-default :foreground fr 'default) fr)
              (if light "#000000" "#ffffff"))
          (or (herdrel-color-to-hex (face-attribute 'ghostel-default :background fr 'default) fr)
              (if light "#ffffff" "#000000")))))

(defconst herdrel-vt--contrast-tail-chars 16384
  "Trailing character span scanned pre-redisplay when no dirty region exists.")

(defun herdrel-vt--contrast-clamp-intervals (intervals pmin pmax)
  "Clamp sorted INTERVALS to [PMIN, PMAX] and drop empty spans."
  (let (out)
    (dolist (iv intervals)
      (let ((a (max pmin (car iv)))
            (b (min pmax (cdr iv))))
        (when (< a b)
          (push (cons a b) out))))
    (nreverse out)))

(defun herdrel-vt--contrast-uncovered-gaps (intervals beg end)
  "Return sub-ranges of [BEG, END] not covered by sorted INTERVALS."
  (when (< beg end)
    (let ((cur beg)
          gaps)
      (dolist (iv intervals)
        (when (< cur end)
          (let ((a (car iv))
                (b (cdr iv)))
            (when (> b cur)
              (when (> a cur)
                (push (cons cur (min a end)) gaps))
              (setq cur (max cur b))))))
      (when (< cur end)
        (push (cons cur end) gaps))
      (nreverse gaps))))

(defun herdrel-vt--contrast-add-interval (intervals beg end)
  "Merge [BEG, END] into sorted disjoint INTERVALS."
  (if (>= beg end)
      intervals
    (let ((merged nil)
          (new-a beg)
          (new-b end)
          (inserted nil))
      (dolist (iv intervals)
        (let ((a (car iv))
              (b (cdr iv)))
          (cond
           ((< b new-a) (push iv merged))
           ((> a new-b)
            (unless inserted
              (push (cons new-a new-b) merged)
              (setq inserted t))
            (push iv merged))
           (t
            (setq new-a (min new-a a)
                  new-b (max new-b b))))))
      (unless inserted
        (push (cons new-a new-b) merged))
      (nreverse merged))))

(cl-defun herdrel-vt--apply-contrast (buffer &key start end incremental window)
  "Enforce `herdrel-vt-minimum-contrast' on text in BUFFER.
Optional START and END restrict the region; when omitted, targets the trailing
viewport span up to `point-max'.  When INCREMENTAL is non-nil (from
`ghostel-inhibit-anchor-functions'), scans only `ghostel--repainted-region'
provided earlier redraws were not missed.  Optional WINDOW supplies the frame."
  (when (and (numberp herdrel-vt-minimum-contrast)
             (> herdrel-vt-minimum-contrast 1.0)
             (buffer-live-p buffer))
    (with-current-buffer buffer
      (let* ((win (or (and (window-live-p window) window)
                      (get-buffer-window buffer t)))
             (fr (if (window-live-p win) (window-frame win) (selected-frame)))
             (defs (herdrel-vt--default-colors fr))
             (key (list (car defs) (cdr defs) herdrel-vt-minimum-contrast))
             (pmin (point-min))
             (pmax (point-max))
             (beg (max pmin (min pmax (or start (- pmax herdrel-vt--contrast-tail-chars)))))
             (lim (max beg (min pmax (or end pmax))))
             (tick (buffer-modified-tick))
             (same-key (equal key herdrel-vt--contrast-key)))
        (cond
         ;; Unchanged buffer & theme: scan only newly exposed gaps (O(1) no-op if covered).
         ((and same-key (eql tick herdrel-vt--contrast-tick))
          (let* ((covered (herdrel-vt--contrast-clamp-intervals
                           herdrel-vt--contrast-covered pmin pmax))
                 (gaps (herdrel-vt--contrast-uncovered-gaps covered beg lim)))
            (setq herdrel-vt--contrast-covered covered)
            (when gaps
              (dolist (g gaps)
                (herdrel-color-apply-region-contrast
                 (car g) (cdr g) (car defs) (cdr defs) herdrel-vt-minimum-contrast fr))
              (setq herdrel-vt--contrast-covered
                    (herdrel-vt--contrast-add-interval covered beg lim)
                    herdrel-vt--contrast-tick (buffer-modified-tick)))))
         ;; Anchored incremental redraw with intact tail coverage: scan only dirty region.
         ((let* ((dirty (and incremental (null start) same-key herdrel-vt--contrast-tick
                             (bound-and-true-p ghostel--repainted-region)))
                 (covered (and (consp dirty)
                               (herdrel-vt--contrast-clamp-intervals
                                herdrel-vt--contrast-covered pmin pmax)))
                 (d-beg (and (consp dirty) (max pmin (min pmax (car dirty)))))
                 (d-end (and (consp dirty) (max d-beg (min pmax (cdr dirty)))))
                 (tail-beg (max pmin (- pmax herdrel-vt--contrast-tail-chars))))
            (when (and (consp dirty)
                       (null (herdrel-vt--contrast-uncovered-gaps covered tail-beg d-beg))
                       (null (herdrel-vt--contrast-uncovered-gaps covered d-end pmax)))
              (herdrel-color-apply-region-contrast
               d-beg d-end (car defs) (cdr defs) herdrel-vt-minimum-contrast fr)
              (setq herdrel-vt--contrast-covered
                    (herdrel-vt--contrast-add-interval covered d-beg d-end)
                    herdrel-vt--contrast-tick (buffer-modified-tick))
              t)))
         ;; Cold start, theme change, or external/un-anchored redraw: reset coverage.
         (t
          (herdrel-color-apply-region-contrast
           beg lim (car defs) (cdr defs) herdrel-vt-minimum-contrast fr)
          (setq herdrel-vt--contrast-key key
                herdrel-vt--contrast-covered (when (< beg lim) (list (cons beg lim)))
                herdrel-vt--contrast-tick (buffer-modified-tick))))))))

(defun herdrel-vt--post-redraw-contrast (window _force)
  "Buffer-local `ghostel-inhibit-anchor-functions' hook enforcing contrast.
Adjusts low-contrast foregrounds in WINDOW's buffer inside `ghostel''s
`inhibit-redisplay' pass and returns nil so anchoring proceeds normally."
  (when (window-live-p window)
    (herdrel-vt--apply-contrast (window-buffer window) :incremental t :window window))
  nil)

(defun herdrel-vt--pre-redisplay-contrast (window)
  "Buffer-local `pre-redisplay-functions' hook enforcing contrast before paint.
Ensures visible text in WINDOW always meets `herdrel-vt-minimum-contrast',
including after mouse-wheel scrolling, un-anchored redraws, observe mode,
or theme changes, without calling `(window-end WINDOW t)'."
  (when (and (numberp herdrel-vt-minimum-contrast)
             (> herdrel-vt-minimum-contrast 1.0)
             (window-live-p window))
    (let ((buf (window-buffer window)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (let* ((ws (window-start window))
                 (we (window-end window nil))
                 (lim (min (point-max)
                           (max (if (integerp we) we ws)
                                (+ ws herdrel-vt--contrast-tail-chars)))))
            (herdrel-vt--apply-contrast buf :start ws :end lim :window window)))))))

(defun herdrel-vt-collect-facts (&optional frame cols rows)
  "Collect Core `Display' FACTS plist from FRAME (defaults to selected frame).
Resolves colors from `ghostel-default' with `background-mode' fallback,
omits `:cell' on TTY frames, and includes `:size' when COLS and ROWS are
positive integers."
  (let* ((fr (or frame (selected-frame)))
         (defs (herdrel-vt--default-colors fr))
         (cur (herdrel-color-to-hex (face-attribute 'cursor :background fr t) fr))
         (plist nil))
    (when (car defs) (setq plist (plist-put plist :fg (car defs))))
    (when (cdr defs) (setq plist (plist-put plist :bg (cdr defs))))
    (when cur (setq plist (plist-put plist :cursor cur)))
    (when (and (frame-live-p fr) (display-graphic-p fr))
      (let ((cw (frame-char-width fr)) (ch (frame-char-height fr)))
        (when (and (integerp cw) (> cw 0) (integerp ch) (> ch 0))
          (setq plist (plist-put plist :cell (vector cw ch))))))
    (when (and (integerp cols) (> cols 0) (integerp rows) (> rows 0))
      (setq plist (plist-put plist :size (list :cols cols :rows rows))))
    (or plist (herdrel-rpc-empty-object))))

(defun herdrel-vt-send-facts (&optional buffer cols rows force)
  "Send updated FACTS for BUFFER if changed (or FORCE is non-nil).
Optional COLS and ROWS report passive size preference; observers skip FACTS."
  (with-current-buffer (or buffer (current-buffer))
    (when-let* ((tr (herdrel-vt--active-transport)))
      (let* ((win (herdrel-vt-pick-leader-window (current-buffer)))
             (fr (if (window-live-p win) (window-frame win) (selected-frame)))
             (facts (herdrel-vt-collect-facts fr cols rows)))
        (when (or force (not (equal facts herdrel-vt--last-facts)))
          (setq herdrel-vt--last-facts facts)
          (herdrel-transport-send-facts tr herdrel-vt--channel facts))))))

;;; Single leader-window size arbitration (pure, unit-testable)

(defun herdrel-vt-pick-leader-window (buffer &optional current-leader)
  "Select the single leader window for BUFFER among its visible windows.
Prefers `selected-window' if it displays BUFFER; otherwise retains
CURRENT-LEADER (or `herdrel-vt--leader-window') if still showing BUFFER;
otherwise falls back to the first visible window showing BUFFER, or nil."
  (let* ((wins (get-buffer-window-list buffer nil t))
         (sel (selected-window))
         (cur (or current-leader
                  (and (buffer-live-p buffer)
                       (buffer-local-value 'herdrel-vt--leader-window buffer)))))
    (cond
     ((null wins) nil)
     ((memq sel wins) sel)
     ((and cur (memq cur wins)) cur)
     (t (car wins)))))

(defun herdrel-vt-window-grid-size (window)
  "Return (COLS . ROWS) for WINDOW, or nil if invalid/invisible."
  (when (window-live-p window)
    (let ((cols (with-selected-window window (window-max-chars-per-line window)))
          (rows (with-selected-window window (floor (window-screen-lines)))))
      (when (and (integerp cols) (> cols 0) (integerp rows) (> rows 0))
        (cons cols rows)))))

(defun herdrel-vt--rows-only-main-screen-p (cols)
  "Return non-nil if COLS equals the last sent width while on the main screen."
  (and herdrel-vt--last-sent-size
       (= cols (car herdrel-vt--last-sent-size))
       (not (ghostel-alt-screen-p))))

(defun herdrel-vt-should-request-resize-p (buffer window cols rows)
  "Return non-nil if WINDOW is allowed to request (COLS . ROWS) for BUFFER."
  (with-current-buffer buffer
    (and herdrel-vt--conn
         herdrel-vt--channel
         (not herdrel-vt--observe-p)
         (integerp cols) (> cols 0)
         (integerp rows) (> rows 0)
         (let ((leader (herdrel-vt-pick-leader-window buffer)))
           (and leader
                (progn
                  (setq herdrel-vt--leader-window leader)
                  (or (null window) (eq window leader)))))
         (not (and (herdrel-vt--rows-only-main-screen-p cols)
                   (or (eq herdrel-vt-main-screen-rows-resize 'ignore)
                       (and (eq herdrel-vt-main-screen-rows-resize 'grow-only)
                            (<= rows (cdr herdrel-vt--last-sent-size)))
                       (active-minibuffer-window)))))))

(defun herdrel-vt--flush-debounced-resize (buffer)
  "Send queued resize or passive FACTS.size for BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq herdrel-vt--resize-timer nil)
      (when-let* ((sz herdrel-vt--pending-resize)
                  (cols (car sz))
                  (rows (cdr sz)))
        (setq herdrel-vt--pending-resize nil)
        (when-let* ((tr (and (> cols 0) (> rows 0)
                             (not (equal sz herdrel-vt--last-sent-size))
                             (herdrel-vt--active-transport))))
          (setq herdrel-vt--last-sent-size sz)
          (if (and herdrel-vt--size-control-p (not herdrel-vt--leads-p))
              (herdrel-vt-send-facts buffer cols rows t)
            (herdrel-transport-send-resize tr herdrel-vt--channel cols rows)
            (unless herdrel-vt--size-control-p
              (herdrel-vt--apply-local-size rows cols))))))))

(defun herdrel-vt-request-resize (buffer window cols rows &optional immediate)
  "Schedule (or send if IMMEDIATE) a COLS x ROWS resize for BUFFER from WINDOW."
  (with-current-buffer buffer
    (if (equal (cons cols rows) herdrel-vt--last-sent-size)
        (progn
          (herdrel-vt--cancel-timer herdrel-vt--resize-timer)
          (setq herdrel-vt--pending-resize nil))
      (when (herdrel-vt-should-request-resize-p buffer window cols rows)
        (let ((delay (cond
                      (immediate 0)
                      ((and (herdrel-vt--rows-only-main-screen-p cols)
                            (numberp herdrel-vt-main-screen-rows-resize)
                            (> herdrel-vt-main-screen-rows-resize 0))
                       (max herdrel-vt-resize-debounce herdrel-vt-main-screen-rows-resize))
                      (t herdrel-vt-resize-debounce))))
          (setq herdrel-vt--pending-resize (cons cols rows))
          (herdrel-vt--cancel-timer herdrel-vt--resize-timer)
          (if (<= delay 0)
              (herdrel-vt--flush-debounced-resize buffer)
            (setq herdrel-vt--resize-timer
                  (run-with-timer delay nil #'herdrel-vt--flush-debounced-resize buffer))))))))

;;;###autoload
(defun herdrel-vt-claim-size (&optional buffer)
  "Explicitly claim size control for BUFFER's current leader window."
  (interactive)
  (let ((buf (or buffer (current-buffer))))
    (with-current-buffer buf
      (when-let* ((tr (herdrel-vt--active-transport))
                  (win (herdrel-vt-pick-leader-window buf))
                  (sz (herdrel-vt-window-grid-size win)))
        (setq herdrel-vt--passive-focus-pending nil
              herdrel-vt--leader-window win
              herdrel-vt--last-sent-size sz)
        (herdrel-transport-send-resize tr herdrel-vt--channel (car sz) (cdr sz))
        (unless herdrel-vt--size-control-p
          (herdrel-vt--apply-local-size (cdr sz) (car sz)))))))

;;; Ghostel bridged terminal callbacks

(defun herdrel-vt--accepts-args-p (function count)
  "Return non-nil if FUNCTION is defined and accepts COUNT arguments."
  ;; An around advice can expose a wider signature than the wrapped function.
  (and (fboundp function)
       (pcase-let ((`(,minimum . ,maximum) (func-arity function)))
         (and (<= minimum count)
              (or (eq maximum 'many)
                  (and (integerp maximum) (<= count maximum)))))))

(defun herdrel-vt-ghostel-compatible-p ()
  "Return non-nil if the loaded Ghostel provides the required bridge."
  ;; MELPA uses date-based versions even for builds with the positional API.
  (and (fboundp 'ghostel-end-terminal)
       (fboundp 'ghostel-ensure-module)
       ;; One target and four keyword/value pairs, then one size cons.
       (herdrel-vt--accepts-args-p #'ghostel-make-terminal 9)
       (herdrel-vt--accepts-args-p #'ghostel-set-size 1)))

(defun herdrel-vt-ensure-ghostel ()
  "Check the Ghostel bridge before creating or attaching a Core terminal."
  (unless (herdrel-vt-ghostel-compatible-p)
    (user-error (concat "Herdrel requires Ghostel 0.65.0+ with the keyword bridge.  "
                        "Upgrade Ghostel and restart Emacs")))
  (ghostel-ensure-module))

(defvar herdrel-vt--reply-buffer nil
  "Buffer currently processing Core output or a resize, if any.")

(defun herdrel-vt-paste-ready-p (buffer conn)
  "Return non-nil if BUFFER accepts user input on CONN."
  (and (buffer-live-p buffer)
       (with-current-buffer buffer
         (and (eq herdrel-vt--conn conn)
              (bound-and-true-p ghostel--term)
              (fboundp 'ghostel--terminal-input-mode-p)
              (herdrel-vt--active-transport)
              (ghostel--terminal-input-mode-p)))))

(defun herdrel-vt--bracketed-p ()
  "Return non-nil when Ghostel has enabled bracketed paste."
  (and (bound-and-true-p ghostel--term) (fboundp 'ghostel--mode-enabled)
       (ghostel--mode-enabled ghostel--term 2004)))

(defun herdrel-vt-bracketed-paste-p (buffer)
  "Return non-nil if BUFFER has enabled bracketed paste after pending output."
  (herdrel-vt--flush-queue buffer)
  (and (buffer-live-p buffer)
       (with-current-buffer buffer (herdrel-vt--bracketed-p))))

(defun herdrel-vt-check-paste-text (text)
  "Reject control characters in TEXT except tabs and line feeds."
  ;; Match C1 as both Unicode characters and raw bytes.
  (when (string-match-p "[\0-\x08\x0b-\x1f\x7f-\u009f\x80-\x9f]" text)
    (user-error "Cannot paste control characters")))

(defun herdrel-vt-paste (buffer conn text)
  "Paste TEXT into writable BUFFER on CONN without adding a return."
  (herdrel-vt-check-paste-text text)
  (herdrel-vt--flush-queue buffer)
  (unless (herdrel-vt-paste-ready-p buffer conn)
    (user-error "Attach a writable terminal before pasting"))
  (with-current-buffer buffer
    (when (and (string-match-p "[\n\t]" text)
               (not (herdrel-vt--bracketed-p)))
      (user-error "Cannot safely paste this text here, use Compose"))
    (let ((herdrel-vt--reply-buffer nil))
      (ghostel-paste-string text))))

(defun herdrel-vt--send (bytes)
  "Route BYTES from Ghostel according to the source of the callback.
Only synchronous replies for this buffer are automatic input.  A nested
callback in another terminal must still deliver normal user input."
  (when (> (string-bytes bytes) 0)
    (when-let* ((tr (herdrel-vt--active-transport)))
      (if (eq herdrel-vt--reply-buffer (current-buffer))
          ;; With size control, Core already sends mode-2048 reports.
          (unless (and herdrel-vt--size-control-p
                       (string-prefix-p "\e[48;" bytes)
                       (string-suffix-p "t" bytes))
            (funcall (if herdrel-vt--automatic-input-p
                         #'herdrel-transport-send-automatic-input
                       #'herdrel-transport-send-data)
                     tr herdrel-vt--channel bytes))
        (setq herdrel-vt--passive-focus-pending nil
              herdrel-vt--last-user-input-time (float-time))
        (herdrel-vt--restore-stream-cursor (current-buffer) t)
        (herdrel-transport-send-data tr herdrel-vt--channel bytes)))))

(defun herdrel-vt--resize (_size)
  "Report the leader window's grid instead of Ghostel's aggregate size."
  (when-let* ((leader (herdrel-vt-pick-leader-window (current-buffer)))
              (sz (herdrel-vt-window-grid-size leader)))
    (herdrel-vt-request-resize (current-buffer) leader (car sz) (cdr sz))))

(defun herdrel-vt--make-terminal (target rows cols &optional observe)
  "Initialize TARGET at ROWS by COLS, with no input callbacks for OBSERVE."
  (let ((buf (ghostel-make-terminal
              target :size (cons cols rows)
              :send (unless observe #'herdrel-vt--send)
              :resize (unless observe #'herdrel-vt--resize)
              :send-files (unless observe #'herdrel--handle-dropped-files))))
    (with-current-buffer buf
      (add-hook 'ghostel-readonly-enter-hook #'herdrel-vt--on-readonly-enter nil t)
      (add-hook 'ghostel-readonly-change-hook #'herdrel-vt--on-readonly-exit nil t))
    buf))

(defun herdrel-vt--apply-local-size (rows cols)
  "Apply ROWS by COLS locally and handle any synchronous terminal replies."
  (when (and ghostel--term (> rows 0) (> cols 0))
    (let ((herdrel-vt--reply-buffer (current-buffer)))
      (ghostel-set-size (cons cols rows)))))

(defun herdrel-vt--sync-evil-cursor ()
  "Sync `cursor-type' for Evil emacs-state without overriding terminal hiding."
  (cond
   (herdrel-vt--streaming-cursor-hidden (setq cursor-type nil))
   ((and (fboundp 'ghostel--terminal-input-mode-p)
         (ghostel--terminal-input-mode-p))
    (if ghostel-ignore-cursor-change
        (setq cursor-type (or herdrel-vt--saved-cursor-type
                              (default-value 'cursor-type)))
      (when (fboundp 'ghostel--apply-cursor-style)
        (ghostel--apply-cursor-style))))
   (t (setq cursor-type (default-value 'cursor-type)))))

(defun herdrel-vt--install-evil-cursor-guard ()
  "Prevent `evil-refresh-cursor' from overriding hidden/streaming VT cursors."
  (when (boundp 'evil-local-mode)
    (setq-local evil-default-cursor #'ignore
                evil-emacs-state-cursor #'herdrel-vt--sync-evil-cursor)))

(defun herdrel-vt--restore-stream-cursor (buffer &optional apply-style)
  "Restore cursor visibility in BUFFER after streaming suppression ends.
When BUFFER is in a terminal input mode, restores the saved `cursor-type'
if `ghostel-ignore-cursor-change' is non-nil; otherwise, when APPLY-STYLE
is non-nil, reapplies `ghostel--apply-cursor-style'."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (herdrel-vt--cancel-timer herdrel-vt--cursor-restore-timer)
      (when herdrel-vt--streaming-cursor-hidden
        (setq herdrel-vt--streaming-cursor-hidden nil
              ghostel-ignore-cursor-change herdrel-vt--saved-ignore-cursor-change)
        (when (and (fboundp 'ghostel--terminal-input-mode-p)
                   (ghostel--terminal-input-mode-p))
          (cond
           (ghostel-ignore-cursor-change
            (setq cursor-type herdrel-vt--saved-cursor-type))
           ((and apply-style (fboundp 'ghostel--apply-cursor-style))
            (ghostel--apply-cursor-style))))))))

(defun herdrel-vt--hide-cursor-for-stream (buffer)
  "Temporarily hide the Emacs cursor in BUFFER during non-interactive streaming."
  (when (and (numberp herdrel-vt-hide-cursor-while-streaming)
             (> herdrel-vt-hide-cursor-while-streaming 0)
             (buffer-live-p buffer))
    (with-current-buffer buffer
      (when (and (not herdrel-vt--observe-p)
                 (fboundp 'ghostel--terminal-input-mode-p)
                 (ghostel--terminal-input-mode-p)
                 (or (null herdrel-vt--last-user-input-time)
                     (> (- (float-time) herdrel-vt--last-user-input-time) 0.15)))
        (herdrel-vt--install-evil-cursor-guard)
        (unless herdrel-vt--streaming-cursor-hidden
          (setq herdrel-vt--saved-ignore-cursor-change ghostel-ignore-cursor-change
                herdrel-vt--saved-cursor-type cursor-type
                herdrel-vt--streaming-cursor-hidden t)
          (setq-local ghostel-ignore-cursor-change t)
          (when (fboundp 'ghostel--cursor-blink-stop) (ghostel--cursor-blink-stop))
          (setq cursor-type nil))
        (herdrel-vt--cancel-timer herdrel-vt--cursor-restore-timer)
        (setq herdrel-vt--cursor-restore-timer
              (run-with-timer herdrel-vt-hide-cursor-while-streaming nil
                              #'herdrel-vt--restore-stream-cursor buffer t))))))

(defun herdrel-vt--on-readonly-enter ()
  "Clear streaming cursor suppression and set up read-only navigation."
  (herdrel-vt--restore-stream-cursor (current-buffer) nil)
  (when (fboundp 'herdrel-vt--setup-readonly-navigation)
    (herdrel-vt--setup-readonly-navigation)))

(defun herdrel-vt--on-readonly-exit ()
  "Tear down read-only navigation and reapply cursor style on input mode."
  (when (fboundp 'herdrel-vt--teardown-readonly-navigation)
    (herdrel-vt--teardown-readonly-navigation))
  (when (and (not buffer-read-only)
             (not herdrel-vt--streaming-cursor-hidden)
             (fboundp 'ghostel--terminal-input-mode-p)
             (ghostel--terminal-input-mode-p))
    (if ghostel-ignore-cursor-change
        (when (null cursor-type)
          (setq cursor-type (or herdrel-vt--saved-cursor-type
                                (default-value 'cursor-type))))
      (when (fboundp 'ghostel--apply-cursor-style)
        (ghostel--apply-cursor-style)))))

;;; FIFO Rx Queue, Chunked Drain & Batched CREDIT

(defun herdrel-vt--enqueue (buffer item &optional data-bytes)
  "Append ITEM to BUFFER's FIFO receive queue and schedule chunked drain."
  (with-current-buffer buffer
    (let ((cell (list item)))
      (if herdrel-vt--rx-tail
          (setcdr herdrel-vt--rx-tail cell)
        (setq herdrel-vt--rx-queue cell))
      (setq herdrel-vt--rx-tail cell)
      (when data-bytes
        (setq herdrel-vt--rx-bytes (+ herdrel-vt--rx-bytes data-bytes)))
      (unless herdrel-vt--drain-timer
        (setq herdrel-vt--drain-timer
              (run-at-time 0 nil #'herdrel-vt--drain-step buffer))))))

(defun herdrel-vt--pop-queue ()
  "Pop and return the head item from the current buffer's FIFO queue."
  (let ((item (car herdrel-vt--rx-queue)))
    (setq herdrel-vt--rx-queue (cdr herdrel-vt--rx-queue))
    (unless herdrel-vt--rx-queue
      (setq herdrel-vt--rx-tail nil))
    item))

(defun herdrel-vt--push-front (item)
  "Push remainder ITEM back onto the head of the current buffer's FIFO queue."
  (setq herdrel-vt--rx-queue (cons item herdrel-vt--rx-queue))
  (unless herdrel-vt--rx-tail
    (setq herdrel-vt--rx-tail herdrel-vt--rx-queue)))

(defun herdrel-vt--return-credit (nbytes &optional flush)
  "Account NBYTES consumed by VT and send batched CREDIT when due or on FLUSH."
  (when (> nbytes 0)
    (setq herdrel-vt--uncredited-bytes (+ herdrel-vt--uncredited-bytes nbytes)))
  (when (and (> herdrel-vt--uncredited-bytes 0)
             (or flush (>= herdrel-vt--uncredited-bytes herdrel-vt-credit-batch)))
    (when-let* ((tr (herdrel-vt--active-transport t)))
      (let ((amount herdrel-vt--uncredited-bytes))
        (setq herdrel-vt--uncredited-bytes 0)
        (herdrel-transport-send-credit tr herdrel-vt--channel amount)))))

(defun herdrel-vt--feed-vt-chunk (chunk)
  "Feed raw unibyte CHUNK into `ghostel' with automatic-reply separation.
Suppresses the Emacs cursor during active output bursts and, when entering
alt-screen (e.g. `vim', `less', `htop'), immediately syncs the leader
window's exact rows and cols so fullscreen TUIs never clip."
  (herdrel-vt--hide-cursor-for-stream (current-buffer))
  (let ((herdrel-vt--reply-buffer (current-buffer)))
    (ghostel-write-output chunk herdrel-vt--observe-p))
  (let ((alt (and (ghostel-alt-screen-p) t)))
    (when (and alt (not herdrel-vt--last-alt-screen-p))
      (setq herdrel-vt--last-alt-screen-p t)
      (when-let* ((leader (herdrel-vt-pick-leader-window (current-buffer)))
                  (sz (herdrel-vt-window-grid-size leader)))
        (herdrel-vt-request-resize (current-buffer) leader (car sz) (cdr sz) t)))
    (setq herdrel-vt--last-alt-screen-p alt)))

(defun herdrel-vt--drain-step (buffer)
  "Drain up to `herdrel-vt-chunk-budget' bytes from BUFFER's FIFO queue.
Preserves strict order of `SIZE_CONTROL' / observer `RESIZE' relative to
`DATA', yields back to Emacs when budget is exhausted, and returns CREDIT."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq herdrel-vt--drain-timer nil)
      (let ((budget (max 1 herdrel-vt-chunk-budget))
            (consumed 0)
            (stop nil))
        (while (and herdrel-vt--rx-queue (not stop))
          (pcase-let* ((`(,item-id ,tag ,val) (herdrel-vt--pop-queue)))
            (if (eql item-id herdrel-vt--attach-id)
                (pcase tag
                  (:data
                   (let* ((len (string-bytes val))
                          (take (min len budget))
                          (chunk (if (<= len budget) val (substring val 0 take))))
                     (when (> len budget)
                       (herdrel-vt--push-front (list item-id :data (substring val take)))
                       (setq stop t))
                     (setq herdrel-vt--rx-bytes (max 0 (- herdrel-vt--rx-bytes take))
                           budget (- budget take)
                           consumed (+ consumed take))
                     (herdrel-vt--feed-vt-chunk chunk)))
                  (:size-control
                   (let ((cols (plist-get val :cols))
                         (rows (plist-get val :rows))
                         (leads (plist-get val :leads)))
                     (setq herdrel-vt--leads-p leads
                           herdrel-vt--last-sent-size (cons cols rows))
                     (herdrel-vt--apply-local-size rows cols)
                     (run-hook-with-args 'herdrel-vt-size-control-hook buffer cols rows leads)))
                  (:resize
                   (herdrel-vt--apply-local-size (cdr val) (car val)))
                  ((or :close :lost)
                   (let ((cb (if (eq tag :close) herdrel-vt--on-close-fn herdrel-vt--on-lost-fn))
                         (hook (if (eq tag :close) 'herdrel-vt-close-hook 'herdrel-vt-lost-hook)))
                     (setq herdrel-vt--channel nil
                           herdrel-vt--attach-id nil)
                     (when ghostel--term (ghostel-end-terminal))
                     (when (functionp cb)
                       (funcall cb buffer val))
                     (run-hook-with-args hook buffer val))))
              (when (eq tag :data)
                (setq herdrel-vt--rx-bytes
                      (max 0 (- herdrel-vt--rx-bytes (string-bytes val))))))))
        (herdrel-vt--return-credit consumed (null herdrel-vt--rx-queue))
        (when herdrel-vt--rx-queue
          (setq herdrel-vt--drain-timer
                (run-at-time 0 nil #'herdrel-vt--drain-step buffer)))))))

(defun herdrel-vt--flush-queue (buffer)
  "Synchronously drain the queue in BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (herdrel-vt--cancel-timer herdrel-vt--drain-timer)
      (while herdrel-vt--rx-queue
        (herdrel-vt--drain-step buffer)
        (herdrel-vt--cancel-timer herdrel-vt--drain-timer)))))

;;; Focus & foreground CWD synchronization

(defun herdrel-vt-buffer-focused-p (buffer)
  "Return non-nil if BUFFER is shown in the selected window of a focused frame."
  (when (buffer-live-p buffer)
    (let* ((win (selected-window))
           (fr (and (window-live-p win) (window-frame win))))
      (and (eq (window-buffer win) buffer) fr (not (eq (frame-focus-state fr) nil))))))

(defun herdrel-vt-sync-focus (&optional buffer)
  "Synchronize Emacs foreground focus state to Core FOCUS (kind 4) for BUFFER."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when-let* ((tr (herdrel-vt--active-transport)))
          (let ((focused (and (herdrel-vt-buffer-focused-p buf) t)))
            (when (and focused (eq (window-buffer (selected-window)) buf))
              (setq herdrel-vt--leader-window (selected-window)))
            (if herdrel-vt--passive-focus-pending
                (setq herdrel-vt--focus-state focused
                      herdrel-vt--passive-focus-pending nil)
              (unless (eq focused herdrel-vt--focus-state)
                (setq herdrel-vt--focus-state focused)
                (herdrel-transport-send-focus tr herdrel-vt--channel focused)))))))))

(defun herdrel-vt--map-attached-buffers (fn)
  "Call FN on every live buffer with an active `herdrel-vt--channel'."
  (dolist (buf (buffer-list))
    (when (and (buffer-live-p buf) (buffer-local-value 'herdrel-vt--channel buf))
      (funcall fn buf))))

(defun herdrel-vt--sync-all-focus (&rest _)
  "Update Core FOCUS state across all live `herdrel-vt' buffers."
  (herdrel-vt--map-attached-buffers #'herdrel-vt-sync-focus))

(defun herdrel-vt--on-theme-change (&rest _)
  "Sync display FACTS and re-apply contrast across live `herdrel-vt' buffers."
  (herdrel-vt--map-attached-buffers
   (lambda (buf)
     (with-current-buffer buf
       (setq herdrel-vt--contrast-tick nil
             herdrel-vt--contrast-covered nil
             herdrel-vt--contrast-key nil))
     (run-at-time 0 nil #'herdrel-vt--apply-contrast buf)
     (unless (buffer-local-value 'herdrel-vt--observe-p buf)
       (herdrel-vt-send-facts buf)))))

(defun herdrel-vt--sanitize-name-part (str &optional max-len)
  "Clean STR for safe inclusion in an Emacs buffer name (max MAX-LEN chars)."
  (when (stringp str)
    (let* ((limit (or max-len 24))
           (clean (string-trim
                   (replace-regexp-in-string "[[:cntrl:] \t\n\r]+" " " str))))
      (unless (string-empty-p clean)
        (if (> (length clean) limit)
            (concat (substring clean 0 (1- limit)) "…")
          clean)))))

(defun herdrel-vt--default-buffer-name (address rec)
  "Format a buffer name for ADDRESS using the configured fields of REC."
  (let (parts)
    (when rec
      (dolist (field herdrel-vt-buffer-name-fields)
        (when-let* ((raw (herdrel-terminal-field rec field))
                    (text (if (eq field 'address) address
                            (herdrel-vt--sanitize-name-part raw))))
          (unless (and (memq field '(program agent name))
                       (or (and (equal text address)
                                (memq 'address herdrel-vt-buffer-name-fields))
                           (and (memq field '(program agent))
                                (memq 'name herdrel-vt-buffer-name-fields)
                                (equal (downcase text)
                                       (downcase (or (herdrel-terminal-field rec 'name) ""))))))
            (push text parts)))))
    (format herdrel-vt-buffer-name-format
            (cond
             ((null parts) address)
             ((and (cdr parts) (equal (car parts) address))
              (format "%s (%s)" (string-join (nreverse (cdr parts)) " · ") address))
             (t (string-join (nreverse parts) " · "))))))

(defun herdrel-vt-format-buffer-name (address &optional record)
  "Return the custom or default terminal buffer name for ADDRESS and RECORD."
  (let ((rec (and record (cons :address (cons address record))))
        (fn herdrel-vt-buffer-name-function))
    (or (when fn
          (condition-case err
              (let ((herdrel-vt-buffer-name-function nil))
                (herdrel--nonempty (funcall fn address rec)))
            (error
             (message "Herdrel buffer name function failed: %s" (error-message-string err))
             nil)))
        (herdrel-vt--default-buffer-name address rec))))

(defun herdrel-vt-sync-buffer-name (buffer record)
  "Update BUFFER's name from Core terminal RECORD unless manually renamed."
  (when (and (buffer-live-p buffer) record)
    (with-current-buffer buffer
      (when (and herdrel-vt--address
                 (or (null herdrel-vt--managed-buffer-name)
                     (equal (buffer-name buffer) herdrel-vt--managed-buffer-name)))
        (let* ((label (herdrel-vt-format-buffer-name herdrel-vt--address record))
               (desired (generate-new-buffer-name label (buffer-name buffer))))
          (unless (equal (buffer-name buffer) desired)
            (rename-buffer desired))
          (setq herdrel-vt--managed-buffer-name (buffer-name buffer)))))))

(defun herdrel-vt-sync-osc52 (buffer record)
  "Sync buffer-local `ghostel-enable-osc52' in BUFFER from RECORD.
Does nothing when `herdrel-vt-osc52-agents' is nil."
  (when (and herdrel-vt-osc52-agents (buffer-live-p buffer) record)
    (let* ((status (plist-get record :status))
           (fg (plist-get record :foreground))
           (cands (delq nil (list (and (listp status) (plist-get status :app))
                                  (plist-get record :template)
                                  (and (listp fg) (plist-get fg :name)))))
           (allowed (seq-some
                     (lambda (name)
                       (and (stringp name)
                            (seq-some (lambda (a)
                                        (and (stringp a)
                                             (equal (downcase name) (downcase a))))
                                      herdrel-vt-osc52-agents)))
                     cands)))
      (with-current-buffer buffer
        (setq-local ghostel-enable-osc52 (and allowed t))))))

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

(defun herdrel-vt-sync-cwd (buffer cwd &optional remote-machine)
  "Update BUFFER's `default-directory' from Core CWD.
Uses CWD directly for local terminals, or its TRAMP mapping when
REMOTE-MACHINE is listed in `herdrel-machine-tramp-alist'."
  (when (and (buffer-live-p buffer) (stringp cwd) (not (string-empty-p cwd)))
    (when-let* ((dir (if remote-machine
                         (when-let* ((td (herdrel-tramp-path remote-machine cwd)))
                           (file-name-as-directory td))
                       (let ((d (file-name-as-directory cwd)))
                         (and (file-directory-p d) d)))))
      (with-current-buffer buffer
        (setq-local default-directory dir
                    list-buffers-directory (if remote-machine dir (expand-file-name dir)))))))

;;; Stream binding, Attach & Detach

(defun herdrel-vt--stream-handler (buffer attach-id kind payload)
  "Receive a framed message (KIND PAYLOAD) for BUFFER / ATTACH-ID."
  (when (and (buffer-live-p buffer)
             (eql attach-id (buffer-local-value 'herdrel-vt--attach-id buffer)))
    (pcase kind
      ((pred (eql herdrel-frame-data))
       (herdrel-vt--enqueue buffer (list attach-id :data payload) (string-bytes payload)))
      ((pred (eql herdrel-frame-size-control))
       (when-let* ((sc (herdrel-transport-decode-size-control payload)))
         (herdrel-vt--enqueue buffer (list attach-id :size-control sc))))
      ((pred (eql herdrel-frame-resize))
       (when-let* ((sz (herdrel-transport-decode-resize payload)))
         (herdrel-vt--enqueue buffer (list attach-id :resize sz))))
      ((pred (eql herdrel-frame-close))
       (let ((reason (when (> (string-bytes payload) 0)
                       (let ((str (decode-coding-string payload 'utf-8)))
                         (condition-case nil
                             (json-parse-string str :object-type 'plist
                                                :null-object nil :false-object :json-false)
                           (error (list :raw str)))))))
         (herdrel-vt--enqueue buffer (list attach-id :close reason))))
      (:lost
       (herdrel-vt--enqueue buffer (list attach-id :lost payload))))))

;;;###autoload
(defun herdrel-vt-detach (&optional buffer)
  "Detach BUFFER from its Core attach stream without ending the Core program."
  (interactive)
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (herdrel-vt--cancel-timer herdrel-vt--drain-timer)
        (herdrel-vt--cancel-timer herdrel-vt--resize-timer)
        (herdrel-vt--restore-stream-cursor buf nil)
        (setq herdrel-vt--attach-id nil
              herdrel-vt--reattach-on-close nil
              herdrel-vt--passive-focus-pending nil
              herdrel-vt--rx-queue nil
              herdrel-vt--rx-tail nil
              herdrel-vt--rx-bytes 0
              herdrel-vt--uncredited-bytes 0)
        (when-let* ((ch herdrel-vt--channel) (conn herdrel-vt--conn))
          (setq herdrel-vt--channel nil)
          (herdrel-transport-send-close (herdrel-rpc--transport conn) ch)
          (when ghostel--term (ghostel-end-terminal)))))))

(defun herdrel-vt--on-kill-buffer ()
  "Detach cleanly when a `herdrel-vt' buffer is killed."
  (herdrel-vt-detach (current-buffer)))

(cl-defun herdrel-vt--configure-buffer (buffer conn address channel
                                               &key observe resumed automatic-input
                                               size-control resize-notifications
                                               on-close on-lost)
  "Bind BUFFER (initialized with `ghostel-make-terminal') to CONN ADDRESS CHANNEL.
Keywords OBSERVE, RESUMED, AUTOMATIC-INPUT, SIZE-CONTROL, RESIZE-NOTIFICATIONS,
ON-CLOSE, and ON-LOST configure stream capabilities and callbacks."
  (with-current-buffer buffer
    (when herdrel-vt--channel (herdrel-vt-detach buffer))
    (remove-hook 'kill-buffer-query-functions #'ghostel--kill-buffer-query t)
    (add-hook 'kill-buffer-hook #'herdrel-vt--on-kill-buffer nil t)
    (let* ((attach-id (setq herdrel-vt--next-attach-id (1+ herdrel-vt--next-attach-id)))
           (core-id (plist-get (plist-get (and conn (herdrel-rpc-hello-result conn)) :core) :id)))
      (setq-local
       ghostel-detect-password-prompts nil
       ghostel-kill-buffer-on-exit nil
       ghostel-query-before-killing nil
       herdrel-vt--conn conn
       herdrel-vt--core-id core-id
       herdrel-vt--address address
       herdrel-vt--channel channel
       herdrel-vt--attach-id attach-id
       herdrel-vt--observe-p (and observe t)
       herdrel-vt--automatic-input-p (and automatic-input t)
       herdrel-vt--size-control-p (and size-control t)
       herdrel-vt--resize-notifications-p (and resize-notifications t)
       herdrel-vt--leads-p nil
       herdrel-vt--leader-window (herdrel-vt-pick-leader-window buffer)
       herdrel-vt--last-sent-size (ghostel-terminal-size)
       herdrel-vt--last-facts nil
       herdrel-vt--focus-state nil
       herdrel-vt--passive-focus-pending (and resumed (not observe) t)
       herdrel-vt--rx-queue nil
       herdrel-vt--rx-tail nil
       herdrel-vt--rx-bytes 0
       herdrel-vt--uncredited-bytes 0
       herdrel-vt--reattach-on-close nil
       herdrel-vt--on-close-fn on-close
       herdrel-vt--on-lost-fn on-lost
       bookmark-make-record-function #'herdrel-bookmark-make-record
       desktop-save-buffer #'herdrel-desktop-save-buffer
       herdrel-vt--contrast-tick nil
       herdrel-vt--contrast-covered nil
       herdrel-vt--contrast-key nil
       herdrel-vt--last-alt-screen-p nil
       herdrel-vt--streaming-cursor-hidden nil
       herdrel-vt--saved-cursor-type nil
       herdrel-vt--cursor-restore-timer nil
       herdrel-vt--last-user-input-time nil)
      (when observe
        (let ((inhibit-message t)
              (ghostel-readonly-fast-exit nil))
          (ghostel-emacs-mode)))
      (herdrel-vt--install-evil-cursor-guard)
      (dolist (pair '((ghostel-readonly-enter-hook . herdrel-vt--on-readonly-enter)
                      (ghostel-readonly-change-hook . herdrel-vt--on-readonly-exit)
                      (ghostel-inhibit-anchor-functions . herdrel-vt--post-redraw-contrast)
                      (pre-redisplay-functions . herdrel-vt--pre-redisplay-contrast)))
        (add-hook (car pair) (cdr pair) nil t))
      (add-function :after after-focus-change-function #'herdrel-vt--sync-all-focus)
      (dolist (h '(window-selection-change-functions window-buffer-change-functions))
        (add-hook h #'herdrel-vt--sync-all-focus))
      (dolist (h '(enable-theme-functions disable-theme-functions))
        (when (boundp h) (add-hook h #'herdrel-vt--on-theme-change)))
      (herdrel-transport-register-channel
       (herdrel-rpc--transport conn) channel
       (lambda (kind payload) (herdrel-vt--stream-handler buffer attach-id kind payload)))))
  buffer)

(cl-defun herdrel-vt-attach (conn address
                                  &key buffer cols rows observe resumed
                                  (history herdrel-vt-attach-history)
                                  on-close on-lost)
  "Attach to Core terminal ADDRESS over CONN and return its `ghostel' buffer.
Optional BUFFER reuses an existing buffer; COLS and ROWS set initial size;
HISTORY sets requested scrollback; ON-CLOSE/ON-LOST handle stream end.
OBSERVE attaches read-only (requiring `resize_notifications' when advertised);
RESUMED joins passively without claiming size ownership."
  (herdrel-vt-ensure-ghostel)
  (let* ((want-sc (and (not observe) (herdrel-rpc-feature-p conn "size_control")))
         (want-rn (and observe (herdrel-rpc-feature-p conn "resize_notifications")))
         (init-cols (max 1 (or cols 80)))
         (init-rows (max 1 (or rows 24)))
         (facts (unless observe (herdrel-vt-collect-facts (selected-frame))))
         (params (list :terminal address :cols init-cols :rows init-rows :history history)))
    (if observe
        (progn
          (setq params (plist-put params :observe t))
          (when want-rn (setq params (plist-put params :resize_notifications t))))
      (when facts (setq params (plist-put params :display facts)))
      (when want-sc
        (setq params (plist-put params :size_control t))
        (when resumed (setq params (plist-put params :resumed t)))))
    (let* ((result (herdrel-rpc-request conn 'terminal.attach params))
           (ch (plist-get result :channel))
           (got-auto (and (herdrel-rpc-feature-p conn "automatic_input")
                          (eq (plist-get result :automatic_input) t)))
           (got-sc (and want-sc (eq (plist-get result :size_control) t)))
           (got-rn (and want-rn (eq (plist-get result :resize_notifications) t)))
           (term-rec (plist-get result :terminal)))
      (unless (integerp ch)
        (error "Herdrel-vt: terminal.attach returned no channel: %S" result))
      (when (and observe want-rn (not got-rn))
        (herdrel-transport-send-close (herdrel-rpc--transport conn) ch)
        (error "Herdrel-vt: observer path for %s does not support resize_notifications" address))
      (let* ((prev-managed
              ;; Preserve private names on temporary attachments.
              (when (and (buffer-live-p buffer) (not (string-prefix-p " " (buffer-name buffer))))
                (let ((m (buffer-local-value 'herdrel-vt--managed-buffer-name buffer)))
                  (or (null m) (equal (buffer-name buffer) m)))))
             (buf-name (herdrel-vt-format-buffer-name address term-rec))
             (buf (progn
                    (when (buffer-live-p buffer) (herdrel-vt-detach buffer))
                    (herdrel-vt--make-terminal (or buffer (generate-new-buffer-name buf-name))
                                               (or (plist-get term-rec :rows) init-rows)
                                               (or (plist-get term-rec :cols) init-cols)
                                               observe))))
        (herdrel-vt--configure-buffer
         buf conn address ch
         :observe observe :resumed resumed :automatic-input got-auto
         :size-control got-sc :resize-notifications got-rn
         :on-close on-close :on-lost on-lost)
        (with-current-buffer buf
          (if (or (null buffer) prev-managed)
              (herdrel-vt-sync-buffer-name buf term-rec)
            (setq-local herdrel-vt--managed-buffer-name buf-name))
          (herdrel-vt-sync-osc52 buf term-rec))
        (when-let* ((cwd (or (plist-get (plist-get term-rec :foreground) :cwd)
                             (plist-get term-rec :cwd))))
          (herdrel-vt-sync-cwd buf cwd
                               (when (string-match "\\`\\([^/]+\\)/" address)
                                 (match-string 1 address))))
        buf))))

(provide 'herdrel-vt)
;;; herdrel-vt.el ends here
