;;; herdrel-color.el --- WCAG 2.1 color contrast adjustment for herdrel -*- lexical-binding: t; -*-

;; Copyright (C) 2026
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Pure Emacs Lisp color conversion and WCAG 2.1 contrast enforcement built
;; on Emacs's built-in `color.el'.  Keeps terminal output legible across light
;; and dark themes without darkening the buffer background.

;;; Code:

(require 'color)

(defvar herdrel-color--contrast-cache (make-hash-table :test 'equal)
  "Cache mapping (FG-HEX BG-HEX MIN-RATIO) to contrast-adjusted hex strings.")

(defun herdrel-color-to-hex (color &optional frame)
  "Convert Emacs COLOR name on optional FRAME to \"#rrggbb\", or nil."
  (when (and (stringp color)
             (not (member color '("unspecified-fg" "unspecified-bg" "unspecified"))))
    (if (and (= (length color) 7) (= (aref color 0) ?#))
        (downcase color)
      (when-let* ((rgb (color-name-to-rgb color frame)))
        (apply #'color-rgb-to-hex (append rgb '(2)))))))

(defun herdrel-color-hex-to-rgb (hex)
  "Parse \"#rrggbb\" HEX string into a list of three 0.0..1.0 floats, or nil."
  (when (and (stringp hex) (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" hex))
    (mapcar (lambda (i) (/ (string-to-number (substring hex i (+ i 2)) 16) 255.0))
            '(1 3 5))))

(defun herdrel-color-relative-luminance (rgb)
  "Return WCAG 2.1 relative luminance for 0.0..1.0 RGB list."
  (nth 1 (apply #'color-srgb-to-xyz rgb)))

(defun herdrel-color-contrast-ratio (lum1 lum2)
  "Return WCAG 2.1 contrast ratio between luminances LUM1 and LUM2."
  (/ (+ (max lum1 lum2) 0.05) (+ (min lum1 lum2) 0.05)))

(defun herdrel-color-light-p (hex)
  "Return non-nil if \"#rrggbb\" color string HEX is light."
  (when-let* ((rgb (herdrel-color-hex-to-rgb hex)))
    (not (color-dark-p rgb))))

(defun herdrel-color-ensure-contrast (fg-hex bg-hex min-ratio)
  "Return FG-HEX adjusted against BG-HEX to meet at least MIN-RATIO contrast.
Blends toward black on light backgrounds or white on dark backgrounds while
preserving hue.  Returns FG-HEX unchanged when already sufficient."
  (if (and (stringp fg-hex)
           (stringp bg-hex)
           (numberp min-ratio)
           (> min-ratio 1.0))
      (let ((key (list fg-hex bg-hex min-ratio)))
        (or (gethash key herdrel-color--contrast-cache)
            (let* ((fg (herdrel-color-hex-to-rgb fg-hex))
                   (bg (herdrel-color-hex-to-rgb bg-hex))
                   (res fg-hex))
              (when (and fg bg)
                (let ((bg-lum (herdrel-color-relative-luminance bg)))
                  (when (< (herdrel-color-contrast-ratio
                            (herdrel-color-relative-luminance fg) bg-lum)
                           min-ratio)
                    (let ((pole (if (>= (herdrel-color-contrast-ratio 0.0 bg-lum)
                                        (herdrel-color-contrast-ratio 1.0 bg-lum))
                                    0.0
                                  1.0))
                          (lo 0.0)
                          (hi 1.0))
                      (dotimes (_ 12)
                        (let* ((mid (* 0.5 (+ lo hi)))
                               (mixed (mapcar (lambda (c) (+ c (* mid (- pole c)))) fg))
                               (cand (apply #'color-rgb-to-hex (append mixed '(2))))
                               (lum (herdrel-color-relative-luminance
                                     (herdrel-color-hex-to-rgb cand))))
                          (if (>= (herdrel-color-contrast-ratio lum bg-lum) min-ratio)
                              (setq hi mid
                                    res cand)
                            (setq lo mid))))
                      (when (equal res fg-hex)
                        (setq res (if (= pole 0.0) "#000000" "#ffffff")))))))
              (when (> (hash-table-count herdrel-color--contrast-cache) 4096)
                (clrhash herdrel-color--contrast-cache))
              (puthash key res herdrel-color--contrast-cache)
              res)))
    fg-hex))

(defun herdrel-color-extract-face-colors (face &optional frame)
  "Extract (FG-HEX . BG-HEX) from text property FACE on optional FRAME."
  (let (fg bg)
    (dolist (elt (if (and (consp face) (keywordp (car face))) (list face)
                   (and (listp face) face)))
      (when (and (consp elt) (keywordp (car elt)))
        (unless fg (setq fg (plist-get elt :foreground)))
        (unless bg (setq bg (plist-get elt :background)))))
    (cons (and fg (herdrel-color-to-hex fg frame))
          (and bg (herdrel-color-to-hex bg frame)))))

(defun herdrel-color-replace-face-fg (face new-fg)
  "Return a copy of text property FACE with `:foreground' set to NEW-FG."
  (cond
   ((and (consp face) (keywordp (car face)))
    (plist-put (copy-sequence face) :foreground new-fg))
   ((listp face)
    (let (done out)
      (dolist (elt face)
        (if (and (not done) (consp elt) (keywordp (car elt)))
            (progn (setq done t)
                   (push (plist-put (copy-sequence elt) :foreground new-fg) out))
          (push elt out)))
      (if done (nreverse out) (cons (list :foreground new-fg) face))))
   (t (list (list :foreground new-fg) face))))

(defun herdrel-color-apply-region-contrast (start end def-fg def-bg min-ratio
                                                  &optional frame)
  "Enforce WCAG MIN-RATIO contrast on `face' runs from START to END.
DEF-FG and DEF-BG are fallback \"#rrggbb\" buffer colors when a run omits
`:foreground' or `:background'.  Optional FRAME resolves named Emacs colors.
Preserves Ghostel's unadapted face in a self-validating `herdrel-contrast-orig'
property so theme switches restore original colors losslessly."
  (when (and def-fg def-bg (numberp min-ratio) (> min-ratio 1.0) (< start end))
    (with-silent-modifications
      (let ((inhibit-read-only t)
            (inhibit-modification-hooks t)
            (pos start))
        (while (< pos end)
          (let* ((next-face (or (next-single-property-change pos 'face nil end) end))
                 (next (or (next-single-property-change
                            pos 'herdrel-contrast-orig nil next-face)
                           next-face))
                 (face (get-text-property pos 'face))
                 (saved (get-text-property pos 'herdrel-contrast-orig)))
            (if (not face)
                (when saved
                  (remove-text-properties pos next '(herdrel-contrast-orig nil)))
              (let* ((has-saved (and (consp saved) (equal face (car saved))))
                     (orig-face (if has-saved (cdr saved) face))
                     (c (herdrel-color-extract-face-colors orig-face frame))
                     (fg (car c))
                     (bg (cdr c)))
                (if (not (or fg bg))
                    (when saved
                      (remove-text-properties pos next '(herdrel-contrast-orig nil)))
                  (let* ((eff-fg (or fg def-fg))
                         (new-fg (herdrel-color-ensure-contrast
                                  eff-fg (or bg def-bg) min-ratio)))
                    (if (equal new-fg eff-fg)
                        (when saved
                          (when has-saved
                            (put-text-property pos next 'face orig-face))
                          (remove-text-properties pos next '(herdrel-contrast-orig nil)))
                      (let ((new-face (herdrel-color-replace-face-fg orig-face new-fg)))
                        (unless (and has-saved (equal new-face face))
                          (add-text-properties
                           pos next
                           (list 'face new-face
                                 'herdrel-contrast-orig (cons new-face orig-face))))))))))
            (setq pos next)))))))

(provide 'herdrel-color)
;;; herdrel-color.el ends here
