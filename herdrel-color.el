;;; herdrel-color.el --- WCAG 2.1 color contrast adjustment for herdrel -*- lexical-binding: t; -*-

;; Copyright (C) 2026

;;; Commentary:

;; Pure Emacs Lisp color conversion and WCAG 2.1 contrast enforcement.
;;
;; Keeps terminal output readable across light and dark Emacs themes without
;; changing the buffer background color: low-contrast foreground colors
;; (ANSI 16-color, 256-color, or 24-bit TrueColor) are darkened on light
;; backgrounds or lightened on dark backgrounds while preserving hue, and
;; cached per `(fg bg min-ratio)' tuple for fast redraw passes.

;;; Code:

(require 'color)

(defvar herdrel-color--contrast-cache (make-hash-table :test 'equal)
  "Cache mapping (FG-HEX BG-HEX MIN-RATIO) to contrast-adjusted hex strings.")

;;; Hex / sRGB conversion & WCAG 2.1 luminance math

(defun herdrel-color-to-hex (color &optional frame)
  "Convert Emacs COLOR name on optional FRAME to \"#rrggbb\", or nil."
  (when (and (stringp color)
             (not (member color '("unspecified-fg" "unspecified-bg" "unspecified"))))
    (if (and (= (length color) 7) (= (aref color 0) ?#))
        (downcase color)
      (when-let* ((rgb (color-values color frame)))
        (format "#%02x%02x%02x"
                (ash (nth 0 rgb) -8)
                (ash (nth 1 rgb) -8)
                (ash (nth 2 rgb) -8))))))

(defun herdrel-color-hex-to-rgb (hex)
  "Parse \"#rrggbb\" HEX string into a list of three 0.0..1.0 floats, or nil."
  (when (and (stringp hex) (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" hex))
    (list (/ (string-to-number (substring hex 1 3) 16) 255.0)
          (/ (string-to-number (substring hex 3 5) 16) 255.0)
          (/ (string-to-number (substring hex 5 7) 16) 255.0))))

(defun herdrel-color-rgb-to-hex (r g b)
  "Format 0.0..1.0 float channels R, G, and B as \"#rrggbb\"."
  (format "#%02x%02x%02x"
          (min 255 (max 0 (round (* r 255.0))))
          (min 255 (max 0 (round (* g 255.0))))
          (min 255 (max 0 (round (* b 255.0))))))

(defun herdrel-color--srgb-luminance (channel)
  "Convert a single 0.0..1.0 sRGB CHANNEL value to linear luminance."
  (if (<= channel 0.03928)
      (/ channel 12.92)
    (expt (/ (+ channel 0.055) 1.055) 2.4)))

(defun herdrel-color-relative-luminance (rgb)
  "Return WCAG 2.1 relative luminance for 0.0..1.0 RGB list."
  (+ (* 0.2126 (herdrel-color--srgb-luminance (nth 0 rgb)))
     (* 0.7152 (herdrel-color--srgb-luminance (nth 1 rgb)))
     (* 0.0722 (herdrel-color--srgb-luminance (nth 2 rgb)))))

(defun herdrel-color-contrast-ratio (lum1 lum2)
  "Return WCAG 2.1 contrast ratio between luminances LUM1 and LUM2."
  (/ (+ (max lum1 lum2) 0.05)
     (+ (min lum1 lum2) 0.05)))

(defun herdrel-color-light-p (hex)
  "Return non-nil if \"#rrggbb\" color string HEX is light."
  (when-let* ((rgb (herdrel-color-hex-to-rgb hex)))
    (not (color-dark-p rgb))))

(defun herdrel-color-ensure-contrast (fg-hex bg-hex min-ratio)
  "Return FG-HEX adjusted against BG-HEX to meet at least MIN-RATIO contrast.
Preserves hue by blending toward black on light backgrounds or white on dark
backgrounds.  Returns FG-HEX unchanged when contrast already meets MIN-RATIO
or either color is invalid."
  (if (not (and (stringp fg-hex) (stringp bg-hex)
                (numberp min-ratio) (> min-ratio 1.0)))
      fg-hex
    (let* ((key (list fg-hex bg-hex min-ratio))
           (cached (gethash key herdrel-color--contrast-cache)))
      (or cached
          (let* ((fg-rgb (herdrel-color-hex-to-rgb fg-hex))
                 (bg-rgb (herdrel-color-hex-to-rgb bg-hex))
                 (result fg-hex))
            (when (and fg-rgb bg-rgb)
              (let* ((bg-lum (herdrel-color-relative-luminance bg-rgb))
                     (fg-lum (herdrel-color-relative-luminance fg-rgb)))
                (when (< (herdrel-color-contrast-ratio fg-lum bg-lum) min-ratio)
                  (let* ((c-black (herdrel-color-contrast-ratio 0.0 bg-lum))
                         (c-white (herdrel-color-contrast-ratio 1.0 bg-lum))
                         (pole (if (>= c-black c-white) 0.0 1.0))
                         (r0 (nth 0 fg-rgb))
                         (g0 (nth 1 fg-rgb))
                         (b0 (nth 2 fg-rgb))
                         (lo 0.0)
                         (hi 1.0))
                    (dotimes (_ 12)
                      (let* ((mid (* 0.5 (+ lo hi)))
                             (r (/ (float (min 255 (max 0 (round (* (+ r0 (* mid (- pole r0))) 255.0))))) 255.0))
                             (g (/ (float (min 255 (max 0 (round (* (+ g0 (* mid (- pole g0))) 255.0))))) 255.0))
                             (b (/ (float (min 255 (max 0 (round (* (+ b0 (* mid (- pole b0))) 255.0))))) 255.0))
                             (lum (herdrel-color-relative-luminance (list r g b))))
                        (if (>= (herdrel-color-contrast-ratio lum bg-lum) min-ratio)
                            (setq hi mid)
                          (setq lo mid))))
                    (setq result
                          (herdrel-color-rgb-to-hex
                           (+ r0 (* hi (- pole r0)))
                           (+ g0 (* hi (- pole g0)))
                           (+ b0 (* hi (- pole b0)))))))))
            (when (> (hash-table-count herdrel-color--contrast-cache) 4096)
              (clrhash herdrel-color--contrast-cache))
            (puthash key result herdrel-color--contrast-cache)
            result)))))

;;; Face-property helpers & region pass

(defun herdrel-color-extract-face-colors (face &optional frame)
  "Extract (FG-HEX . BG-HEX) from text property FACE on optional FRAME."
  (let (fg bg)
    (cond
     ((and (consp face) (keywordp (car face)))
      (setq fg (plist-get face :foreground)
            bg (plist-get face :background)))
     ((listp face)
      (dolist (elt face)
        (when (and (consp elt) (keywordp (car elt)))
          (unless fg (setq fg (plist-get elt :foreground)))
          (unless bg (setq bg (plist-get elt :background)))))))
    (cons (and fg (herdrel-color-to-hex fg frame))
          (and bg (herdrel-color-to-hex bg frame)))))

(defun herdrel-color-replace-face-fg (face new-fg)
  "Return a copy of text property FACE with `:foreground' set to NEW-FG."
  (cond
   ((and (consp face) (keywordp (car face)))
    (plist-put (copy-sequence face) :foreground new-fg))
   ((listp face)
    (let ((replaced nil)
          (out nil))
      (dolist (elt face)
        (if (and (not replaced) (consp elt) (keywordp (car elt)))
            (progn
              (setq replaced t)
              (push (plist-put (copy-sequence elt) :foreground new-fg) out))
          (push elt out)))
      (if replaced
          (nreverse out)
        (cons (list :foreground new-fg) face))))
   (t (list (list :foreground new-fg) face))))

