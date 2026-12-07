;;; herdrel-vt.el --- Ghostel-bridged VT buffer for Herdr Core attach streams -*- lexical-binding: t; -*-

;; Copyright (C) 2026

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
;;   via dynamic vs buffer-local binding of `ghostel-pty-out-function'.
;; - Single leader-window arbitration prevents multi-window resize ping-pong.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ghostel)
(require 'herdrel-color)
(require 'herdrel-transport)
(require 'herdrel-rpc)

(declare-function herdrel-tramp-path "herdrel-extras" (machine path))
(declare-function herdrel-bookmark-make-record "herdrel-extras" ())
(declare-function herdrel-desktop-save-buffer "herdrel-extras" (desktop-dirname))
(declare-function herdrel--handle-dropped-files "herdrel-extras" (files))

(defvar evil-default-cursor)
(defvar evil-emacs-state-cursor)

;;; Customization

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

(defcustom herdrel-vt-buffer-name-format "*herdrel: %s*"
  "Format string for terminal buffer names (`%s' is the terminal label)."
  :type 'string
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

;;; Buffer-local state

(defvar herdrel-vt--next-attach-id 0
  "Monotonic counter identifying each attach stream instance.")

(defvar-local herdrel-vt--contrast-tick nil
  "Last `buffer-modified-tick' processed by `herdrel-vt--apply-contrast'.")
(defvar-local herdrel-vt--contrast-scroll-timer nil
  "Debounced timer enforcing contrast when scrolling into deep scrollback.")
(defvar-local herdrel-vt--last-alt-screen-p nil
  "Last observed `ghostel--alt-screen-p' state for alt-screen entry sync.")
(defvar-local herdrel-vt--streaming-cursor-hidden nil
  "Non-nil while the Emacs cursor is suppressed during streaming output.")
(defvar-local herdrel-vt--saved-ignore-cursor-change nil
  "Saved value of `ghostel-ignore-cursor-change' before streaming suppression.")
(defvar-local herdrel-vt--cursor-restore-timer nil
  "Idle timer restoring the cursor after streaming output settles.")
(defvar-local herdrel-vt--last-user-input-time nil
  "Float timestamp of the last user input sent to Core in this buffer.")

(defvar-local herdrel-vt--conn nil "Active `herdrel-rpc-connection'.")
(defvar-local herdrel-vt--core-id nil "Core instance ID (`hello.core.id') owning this buffer.")
(defvar-local herdrel-vt--address nil "Core terminal address (e.g. \"t1\" or \"box/t7\").")
(defvar-local herdrel-vt--channel nil "Active attach stream channel u32, or nil if detached.")
(defvar-local herdrel-vt--attach-id nil "Monotonic integer ID of the active attach stream.")
(defvar-local herdrel-vt--observe-p nil "Non-nil when attached in read-only observe mode.")
(defvar-local herdrel-vt--automatic-input-p nil "Non-nil when path negotiated `automatic_input'.")
(defvar-local herdrel-vt--size-control-p nil "Non-nil when path negotiated `size_control'.")
(defvar-local herdrel-vt--resize-notifications-p nil "Non-nil when observer negotiated `resize_notifications'.")
(defvar-local herdrel-vt--leads-p nil "Non-nil when Core reports this viewer leads size control.")
(defvar-local herdrel-vt--leader-window nil "Single Emacs window currently owning size requests.")
(defvar-local herdrel-vt--last-sent-size nil "Last (COLS . ROWS) sent via RESIZE or FACTS.size.")
(defvar-local herdrel-vt--last-facts nil "Last FACTS plist sent to Core.")
(defvar-local herdrel-vt--focus-state nil "Last FOCUS boolean sent to Core.")
(defvar-local herdrel-vt--passive-focus-pending nil
  "Non-nil after a `:resumed t' attach until initial focus is recorded passively.")
(defvar-local herdrel-vt--managed-buffer-name nil
  "Last auto-generated buffer name so manual `rename-buffer' is preserved.")

;; Backpressure FIFO queue & timers
(defvar-local herdrel-vt--rx-queue nil "FIFO queue of stream items awaiting VT consumption.")
(defvar-local herdrel-vt--rx-tail nil "Last cons cell of `herdrel-vt--rx-queue' for O(1) append.")
(defvar-local herdrel-vt--rx-bytes 0 "Total queued DATA bytes awaiting VT consumption.")
(defvar-local herdrel-vt--drain-timer nil "0-second yield timer draining `herdrel-vt--rx-queue'.")
(defvar-local herdrel-vt--uncredited-bytes 0 "Consumed DATA bytes pending CREDIT return.")
(defvar-local herdrel-vt--resize-timer nil "Debounce timer for outbound RESIZE / FACTS.size.")
(defvar-local herdrel-vt--pending-resize nil "Debounced (COLS . ROWS) awaiting send.")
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

