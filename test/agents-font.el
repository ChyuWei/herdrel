;;; agents-font.el --- Graphical overview regression check -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Run in a fresh graphical Emacs as described in docs/development.md.

(require 'herdrel)
(require 'ert)

(ert-deftest herdrel-columns-proportional-font ()
  (should (display-graphic-p))
  (set-face-attribute 'herdrel-agents-default nil :inherit 'variable-pitch)
  (let ((herdrel--state (herdrel-state-create))
        (herdrel--doc nil)
        (herdrel--conn nil)
        (herdrel-agents-columns '(title name))
        (herdrel-agents-fold nil)
        starts widths)
    (dolist (addr '("iiiiiiiiii" "WWWWWWWWWW"))
      (puthash addr (list :address addr :state "live" :title addr :name "test")
               (herdrel-state-terminals herdrel--state)))
    (setf (herdrel-state-order herdrel--state) '("iiiiiiiiii" "WWWWWWWWWW"))
    (with-temp-buffer
      (herdrel-agents-mode)
      (setq herdrel-agents--show-all t)
      (set-window-buffer (selected-window) (current-buffer))
      (herdrel-agents--render)
      (redisplay t)
      (goto-char (point-min))
      (while (search-forward "│" nil t)
        (push (car (posn-x-y (posn-at-point (1- (point))))) starts))
      (dolist (addr '("iiiiiiiiii" "WWWWWWWWWW"))
        (goto-char (herdrel-agents--find-prop 'herdrel-address addr))
        (should (looking-at addr))
        (push (car (posn-x-y (posn-at-point (+ (point) 10)))) widths))
      (message "Text widths %S, divider positions %S" widths starts)
      (should (> (car widths) (cadr widths)))
      (should (= (length starts) 3))
      (should (apply #'= starts))
      ;; The same width budget should keep all the i's and shorten the W's.
      (let* ((cols (ceiling (cadr widths) (frame-char-width)))
             (herdrel-agents-columns `((title ,cols) name)))
        (herdrel-agents--render)
        (goto-char (herdrel-agents--find-prop 'herdrel-address "iiiiiiiiii"))
        (should (looking-at "iiiiiiiiii"))
        (goto-char (herdrel-agents--find-prop 'herdrel-address "WWWWWWWWWW"))
        (should (looking-at "W*…"))))))

(defun herdrel-test-font-and-exit ()
  "Run the font check in a dedicated graphical Emacs and exit."
  (let ((result (ert-run-test (ert-get-test 'herdrel-columns-proportional-font))))
    (princ (ert-test-result-messages result) 'external-debugging-output)
    (when (ert-test-failed-p result)
      (print (ert-test-result-with-condition-condition result)
             'external-debugging-output))
    (kill-emacs (if (ert-test-passed-p result) 0 1))))

;;; agents-font.el ends here