(defun herdrel-color-apply-region-contrast (start end def-fg def-bg min-ratio
                                                  &optional frame)
  "Enforce WCAG MIN-RATIO contrast on `face' runs from START to END.
DEF-FG and DEF-BG are fallback \"#rrggbb\" buffer colors when a run omits
`:foreground' or `:background'.  Optional FRAME resolves named Emacs colors."
  (when (and def-fg def-bg (numberp min-ratio) (> min-ratio 1.0) (< start end))
    (with-silent-modifications
      (let ((inhibit-read-only t)
            (inhibit-modification-hooks t)
            (pos start))
        (while (< pos end)
          (let* ((next (or (next-single-property-change pos 'face nil end) end))
                 (face (get-text-property pos 'face)))
            (when face
              (let* ((colors (herdrel-color-extract-face-colors face frame))
                     (fg (car colors))
                     (bg (cdr colors)))
                (when (or fg bg)
                  (let* ((eff-fg (or fg def-fg))
                         (eff-bg (or bg def-bg))
                         (new-fg (herdrel-color-ensure-contrast
                                  eff-fg eff-bg min-ratio)))
                    (unless (equal new-fg eff-fg)
                      (put-text-property
                       pos next 'face
                       (herdrel-color-replace-face-fg face new-fg)))))))
            (setq pos next)))))))

(provide 'herdrel-color)
;;; herdrel-color.el ends here