(defun herdrel-vt--default-colors (&optional frame)
  "Return (FG-HEX . BG-HEX) for `ghostel-default' on FRAME."
  (let* ((fr (or frame (selected-frame)))
         (bg-mode (and (frame-live-p fr) (frame-parameter fr 'background-mode)))
         (fg (or (herdrel-color-to-hex
                  (face-attribute 'ghostel-default :foreground fr 'default) fr)
                 (pcase bg-mode
                   ('light "#000000")
                   ('dark "#ffffff"))))
         (bg (or (herdrel-color-to-hex
                  (face-attribute 'ghostel-default :background fr 'default) fr)
                 (pcase bg-mode
                   ('light "#ffffff")
                   ('dark "#000000")))))
    (cons fg bg)))

(defconst herdrel-vt--contrast-tail-chars 16384
  "Trailing character span scanned pre-redisplay when no dirty region exists.")

(defun herdrel-vt--apply-contrast (buffer &optional start end)
  "Enforce `herdrel-vt-minimum-contrast' across face runs in BUFFER.
Optional START and END restrict the region; when omitted, prefers
`ghostel--repainted-region' on incremental redraws and falls back to the
trailing viewport span up to `point-max' without forcing a nested redisplay."
  (when (and (numberp herdrel-vt-minimum-contrast)
             (> herdrel-vt-minimum-contrast 1.0)
             (buffer-live-p buffer))
    (with-current-buffer buffer
      (let ((tick (buffer-modified-tick)))
        ;; Skip redundant scans when buffer is unchanged; explicit scrollback
        ;; passes (with START supplied) always process their requested span.
        (unless (and (null start) (eql tick herdrel-vt--contrast-tick))
          (let* ((win (get-buffer-window buffer t))
                 (fr (if (window-live-p win) (window-frame win) (selected-frame)))
                 (dirty (and (null start)
                             herdrel-vt--contrast-tick
                             (bound-and-true-p ghostel--repainted-region)))
                 (beg (max (point-min)
                           (cond
                            (start start)
                            ((consp dirty) (car dirty))
                            (t (- (point-max) herdrel-vt--contrast-tail-chars)))))
                 (lim (min (point-max)
                           (cond
                            (end end)
                            ((consp dirty) (cdr dirty))
                            (t (point-max)))))
                 (defs (herdrel-vt--default-colors fr)))
            (herdrel-color-apply-region-contrast
             beg lim (car defs) (cdr defs) herdrel-vt-minimum-contrast fr))
          (when (null start)
            (setq herdrel-vt--contrast-tick (buffer-modified-tick))))))))

(defun herdrel-vt--post-redraw-contrast (window _force)
  "Buffer-local `ghostel-inhibit-anchor-functions' hook enforcing contrast.
Adjusts low-contrast foregrounds in WINDOW's buffer up to `point-max'
inside `ghostel''s `inhibit-redisplay' pass (zero double-paint flicker),
and always returns nil so `ghostel' window anchoring proceeds normally."
  (when (window-live-p window)
    (let ((buf (window-buffer window)))
      (when (buffer-live-p buf)
        (herdrel-vt--apply-contrast buf))))
  nil)

(defun herdrel-vt--on-window-scroll (window display-start)
  "Schedule deferred contrast pass when WINDOW scrolls into deep scrollback.
Never calls `(window-end WINDOW t)' or mutates buffer properties during
redisplay, avoiding double-paint flicker.  DISPLAY-START is the new top pos."
  (when (and (numberp herdrel-vt-minimum-contrast)
             (> herdrel-vt-minimum-contrast 1.0)
             (window-live-p window))
    (let ((buf (window-buffer window)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (when (< display-start (- (point-max) herdrel-vt--contrast-tail-chars))
            (when herdrel-vt--contrast-scroll-timer
              (cancel-timer herdrel-vt--contrast-scroll-timer))
            (setq herdrel-vt--contrast-scroll-timer
                  (run-with-timer
                   0.05 nil
                   (lambda (b s)
                     (when (buffer-live-p b)
                       (with-current-buffer b
                         (setq herdrel-vt--contrast-scroll-timer nil))
                       (herdrel-vt--apply-contrast
                        b s (min (with-current-buffer b (point-max))
                                 (+ s herdrel-vt--contrast-tail-chars)))))
                   buf display-start))))))))

(defun herdrel-vt-collect-facts (&optional frame cols rows)
  "Collect Core `Display' FACTS plist from FRAME (defaults to selected frame).
Resolves foreground and background from `ghostel-default' (inheriting
`default'), falling back to FRAME's `background-mode' on TTY frames so
light themes never fall back to Core's dark default.  Omits `:cell' on
non-graphical (TTY) frames.  When COLS and ROWS are positive integers,
includes `:size' for passive grid preference reporting."
  (let* ((fr (or frame (selected-frame)))
         (defs (herdrel-vt--default-colors fr))
         (fg (car defs))
         (bg (cdr defs))
         (cur (herdrel-color-to-hex (face-attribute 'cursor :background fr t) fr))
         (plist nil))
    (when fg (setq plist (plist-put plist :fg fg)))
    (when bg (setq plist (plist-put plist :bg bg)))
    (when cur (setq plist (plist-put plist :cursor cur)))
    (when (and (frame-live-p fr) (display-graphic-p fr))
      (let ((cw (frame-char-width fr))
            (ch (frame-char-height fr)))
        (when (and (integerp cw) (> cw 0) (integerp ch) (> ch 0))
          (setq plist (plist-put plist :cell (vector cw ch))))))
    (when (and (integerp cols) (> cols 0) (integerp rows) (> rows 0))
      (setq plist (plist-put plist :size (list :cols cols :rows rows))))
    (or plist (herdrel-rpc-empty-object))))

(defun herdrel-vt-send-facts (&optional buffer cols rows force)
  "Send updated FACTS for BUFFER if changed (or FORCE is non-nil).
Optional COLS and ROWS report passive size preference.  Observers never
send FACTS."
  (with-current-buffer (or buffer (current-buffer))
    (when (and herdrel-vt--conn herdrel-vt--channel (not herdrel-vt--observe-p))
      (let* ((win (herdrel-vt-pick-leader-window (current-buffer)))
             (fr (if (window-live-p win) (window-frame win) (selected-frame)))
             (facts (herdrel-vt-collect-facts fr cols rows))
             (tr (herdrel-rpc--transport herdrel-vt--conn)))
        (when (and (herdrel-transport-live-p tr)
                   (or force (not (equal facts herdrel-vt--last-facts))))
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
       (not (and ghostel--term (ghostel--alt-screen-p ghostel--term)))))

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
        (when (and herdrel-vt--conn herdrel-vt--channel
                   (not herdrel-vt--observe-p)
                   (> cols 0) (> rows 0)
                   (not (equal sz herdrel-vt--last-sent-size)))
          (let ((tr (herdrel-rpc--transport herdrel-vt--conn)))
            (when (herdrel-transport-live-p tr)
              (setq herdrel-vt--last-sent-size sz)
              (if (and herdrel-vt--size-control-p (not herdrel-vt--leads-p))
                  ;; Passive preference update without stealing size control.
                  (herdrel-vt-send-facts buffer cols rows t)
                (herdrel-transport-send-resize tr herdrel-vt--channel cols rows)
                ;; Without SIZE_CONTROL, apply local VT grid immediately.
                (unless herdrel-vt--size-control-p
                  (herdrel-vt--apply-local-size rows cols))))))))))

(defun herdrel-vt-request-resize (buffer window cols rows &optional immediate)
  "Schedule (or send if IMMEDIATE) a COLS x ROWS resize for BUFFER from WINDOW."
  (with-current-buffer buffer
    (if (equal (cons cols rows) herdrel-vt--last-sent-size)
        ;; Window returned to the already-applied size: cancel any pending timer.
        (when herdrel-vt--resize-timer
          (cancel-timer herdrel-vt--resize-timer)
          (setq herdrel-vt--resize-timer nil
                herdrel-vt--pending-resize nil))
      (when (herdrel-vt-should-request-resize-p buffer window cols rows)
        (let ((delay (cond
                      (immediate 0)
                      ((and (herdrel-vt--rows-only-main-screen-p cols)
                            (numberp herdrel-vt-main-screen-rows-resize)
                            (> herdrel-vt-main-screen-rows-resize 0))
                       (max herdrel-vt-resize-debounce
                            herdrel-vt-main-screen-rows-resize))
                      (t herdrel-vt-resize-debounce))))
          (setq herdrel-vt--pending-resize (cons cols rows))
          (when herdrel-vt--resize-timer
            (cancel-timer herdrel-vt--resize-timer)
            (setq herdrel-vt--resize-timer nil))
          (if (<= delay 0)
              (herdrel-vt--flush-debounced-resize buffer)
            (setq herdrel-vt--resize-timer
                  (run-with-timer delay nil
                                  #'herdrel-vt--flush-debounced-resize buffer))))))))

;;;###autoload
(defun herdrel-vt-claim-size (&optional buffer)
  "Explicitly claim size control for BUFFER's current leader window."
  (interactive)
  (let ((buf (or buffer (current-buffer))))
    (with-current-buffer buf
      (when (and herdrel-vt--conn herdrel-vt--channel (not herdrel-vt--observe-p))
        (let* ((win (herdrel-vt-pick-leader-window buf))
               (sz (and win (herdrel-vt-window-grid-size win)))
               (tr (herdrel-rpc--transport herdrel-vt--conn)))
          (when (and sz (herdrel-transport-live-p tr))
            (setq herdrel-vt--passive-focus-pending nil
                  herdrel-vt--leader-window win
                  herdrel-vt--last-sent-size sz)
            (herdrel-transport-send-resize
             tr herdrel-vt--channel (car sz) (cdr sz))
            (unless herdrel-vt--size-control-p
              (herdrel-vt--apply-local-size (cdr sz) (car sz)))))))))

;;; Local VT size application & mode-2048 suppression

(defun herdrel-vt--apply-local-size (rows cols)
  "Apply authoritative ROWS x COLS to the local `ghostel' terminal.
Suppresses local mode-2048 replies when Core `size_control' is active or
when attached as a read-only observer."
  (when (and ghostel--term (> rows 0) (> cols 0))
    (let ((ghostel-pty-out-function
           (if (or herdrel-vt--observe-p herdrel-vt--size-control-p)
               #'ignore
             (herdrel-vt--make-auto-reply-fn))))
      (ghostel-set-size rows cols))))

;;; Source-level AUTOMATIC_INPUT vs user DATA routing

(defun herdrel-vt--make-auto-reply-fn ()
  "Return a `ghostel-pty-out-function' for terminal-generated automatic replies.
Routes bytes to Core AUTOMATIC_INPUT (kind 6) when negotiated, or DATA (kind 0)
on older paths.  Suppresses locally generated mode-2048 size reports when Core
`size_control' is active (Core sends mode-2048 geometry itself).  Observers
drop all replies."
  (let ((buf (current-buffer)))
    (lambda (reply-bytes)
      (when (and (buffer-live-p buf) (> (string-bytes reply-bytes) 0))
        (with-current-buffer buf
          (unless (and herdrel-vt--size-control-p
                       (string-prefix-p "\e[48;" reply-bytes)
                       (string-suffix-p "t" reply-bytes))
            (when (and herdrel-vt--conn herdrel-vt--channel (not herdrel-vt--observe-p))
              (let ((tr (herdrel-rpc--transport herdrel-vt--conn)))
                (when (herdrel-transport-live-p tr)
                  (if herdrel-vt--automatic-input-p
                      (herdrel-transport-send-automatic-input tr herdrel-vt--channel reply-bytes)
                    (herdrel-transport-send-data tr herdrel-vt--channel reply-bytes)))))))))))

(defun herdrel-vt--sync-evil-cursor ()
  "Sync `cursor-type' for Evil emacs-state without overriding terminal hiding."
  (cond
   (herdrel-vt--streaming-cursor-hidden
    (setq cursor-type nil))
   ((and (fboundp 'ghostel--terminal-input-mode-p)
         (ghostel--terminal-input-mode-p)
         (fboundp 'ghostel--apply-cursor-style))
    (ghostel--apply-cursor-style))
   (t
    (setq cursor-type (default-value 'cursor-type)))))

(defun herdrel-vt--install-evil-cursor-guard ()
  "Prevent `evil-refresh-cursor' from overriding hidden/streaming VT cursors."
  (when (boundp 'evil-local-mode)
    (setq-local evil-default-cursor #'ignore)
    (setq-local evil-emacs-state-cursor #'herdrel-vt--sync-evil-cursor)))

(defun herdrel-vt--restore-stream-cursor (buffer &optional apply-style)
  "Restore cursor visibility in BUFFER after streaming suppression ends.
When APPLY-STYLE is non-nil and BUFFER is in a terminal input mode,
immediately reapplies `ghostel--apply-cursor-style'."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when herdrel-vt--cursor-restore-timer
        (cancel-timer herdrel-vt--cursor-restore-timer)
        (setq herdrel-vt--cursor-restore-timer nil))
      (when herdrel-vt--streaming-cursor-hidden
        (setq herdrel-vt--streaming-cursor-hidden nil
              ghostel-ignore-cursor-change herdrel-vt--saved-ignore-cursor-change)
        (when (and apply-style
                   (fboundp 'ghostel--terminal-input-mode-p)
                   (ghostel--terminal-input-mode-p)
                   (fboundp 'ghostel--apply-cursor-style))
          (ghostel--apply-cursor-style))))))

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
                herdrel-vt--streaming-cursor-hidden t)
          (setq-local ghostel-ignore-cursor-change t)
          (when (fboundp 'ghostel--cursor-blink-stop)
            (ghostel--cursor-blink-stop))
          (setq cursor-type nil))
        (when herdrel-vt--cursor-restore-timer
          (cancel-timer herdrel-vt--cursor-restore-timer))
        (setq herdrel-vt--cursor-restore-timer
              (run-with-timer herdrel-vt-hide-cursor-while-streaming nil
                              #'herdrel-vt--restore-stream-cursor buffer t))))))

(defun herdrel-vt--on-readonly-enter ()
  "Clear streaming cursor suppression upon entering copy or Emacs mode."
  (herdrel-vt--restore-stream-cursor (current-buffer) nil))

(defun herdrel-vt--on-readonly-exit ()
  "Reapply terminal cursor style upon returning to live terminal input mode."
  (when (and (not herdrel-vt--streaming-cursor-hidden)
             (fboundp 'ghostel--apply-cursor-style))
    (ghostel--apply-cursor-style)))

(defun herdrel-vt--make-user-input-fn ()
  "Return the buffer-local `ghostel-pty-out-function' for human DATA input."
  (let ((buf (current-buffer)))
    (lambda (bytes)
      (when (and (buffer-live-p buf) (> (string-bytes bytes) 0))
        (with-current-buffer buf
          (when (and herdrel-vt--conn herdrel-vt--channel (not herdrel-vt--observe-p))
            (setq herdrel-vt--passive-focus-pending nil
                  herdrel-vt--last-user-input-time (float-time))
            (herdrel-vt--restore-stream-cursor buf t)
            (let ((tr (herdrel-rpc--transport herdrel-vt--conn)))
              (when (herdrel-transport-live-p tr)
                (herdrel-transport-send-data tr herdrel-vt--channel bytes)))))))))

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
  (when (and herdrel-vt--conn herdrel-vt--channel
             (> herdrel-vt--uncredited-bytes 0)
             (or flush (>= herdrel-vt--uncredited-bytes herdrel-vt-credit-batch)))
    (let ((tr (herdrel-rpc--transport herdrel-vt--conn))
          (amount herdrel-vt--uncredited-bytes))
      (setq herdrel-vt--uncredited-bytes 0)
      (when (herdrel-transport-live-p tr)
        (herdrel-transport-send-credit tr herdrel-vt--channel amount)))))

(defun herdrel-vt--feed-vt-chunk (chunk)
  "Feed raw unibyte CHUNK into `ghostel' with automatic-reply separation.
Suppresses the Emacs cursor during active output bursts and, when entering
alt-screen (e.g. `vim', `less', `htop'), immediately syncs the leader
window's exact rows and cols so fullscreen TUIs never clip."
  (herdrel-vt--hide-cursor-for-stream (current-buffer))
  (let ((ghostel-pty-out-function (if herdrel-vt--observe-p
                                      #'ignore
                                    (herdrel-vt--make-auto-reply-fn))))
    (ghostel-write-output chunk))
  (let ((alt (and ghostel--term (ghostel--alt-screen-p ghostel--term) t)))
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
          (let* ((item (herdrel-vt--pop-queue))
                 (item-id (nth 0 item))
                 (tag (nth 1 item))
                 (val (nth 2 item)))
            (if (not (eql item-id herdrel-vt--attach-id))
                ;; Stale item from a superseded attach: drop safely.
                (when (eq tag :data)
                  (setq herdrel-vt--rx-bytes
                        (max 0 (- herdrel-vt--rx-bytes (string-bytes val)))))
              (pcase tag
                (:data
                 (let ((len (string-bytes val)))
                   (if (<= len budget)
                       (progn
                         (setq herdrel-vt--rx-bytes (max 0 (- herdrel-vt--rx-bytes len))
                               budget (- budget len)
                               consumed (+ consumed len))
                         (herdrel-vt--feed-vt-chunk val))
                     ;; Split chunk at budget boundary and yield to Emacs main loop.
                     (let ((head (substring val 0 budget))
                           (rest (substring val budget)))
                       (herdrel-vt--push-front (list item-id :data rest))
                       (setq herdrel-vt--rx-bytes (max 0 (- herdrel-vt--rx-bytes budget))
                             consumed (+ consumed budget)
                             budget 0
                             stop t)
                       (herdrel-vt--feed-vt-chunk head)))))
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
                (:close
                 (setq herdrel-vt--channel nil
                       herdrel-vt--attach-id nil)
                 (when (functionp herdrel-vt--on-close-fn)
                   (funcall herdrel-vt--on-close-fn buffer val))
                 (run-hook-with-args 'herdrel-vt-close-hook buffer val))
                (:lost
                 (setq herdrel-vt--channel nil
                       herdrel-vt--attach-id nil)
                 (when (functionp herdrel-vt--on-lost-fn)
                   (funcall herdrel-vt--on-lost-fn buffer val))
                 (run-hook-with-args 'herdrel-vt-lost-hook buffer val))))))
        ;; Return CREDIT strictly after VT consumption.
        (herdrel-vt--return-credit consumed (null herdrel-vt--rx-queue))
        ;; Yield and continue on next event-loop tick if items remain.
        (when herdrel-vt--rx-queue
          (setq herdrel-vt--drain-timer
                (run-at-time 0 nil #'herdrel-vt--drain-step buffer)))))))

(defun herdrel-vt--flush-queue (buffer)
  "Synchronously drain all currently queued items in BUFFER (for tests/shutdown)."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when herdrel-vt--drain-timer
        (cancel-timer herdrel-vt--drain-timer)
        (setq herdrel-vt--drain-timer nil))
      (while herdrel-vt--rx-queue
        (herdrel-vt--drain-step buffer)
        (when herdrel-vt--drain-timer
          (cancel-timer herdrel-vt--drain-timer)
          (setq herdrel-vt--drain-timer nil))))))

;;; Focus & foreground CWD synchronization

(defun herdrel-vt-buffer-focused-p (buffer)
  "Return non-nil if BUFFER is shown in the selected window of a focused frame."
  (when (buffer-live-p buffer)
    (let* ((win (selected-window))
           (fr (and (window-live-p win) (window-frame win))))
      (and (eq (window-buffer win) buffer)
           fr
           (not (eq (frame-focus-state fr) nil))))))

(defun herdrel-vt-sync-focus (&optional buffer)
  "Synchronize Emacs foreground focus state to Core FOCUS (kind 4) for BUFFER."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (and herdrel-vt--conn herdrel-vt--channel (not herdrel-vt--observe-p))
          (let ((focused (and (herdrel-vt-buffer-focused-p buf) t)))
            (when focused
              (let ((sel (selected-window)))
                (when (eq (window-buffer sel) buf)
                  (setq herdrel-vt--leader-window sel))))
            (if herdrel-vt--passive-focus-pending
                ;; Passive `:resumed t' attach: record initial focus without
                ;; sending FOCUS=1 so we do not steal Core size ownership.
                (setq herdrel-vt--focus-state focused
                      herdrel-vt--passive-focus-pending nil)
              (unless (eq focused herdrel-vt--focus-state)
                (setq herdrel-vt--focus-state focused)
                (let ((tr (herdrel-rpc--transport herdrel-vt--conn)))
                  (when (herdrel-transport-live-p tr)
                    (herdrel-transport-send-focus tr herdrel-vt--channel focused)))))))))))

(defun herdrel-vt--sync-all-focus (&rest _)
  "Update Core FOCUS state across all live `herdrel-vt' buffers."
  (dolist (buf (buffer-list))
    (when (and (buffer-live-p buf)
               (buffer-local-value 'herdrel-vt--channel buf))
      (herdrel-vt-sync-focus buf))))

(defun herdrel-vt--on-theme-change (&rest _)
  "Sync display FACTS and re-apply contrast across live `herdrel-vt' buffers."
  (dolist (buf (buffer-list))
    (when (and (buffer-live-p buf)
               (buffer-local-value 'herdrel-vt--channel buf))
      (with-current-buffer buf
        (setq herdrel-vt--contrast-tick nil))
      (run-at-time 0 nil
                   (lambda (b)
                     (when (buffer-live-p b)
                       (herdrel-vt--apply-contrast b)))
                   buf)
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

(defun herdrel-vt-format-buffer-name (address &optional record)
  "Format buffer name for Core terminal ADDRESS using metadata from RECORD.
Includes the terminal's custom or Core name and agent name (from OSC 7501
`status.app', `template', or `foreground.name') alongside ADDRESS."
  (let* ((labels (plist-get record :labels))
         (custom (and labels (plist-get labels :herdrel.name)))
         (tname (plist-get record :name))
         (status (plist-get record :status))
         (app (and (listp status) (plist-get status :app)))
         (tpl (plist-get record :template))
         (fg (plist-get (plist-get record :foreground) :name))
         (title (or (herdrel-vt--sanitize-name-part custom)
                    (herdrel-vt--sanitize-name-part tname)))
         (agent (or (herdrel-vt--sanitize-name-part app)
                    (herdrel-vt--sanitize-name-part tpl)
                    (herdrel-vt--sanitize-name-part fg)))
         (title (and title (not (equal title address)) title))
         (agent (and agent (not (equal agent address)) agent))
         (same (and title agent (equal (downcase title) (downcase agent))))
         (label (cond
                 ((and title agent (not same))
                  (format "%s · %s (%s)" title agent address))
                 (title
                  (format "%s (%s)" title address))
                 (agent
                  (format "%s (%s)" agent address))
                 (t address))))
    (format herdrel-vt-buffer-name-format label)))

(defun herdrel-vt-sync-buffer-name (buffer record)
  "Update BUFFER's name from Core terminal RECORD unless manually renamed."
  (when (and (buffer-live-p buffer) record)
    (with-current-buffer buffer
      (when (and herdrel-vt--address
                 (or (null herdrel-vt--managed-buffer-name)
                     (equal (buffer-name buffer) herdrel-vt--managed-buffer-name)))
        (let ((desired (herdrel-vt-format-buffer-name herdrel-vt--address record)))
          (unless (equal (buffer-name buffer) desired)
            (rename-buffer desired t))
          (setq herdrel-vt--managed-buffer-name (buffer-name buffer)))))))

(defun herdrel-vt-sync-cwd (buffer cwd &optional remote-machine)
  "Update BUFFER's `default-directory' from Core CWD.
When REMOTE-MACHINE is nil, updates directly if CWD exists locally.
When REMOTE-MACHINE is a machine name string mapped in
`herdrel-machine-tramp-alist', updates to its TRAMP directory; otherwise
leaves `default-directory' unchanged."
  (when (and (buffer-live-p buffer) (stringp cwd) (not (string-empty-p cwd)))
    (cond
     ((null remote-machine)
      (let ((dir (file-name-as-directory cwd)))
        (when (file-directory-p dir)
          (with-current-buffer buffer
            (setq-local default-directory dir)
            (setq-local list-buffers-directory (expand-file-name dir))))))
     ((and (stringp remote-machine) (fboundp 'herdrel-tramp-path))
      (when-let* ((tramp-dir (herdrel-tramp-path remote-machine cwd)))
        (let ((dir (file-name-as-directory tramp-dir)))
          (with-current-buffer buffer
            (setq-local default-directory dir)
            (setq-local list-buffers-directory dir))))))))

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
       (let ((reason (if (> (string-bytes payload) 0)
                         (condition-case nil
                             (json-parse-string (decode-coding-string payload 'utf-8)
                                                :object-type 'plist
                                                :null-object nil
                                                :false-object :json-false)
                           (error (list :raw (decode-coding-string payload 'utf-8))))
                       nil)))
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
        (when herdrel-vt--drain-timer
          (cancel-timer herdrel-vt--drain-timer)
          (setq herdrel-vt--drain-timer nil))
        (when herdrel-vt--resize-timer
          (cancel-timer herdrel-vt--resize-timer)
          (setq herdrel-vt--resize-timer nil))
        (when herdrel-vt--contrast-scroll-timer
          (cancel-timer herdrel-vt--contrast-scroll-timer)
          (setq herdrel-vt--contrast-scroll-timer nil))
        (herdrel-vt--restore-stream-cursor buf nil)
        (setq herdrel-vt--attach-id nil
              herdrel-vt--passive-focus-pending nil
              herdrel-vt--rx-queue nil
              herdrel-vt--rx-tail nil
              herdrel-vt--rx-bytes 0
              herdrel-vt--uncredited-bytes 0)
        (when-let* ((ch herdrel-vt--channel)
                    (conn herdrel-vt--conn))
          (setq herdrel-vt--channel nil)
          (herdrel-transport-send-close (herdrel-rpc--transport conn) ch))))))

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
    ;; Detach any previously bound stream before installing the new attach.
    (when herdrel-vt--channel
      (herdrel-vt-detach buffer))
    ;; Disable local heuristics that conflict with Herdr Core ownership.
    (setq-local ghostel-detect-password-prompts nil)
    (setq-local ghostel-kill-buffer-on-exit nil)
    (setq-local ghostel-query-before-killing nil)
    (remove-hook 'kill-buffer-query-functions #'ghostel--kill-buffer-query t)
    (add-hook 'kill-buffer-hook #'herdrel-vt--on-kill-buffer nil t)

    (let* ((attach-id (setq herdrel-vt--next-attach-id
                            (1+ herdrel-vt--next-attach-id)))
           (hello (and conn (herdrel-rpc-hello-result conn)))
           (core-id (plist-get (plist-get hello :core) :id)))
      (setq-local herdrel-vt--conn conn)
      (setq-local herdrel-vt--core-id core-id)
      (setq-local herdrel-vt--address address)
      (setq-local herdrel-vt--channel channel)
      (setq-local herdrel-vt--attach-id attach-id)
      (setq-local herdrel-vt--observe-p (and observe t))
      (setq-local herdrel-vt--automatic-input-p (and automatic-input t))
      (setq-local herdrel-vt--size-control-p (and size-control t))
      (setq-local herdrel-vt--resize-notifications-p (and resize-notifications t))
      (setq-local herdrel-vt--leads-p nil)
      (setq-local herdrel-vt--leader-window (herdrel-vt-pick-leader-window buffer))
      (setq-local herdrel-vt--last-sent-size (ghostel-terminal-size))
      (setq-local herdrel-vt--last-facts nil)
      (setq-local herdrel-vt--focus-state nil)
      (setq-local herdrel-vt--passive-focus-pending (and resumed (not observe) t))
      (setq-local herdrel-vt--rx-queue nil)
      (setq-local herdrel-vt--rx-tail nil)
      (setq-local herdrel-vt--rx-bytes 0)
      (setq-local herdrel-vt--uncredited-bytes 0)
      (setq-local herdrel-vt--on-close-fn on-close)
      (setq-local herdrel-vt--on-lost-fn on-lost)

      ;; Wire `ghostel' bridged callbacks.
      (setq-local ghostel-pty-out-function
                  (if observe #'ignore (herdrel-vt--make-user-input-fn)))
      (setq-local ghostel-send-files-function
                  (if observe #'ignore #'herdrel--handle-dropped-files))
      (setq-local bookmark-make-record-function #'herdrel-bookmark-make-record)
      (setq-local desktop-save-buffer #'herdrel-desktop-save-buffer)
      (setq-local ghostel-resize-function
                  (if observe
                      #'ignore
                    (lambda (_rows _cols)
                      ;; Ignore ghostel's multi-window `smallest' calculation;
                      ;; size strictly from our single leader window.
                      (when-let* ((leader (herdrel-vt-pick-leader-window buffer))
                                  (sz (herdrel-vt-window-grid-size leader)))
                        (herdrel-vt-request-resize buffer leader (car sz) (cdr sz))))))

      ;; Observer mode stays strictly read-only (disable fast-exit before building keymap).
      (when observe
        (let ((inhibit-message t)
              (ghostel-readonly-fast-exit nil))
          (ghostel-emacs-mode))
        (setq-local ghostel--readonly-fast-exit nil)
        (setq-local buffer-read-only t))

      ;; Enforce readable contrast on every redraw and scroll without advice.
      (setq-local herdrel-vt--contrast-tick nil)
      (setq-local herdrel-vt--contrast-scroll-timer nil)
      (setq-local herdrel-vt--last-alt-screen-p nil)
      (setq-local herdrel-vt--streaming-cursor-hidden nil)
      (setq-local herdrel-vt--cursor-restore-timer nil)
      (setq-local herdrel-vt--last-user-input-time nil)
      (herdrel-vt--install-evil-cursor-guard)
      (add-hook 'ghostel-readonly-enter-hook #'herdrel-vt--on-readonly-enter nil t)
      (add-hook 'ghostel-readonly-exit-hook #'herdrel-vt--on-readonly-exit nil t)
      (add-hook 'ghostel-inhibit-anchor-functions #'herdrel-vt--post-redraw-contrast nil t)
      (add-hook 'window-scroll-functions #'herdrel-vt--on-window-scroll nil t)

      ;; Install lightweight global hooks once for focus & theme FACTS updates.
      (add-function :after after-focus-change-function #'herdrel-vt--sync-all-focus)
      (add-hook 'window-selection-change-functions #'herdrel-vt--sync-all-focus)
      (add-hook 'window-buffer-change-functions #'herdrel-vt--sync-all-focus)
      (when (boundp 'enable-theme-functions)
        (add-hook 'enable-theme-functions #'herdrel-vt--on-theme-change))
      (when (boundp 'disable-theme-functions)
        (add-hook 'disable-theme-functions #'herdrel-vt--on-theme-change))

      ;; Claim channel on transport (replaying any early frames in order).
      (herdrel-transport-register-channel
       (herdrel-rpc--transport conn)
       channel
       (lambda (kind payload)
         (herdrel-vt--stream-handler buffer attach-id kind payload)))))
  buffer)

(cl-defun herdrel-vt-attach (conn address
                                  &key buffer cols rows observe resumed
                                  (history herdrel-vt-attach-history)
                                  on-close on-lost)
  "Attach to Core terminal ADDRESS over CONN and return its `ghostel' buffer.
Optional BUFFER reuses an existing buffer; COLS and ROWS specify initial
dimensions; HISTORY sets scrollback lines requested from Core.  ON-CLOSE
and ON-LOST register callbacks for stream close and transport drop events.
When OBSERVE is non-nil, attaches read-only and requires `resize_notifications'
when advertised by Core (refusing silent fallback to a sizing viewer).
When RESUMED is non-nil and Core supports `size_control', joins passively
without stealing size ownership."
  (let* ((want-sc (and (not observe)
                       (herdrel-rpc-feature-p conn "size_control")))
         (want-rn (and observe
                       (herdrel-rpc-feature-p conn "resize_notifications")))
         (init-cols (max 1 (or cols 80)))
         (init-rows (max 1 (or rows 24)))
         (facts (unless observe (herdrel-vt-collect-facts (selected-frame))))
         (params (list :terminal address
                       :cols init-cols
                       :rows init-rows
                       :history history)))
    (if observe
        (progn
          (setq params (plist-put params :observe t))
          (when want-rn
            (setq params (plist-put params :resize_notifications t))))
      (when facts
        (setq params (plist-put params :display facts)))
      (when want-sc
        (setq params (plist-put params :size_control t))
        (when resumed
          (setq params (plist-put params :resumed t)))))

    (let* ((result (herdrel-rpc-request conn 'terminal.attach params))
           (ch (plist-get result :channel))
           (got-auto (and (herdrel-rpc-feature-p conn "automatic_input")
                          (eq (plist-get result :automatic_input) t)))
           (got-sc (and want-sc (eq (plist-get result :size_control) t)))
           (got-rn (and want-rn (eq (plist-get result :resize_notifications) t)))
           (term-rec (plist-get result :terminal)))
      (unless (integerp ch)
        (error "Herdrel-vt: terminal.attach returned no channel: %S" result))
      ;; Per protocol: if observer requested resize_notifications and path
      ;; refused it, detach and signal clearly instead of seizing size.
      (when (and observe want-rn (not got-rn))
        (herdrel-transport-send-close (herdrel-rpc--transport conn) ch)
        (error "Herdrel-vt: observer path for %s does not support resize_notifications" address))
      ;; Detach any existing stream on BUFFER before `ghostel-make-terminal'
      ;; resets buffer-local variables.
      (let* ((prev-managed
              (when (buffer-live-p buffer)
                (let ((m (buffer-local-value 'herdrel-vt--managed-buffer-name buffer)))
                  (or (null m) (equal (buffer-name buffer) m)))))
             (term-cols (or (plist-get term-rec :cols) init-cols))
             (term-rows (or (plist-get term-rec :rows) init-rows))
             (buf-name (herdrel-vt-format-buffer-name address term-rec)))
        (when (buffer-live-p buffer)
          (herdrel-vt-detach buffer))
        (let ((buf (ghostel-make-terminal (or buffer buf-name) term-rows term-cols)))
          (herdrel-vt--configure-buffer
           buf conn address ch
           :observe observe
           :resumed resumed
           :automatic-input got-auto
           :size-control got-sc
           :resize-notifications got-rn
           :on-close on-close
           :on-lost on-lost)
          (with-current-buffer buf
            (if (or (null buffer) prev-managed)
                (herdrel-vt-sync-buffer-name buf term-rec)
              ;; Preserve user's manual `rename-buffer' across reattach.
              (setq-local herdrel-vt--managed-buffer-name buf-name)))
          (when-let* ((cwd (or (plist-get (plist-get term-rec :foreground) :cwd)
                               (plist-get term-rec :cwd))))
            (let ((mach (when (string-match "\\`\\([^/]+\\)/" address)
                          (match-string 1 address))))
              (herdrel-vt-sync-cwd buf cwd mach)))
          buf)))))

(provide 'herdrel-vt)
;;; herdrel-vt.el ends here
