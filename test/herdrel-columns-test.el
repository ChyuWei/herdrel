;;; herdrel-columns-test.el --- Overview columns -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'wid-edit)
(require 'herdrel)

(defun herdrel-test--visible-line ()
  "Return the current row without text properties or trailing spaces."
  (string-trim-right (buffer-substring-no-properties
                      (line-beginning-position) (line-end-position))))

(defun herdrel-test--column-row (rec status width &optional now)
  (with-temp-buffer
    (let* ((columns (herdrel-agents--parse-columns))
           (cells (herdrel-agents--cells columns rec status nil now nil nil))
           (layout (herdrel-agents--layout columns width)))
      (herdrel-agents--print-entry layout (plist-get rec :address) cells))
    (goto-char (point-min))
    (herdrel-test--visible-line)))

(ert-deftest herdrel-columns-overview-mode-boundary ()
  (let* ((ran nil)
         (tabulated-list-mode-hook (list (lambda () (setq ran t)))))
    (with-temp-buffer
      (herdrel-agents-mode)
      (should-not ran)
      (should-not (eq (key-binding "{") #'tabulated-list-narrow-current-column))
      (should-not (eq (key-binding "}") #'tabulated-list-widen-current-column)))
    (with-temp-buffer
      (herdrel-machines-mode)
      (should ran))))

(ert-deftest herdrel-columns-custom-widths ()
  (let ((widget (widget-convert (get 'herdrel-agents-columns 'custom-type))))
    (should (widget-apply widget :match '((pin 1) (cwd 2 40 upcase))))
    (should-not (widget-apply widget :match '((cwd 0))))
    (should-not (widget-apply widget :match '((title -1 4))))))

(ert-deftest herdrel-columns-validate-specs ()
  (dolist (spec '(unknown (cwd 0) (title -1) (group 8 4) (title 3 4 5)
                          (address 3 not-a-function) (title upcase downcase)))
    (let ((herdrel-agents-columns (list spec)))
      (should-error (herdrel-agents--parse-columns) :type 'user-error))))

(ert-deftest herdrel-columns-distinguish-identical-occurrences ()
  (let* ((herdrel-agents-columns '(cwd cwd (cwd 5 file-name-nondirectory)))
         (rec '(:address "t1" :cwd "/src/project"))
         (columns (herdrel-agents--parse-columns))
         (row (herdrel-agents--cells columns rec "idle" nil nil nil nil))
         (layout (herdrel-agents--layout columns 80)))
    (should (equal (mapcar #'herdrel-agents--col-index (car layout)) '(0 1 2)))
    (should (equal (seq-take row 3) ["/src/project" "/src/project" "project"]))
    (should (equal (herdrel-test--column-row rec "idle" 80)
                   "/src/project │ /src/project │ proj…"))))

(ert-deftest herdrel-columns-right-align-configured-metadata ()
  (let ((rec '(:address "box/t123" :title "terminal-title")))
    (dolist (title '(title (title) (title upcase) (title 5) (title 3 5 upcase)))
      (let* ((herdrel-agents-columns (list title '(address 12) 'status))
             (line (herdrel-test--column-row rec "idle" 60)))
        ;; 12 address columns, one divider and six status columns.
        (should (equal (substring line (- 60 12 3 6)) "box/t123     │ ○"))
        (when (and (consp title) (numberp (cadr title)))
          (should (string-match-p "^....…" line)))))))

(ert-deftest herdrel-columns-missing-pin-skips-formatter ()
  (let* ((calls 0)
         (herdrel-agents-columns
          (list (list 'pin (lambda (s) (cl-incf calls) s)) 'title))
         (plain '(:address "t1" :title "shell"))
         (pinned '(:address "t2" :title "build" :labels (:herdr.pinned "1"))))
    (should (equal (herdrel-test--column-row plain "idle" 80) "shell"))
    (should (= calls 0))
    (let ((herdrel-agents-columns '((pin 1) title)))
      (should (equal (herdrel-test--column-row plain "idle" 80) "  │ shell")))
    (should (equal (herdrel-test--column-row pinned "idle" 80) "★ │ build"))
    (should (= calls 1))))

(ert-deftest herdrel-columns-order-and-defaults ()
  (let ((herdrel--doc nil)
        (rec '(:address "box/t7" :state "live" :cwd "/launch"
               :foreground (:cwd "/src/project/")
               :status (:app "claude" :state "working") :status_ms 100000
               :labels (:herdr.pinned "1" :herdrel.name "fix"
                        :herdrel.group "ops"))))
    (cl-flet ((row (columns &optional width)
                (let ((herdrel-agents-columns columns))
                  (herdrel-test--column-row
                   rec "working" (or width 100) 400.0))))
      (should (equal herdrel-agents-columns
                     '(pin program group name cwd-name address
                           status-duration status)))
      (should (string-match-p "ops +│ fix +│ project +│ box/t7 +│ 5m +│ ◐"
                              (row herdrel-agents-columns)))
      (should (equal (row '(cwd-name group cwd))
                     "project  │ ops   │ /src/project/"))
      (should (string-match-p "◐.*★.*fix.*box.*claude.*box/t7.*5m"
                              (row '(status pin name machine agent
                                            address status-duration))))
      (let ((line (row '(cwd group name status) 15)))
        (should (<= (string-width line) 15))
        (should (string-suffix-p "◐" line))))))

(ert-deftest herdrel-columns-local-cwd-and-duration ()
  (let* ((herdrel--doc nil)
         (herdrel-agents--changed (make-hash-table :test #'equal))
         (herdrel-agents-columns '(machine cwd status-duration))
         (rec '(:address "t2" :state "live" :cwd "/launch")))
    (herdrel-agents--track-changes (list rec) 100.0)
    (should (string-match-p "\\`/launch +│ 2h\\'"
                            (herdrel-test--column-row rec "idle" 60 7300.0)))
    (should (equal "1m"
                   (herdrel-agents--status-duration
                    '(:state "finished" :finished_ms 7240000 :status_ms 1000)
                    7300.0)))
    (should (equal "<1m"
                   (herdrel-agents--status-duration
                    '(:status_ms 9000000) 7300.0)))))

(ert-deftest herdrel-columns-cwd-headings ()
  (let* ((herdrel-agents-columns '(cwd-name cwd))
         (columns (herdrel-agents--parse-columns))
         (row (herdrel-agents--cells
               columns '(:address "t1" :cwd "/src/project")
               "idle" nil nil nil nil))
         (layout (herdrel-agents--layout columns 80)))
    (with-temp-buffer
      (herdrel-agents--print-entry layout)
      (herdrel-agents--print-entry layout "t1" row)
      (goto-char (point-min))
      (should (equal (herdrel-test--visible-line) "CWD Name │ CWD"))
      (forward-line 1)
      (should (equal (herdrel-test--visible-line) "project  │ /src/project")))))

(ert-deftest herdrel-columns-local-home-only ()
  (let* ((herdrel-agents-columns '(cwd))
         (dir (expand-file-name "~/src/herdrel"))
         (local (list :address "t1" :cwd dir))
         (remote (list :address "box/t2" :cwd dir)))
    (should (equal (herdrel-test--column-row local "idle" 120) "~/src/herdrel"))
    (should (equal (herdrel-test--column-row remote "idle" 120) dir))
    (should (equal (herdrel-terminal-field local 'cwd) dir))))

(ert-deftest herdrel-columns-sized-and-empty-cells ()
  (let* ((herdrel--doc nil)
         (herdrel-agents-columns '(machine (group 5) (name 4) title))
         (rec '(:address "t1" :name "中文名称" :title "shell"))
         (empty '(:address "t2" :title "shell"))
         (columns (herdrel-agents--parse-columns))
         (rows (mapcar (lambda (r)
                         (herdrel-agents--cells
                          columns r "idle" nil nil nil nil))
                       (list rec empty)))
         (layout (herdrel-agents--layout columns 60)))
    (should (equal (mapcar #'herdrel-agents--col-field (car layout))
                   '(group name title)))
    (should (= (herdrel-agents--col-width (caar layout)) 5))
    (with-temp-buffer
      (herdrel-agents--print-entry layout)
      (herdrel-agents--print-entry layout "t1" (car rows))
      (herdrel-agents--print-entry layout "t2" (cadr rows))
      (goto-char (point-min))
      (forward-line 1)
      (should (equal (herdrel-test--visible-line) "      │ 中…  │ shell"))
      (forward-line 1)
      (should (equal (herdrel-test--visible-line) "      │      │ shell"))
      (goto-char (point-min))
      (should (equal (herdrel-test--visible-line) "Group │ Name │ Title")))))

(ert-deftest herdrel-columns-range-and-format-before-sizing ()
  (let* ((rec '(:address "t1" :cwd "/src/中文目录" :title "end"))
         (herdrel-agents-columns '((cwd 4 7 file-name-nondirectory) title)))
    (should (equal (herdrel-test--column-row rec "idle" 80) "中文目… │ end"))
    (let ((short '(:address "t2" :cwd "/src/x" :title "end")))
      (should (equal (herdrel-test--column-row short "idle" 80) "x    │ end")))
    (setq herdrel-agents-columns '((cwd 4 12 file-name-nondirectory) title))
    (should (equal (herdrel-test--column-row rec "idle" 80) "中文目录 │ end"))
    (should (equal (herdrel-test--column-row rec "idle" 11) "中文…  │end"))
    (setq herdrel-agents-columns
          '((cwd file-name-nondirectory) (title 5 upcase)))
    (should (equal (herdrel-test--column-row rec "idle" 80) "中文目录 │ END"))))

(ert-deftest herdrel-columns-formatter-is-local-to-each-column ()
  (let ((rec '(:address "t1" :cwd "/src/project" :title "ok"))
        (herdrel-agents-columns
         '((cwd file-name-nondirectory) cwd (title error))))
    (should (equal (herdrel-test--column-row rec "idle" 80)
                   "project │ /src/project │ ok"))
    (setq herdrel-agents-columns
          '((cwd (lambda (s) (concat s "\nline"))) title))
    (should (equal (herdrel-test--column-row rec "idle" 80)
                   "/src/project line │ ok"))))

(ert-deftest herdrel-columns-formatter-plain-input-and-face-fallback ()
  (let* ((result (concat "…/" (propertize "name" 'face 'bold)))
         input
         (herdrel-agents-columns
          (list (list 'title (lambda (s) (setq input s) result))))
         (row (herdrel-agents--cells (herdrel-agents--parse-columns)
                                     '(:address "t1" :title "/src/name")
                                     "idle" nil nil nil nil))
         (text (aref row 0)))
    (should (equal-including-properties input "/src/name"))
    (should (equal text "…/name"))
    (should (eq (get-text-property 0 'face text) 'shadow))
    (should (equal (get-text-property 2 'face text) '(bold shadow)))
    (should-not (get-text-property 0 'face result))
    (should (eq (get-text-property 2 'face result) 'bold))))

(ert-deftest herdrel-columns-formatter-errors-reported-once ()
  (let ((calls 0)
        (fn (lambda (s) (if (equal s "ok") "good" (error "Bad %s" s)))))
    (with-temp-buffer
      (cl-letf (((symbol-function 'message) (lambda (&rest _) (cl-incf calls))))
        (dotimes (_ 2)
          (dolist (title '("a" "b"))
            (let* ((herdrel-agents-columns (list (list 'title fn)))
                   (row (herdrel-agents--cells (herdrel-agents--parse-columns)
                                               (list :address "t1" :title title)
                                               "idle" nil nil nil nil)))
              (should (equal (aref row 0) title))
              (should (eq (get-text-property 0 'face (aref row 0)) 'shadow)))))
        (should (= calls 1))
        (should (equal (herdrel-agents--format-cell fn "ok") "good"))))))

(ert-deftest herdrel-columns-open-renders-once ()
  (let ((herdrel--state nil)
        (herdrel--conn nil)
        (renders 0)
        (original (symbol-function 'herdrel-agents--render))
        (buf (get-buffer-create "*herdrel-agents*")))
    (unwind-protect
        (save-window-excursion
          (dolist (redisplay '(nil t))
            (cl-letf (((symbol-function 'herdrel-ensure-connected) #'ignore)
                      ((symbol-function 'herdrel-agents--render)
                       (lambda () (cl-incf renders) (funcall original)))
                      ((symbol-function 'herdrel-ui--display-buffer)
                       (lambda (buffer)
                         (set-window-buffer (selected-window) buffer)
                         (when redisplay
                           (with-current-buffer buffer
                             (herdrel-agents--on-pre-redisplay
                              (selected-window))))
                         (selected-window))))
              (setq renders 0)
              (herdrel-list)
              (should (= renders 1)))))
      (kill-buffer buf))))

(ert-deftest herdrel-columns-redisplay-keeps-one-window-without-frame-scans ()
  (let ((herdrel--state nil)
        (herdrel--conn nil))
    (save-window-excursion
      (with-temp-buffer
        (herdrel-agents-mode)
        (let* ((first (selected-window))
               (second (split-window-right 30)))
          (set-window-buffer first (current-buffer))
          (set-window-buffer second (current-buffer))
          (cl-letf (((symbol-function 'get-buffer-window)
                     (lambda (&rest _) (ert-fail "Unexpected frame scan"))))
            (herdrel-agents--on-pre-redisplay first)
            (herdrel-agents--on-pre-redisplay second)
            (should (eq herdrel-agents--layout-window first))
            (should (= herdrel-agents--last-width
                       (1- (window-body-width first))))
            (herdrel-agents--on-pre-redisplay first)
            (delete-window first)
            (herdrel-agents--on-pre-redisplay second)
            (should (eq herdrel-agents--layout-window second))
            (should (= herdrel-agents--last-width
                       (1- (window-body-width second))))))))))

(ert-deftest herdrel-columns-anchor-full-width-cells ()
  ;; Even when Emacs counts four columns for two CJK characters, the
  ;; fallback font may occupy fewer pixels.  Keep an alignment space.
  (let ((rec '(:address "t1" :name "中文" :title "ok"))
        (herdrel-agents-columns '((name 4) title)))
    (dolist (width '(14 80))
      (with-temp-buffer
        (let* ((columns (herdrel-agents--parse-columns))
               (row (herdrel-agents--cells columns rec "idle" nil nil nil nil))
               (layout (herdrel-agents--layout columns width)))
          (herdrel-agents--print-entry layout "t1" row)
          (goto-char (point-min))
          (search-forward "中文")
          (should (equal (get-text-property (point) 'display)
                         '(space :align-to 5)))
          (should (looking-at " │")))))
    (let ((herdrel-agents-column-separator "  "))
      (should (equal (herdrel-test--column-row rec "idle" 80) "中文  ok")))))

(ert-deftest herdrel-columns-wide-ellipsis-keeps-address-aligned ()
  ;; Reproduce #5 without changing the user's language environment.
  (with-temp-buffer
    (setq-local char-width-table (copy-sequence char-width-table))
    (set-char-table-range char-width-table ?… 2)
    (set-char-table-range char-width-table ?│ 2)
    (should (equal (herdrel-agents--truncate "abc" 1) "."))
    (should (equal (herdrel-agents--truncate "abc" 2) "…"))
    (let* ((herdrel-agents-columns '((cwd 24) address title))
           (columns (herdrel-agents--parse-columns))
           (rec '(:address "t3" :cwd "…nfig/emacs/elpa/herdrel" :title "fix"))
           (row (herdrel-agents--cells columns rec "idle" nil nil nil nil))
           (layout (herdrel-agents--layout columns 80)))
      (herdrel-agents--print-entry layout)
      (herdrel-agents--print-entry layout "t3" row)
      (goto-char (point-min))
      (should (search-forward "…nfig/emacs/elpa/herd… " nil t))
      (goto-char (point-min))
      (dotimes (_ 2)
        (search-forward "│")
        (should (equal (get-text-property (- (point) 2) 'display)
                       '(space :align-to 25)))
        (forward-line 1)))))

(ert-deftest herdrel-columns-wide-pin ()
  (with-temp-buffer
    (let ((char-width-table (copy-sequence char-width-table))
          (rec '(:address "t1" :title "test" :labels (:herdr.pinned "1"))))
      (set-char-table-range char-width-table ?★ 2)
      (dolist (spec '(pin (pin 1 2) (pin 1)))
        (let ((herdrel-agents-columns (list spec 'title)))
          (should (equal (herdrel-test--column-row rec "idle" 80)
                         (if (equal spec '(pin 1)) "* │ test" "★ │ test"))))))))

(ert-deftest herdrel-columns-helper-tree-indentation ()
  (let ((families (make-hash-table :test #'equal))
        (listed (make-hash-table :test #'equal)))
    (puthash "p" '((:address "a") (:address "b")) families)
    (puthash "a" '((:address "aa")) families)
    (puthash "b" '((:address "bb")) families)
    (dolist (width '(1 2))
      (let ((char-width-table (copy-sequence char-width-table)))
        (dolist (char '(?└ ?├ ?─ ?│))
          (set-char-table-range char-width-table char width))
        (let* ((rows (herdrel-agents--build-helpers "p" families listed))
               (prefixes (mapcar #'caddr rows))
               (step (string-width "├─ ")))
          (should (equal (mapcar #'string-width prefixes)
                         (list step (* 2 step) step (* 2 step))))
          (should (string-prefix-p "│" (nth 1 prefixes)))
          (should (string-prefix-p " " (nth 3 prefixes))))))))

(ert-deftest herdrel-columns-singleton-is-automatic ()
  (let ((herdrel-agents-columns '((cwd)))
        (rec '(:address "t1" :cwd "/src/project")))
    (cl-letf (((symbol-function 'cwd) (lambda (_) "unexpected formatter")))
      (should (equal (herdrel-test--column-row rec "idle" 80)
                     "/src/project")))))

(ert-deftest herdrel-columns-follow-window-splits ()
  (let ((herdrel--state (herdrel-state-create))
        (herdrel--doc nil)
        (herdrel--conn nil)
        (herdrel-agents--changed (make-hash-table :test #'equal))
        (herdrel-agents-columns '((title 10 1000 upcase) address)))
    (puthash "t1" (list :address "t1" :state "live"
                        :title (make-string 1000 ?x))
             (herdrel-state-terminals herdrel--state))
    (setf (herdrel-state-order herdrel--state) '("t1"))
    (save-window-excursion
      (with-temp-buffer
        (herdrel-agents-mode)
        (setq herdrel-agents--show-all t)
        (set-window-buffer (selected-window) (current-buffer))
        (cl-flet ((check-row ()
                    (herdrel-agents--on-pre-redisplay (selected-window))
                    (goto-char
                     (herdrel-agents--find-prop 'herdrel-address "t1"))
                    (let ((line (herdrel-test--visible-line)))
                      (should (string-match-p "X+… │ t1$" line))
                      (should (= (+ 2 (string-width line))
                                 (1- (window-body-width)))))))
          (check-row)
          (let ((other (split-window-right)))
            (check-row)
            (delete-window other)
            (check-row)))))))

(ert-deftest herdrel-columns-align-across-sections-and-resize ()
  (let ((herdrel--state (herdrel-state-create))
        (herdrel--doc nil)
        (herdrel--conn nil)
        (herdrel-agents--changed (make-hash-table :test #'equal))
        (herdrel-agents-columns (append herdrel-agents-columns '(title)))
        (width 56))
    (dolist (rec (list (list :address "t1" :state "live" :name "中文"
                             :labels '(:herdrel.group "ops") :cwd "/src/herdrel"
                             :status '(:state "working" :app "claude")
                             :title (concat "Shell" (make-string 85 ?x)))
                       '(:address "apmprod/t7" :state "live" :cwd "/tmp"
                                  :foreground (:name "zsh") :title "Shell")))
      (puthash (plist-get rec :address) rec
               (herdrel-state-terminals herdrel--state)))
    (setf (herdrel-state-order herdrel--state) '("t1" "apmprod/t7"))
    (with-temp-buffer
      (herdrel-agents-mode)
      (setq herdrel-agents--show-all t)
      (cl-letf (((symbol-function 'herdrel-agents--width) (lambda () width)))
        (dolist (size '(56 80 160 180))
          (setq width size)
          (herdrel-agents--on-pre-redisplay nil)
          (let (starts)
            (dolist (addr '("t1" "apmprod/t7"))
              (goto-char (herdrel-agents--find-prop 'herdrel-address addr))
              (should (eq (key-binding (kbd "S")) #'herdrel-send))
              (should (eq (key-binding (kbd "g")) #'herdrel-ui--agents-refresh))
              (should (equal (tabulated-list-get-id) addr))
              (let ((line (herdrel-test--visible-line)))
                (should (<= (string-width line) size))
                (should (string-match-p addr line))
                (when (and (= size 56) (equal addr "t1"))
                  (should (string-suffix-p "…" line)))
                (should (string-match "│ *\\(Sh\\)" line))
                (push (string-width (substring line 0 (match-beginning 1)))
                      starts)))
            (should (= (car starts) (cadr starts)))))
        (should (string-match-p (make-string 85 ?x) (buffer-string)))))))

(ert-deftest herdrel-columns-one-shared-header ()
  (let ((herdrel--state (herdrel-state-create))
        (herdrel--conn nil)
        (herdrel--doc nil)
        (herdrel-agents--changed (make-hash-table :test #'equal))
        (herdrel-agents-default-sort 'machine)
        (herdrel-agents-columns '(address title))
        (herdrel-agents-fold nil))
    (dolist (addr '("t1" "box/t2"))
      (puthash addr (list :address addr :state "live" :title "before")
               (herdrel-state-terminals herdrel--state)))
    (setf (herdrel-state-order herdrel--state) '("t1" "box/t2"))
    (with-temp-buffer
      (herdrel-agents-mode)
      (setq herdrel-agents--show-all t)
      (herdrel-agents--render)
      (should (derived-mode-p 'special-mode))
      (should-not (derived-mode-p 'tabulated-list-mode))
      (should-not tabulated-list-format)
      (should (equal (get-text-property (point) 'herdrel-agents-section)
                     "local"))
      (cl-flet ((check-header (text)
                  (save-excursion
                    (goto-char (point-min))
                    (should (= (count-matches "Title") 1))
                    (should (equal (herdrel-test--visible-line) text))
                    (should (get-text-property (point)
                                               'herdrel-agents-column-header))
                    (should-not (tabulated-list-get-entry))
                    (should-not (tabulated-list-get-id))))
                (check-row (addr)
                  (save-excursion
                    (goto-char
                     (herdrel-agents--find-prop 'herdrel-address addr))
                    (should (equal addr (tabulated-list-get-id)))
                    (should (equal (aref (tabulated-list-get-entry) 0) addr))
                    (forward-line -1)
                    (should (get-text-property (point)
                                               'herdrel-agents-section)))))
        (check-header "Addr   │ Title")
        (check-row "t1")
        (check-row "box/t2")
        (goto-char
         (herdrel-agents--find-prop 'herdrel-agents-section "machine-box"))
        (should-not (tabulated-list-get-id))
        (herdrel-ui--agents-toggle-fold)
        (check-header "Addr │ Title")
        (should-not (herdrel-agents--find-prop 'herdrel-address "box/t2"))
        (should (herdrel-agents--find-prop 'herdrel-address "t1"))
        (goto-char (herdrel-agents--find-prop 'herdrel-agents-section "local"))
        (herdrel-ui--agents-toggle-fold)
        (should-not (string-match-p "Title" (buffer-string)))
        (herdrel-ui--agents-toggle-fold)
        (check-header "Addr │ Title")
        (goto-char
         (herdrel-agents--find-prop 'herdrel-agents-section "machine-box"))
        (let ((rec (herdrel-state-terminal herdrel--state "box/t2")))
          (setf (plist-get rec :title) "after"))
        (herdrel-ui--agents-toggle-fold)
        (revert-buffer nil t)
        (check-header "Addr   │ Title")
        (check-row "box/t2")
        (should (string-match-p "after" (buffer-string)))))))

(ert-deftest herdrel-fields-fallbacks-and-shared-order ()
  (let* ((herdrel--doc nil)
         (rec '(:address "box/t7" :name "core" :title "live" :template "codex"
                         :labels (:herdrel.name "alias" :herdrel.group "dev")
                         :status (:app "claude") :cwd "/launch"
                         :foreground (:name "zsh" :cwd "/work")))
         (herdrel-agents-columns '(machine name title cwd-name))
         (herdrel-vt-buffer-name-fields herdrel-agents-columns))
    (should (equal (herdrel-vt-format-buffer-name "box/t7" rec)
                   "*herdrel: box · alias · live · work*"))
    (should (equal (herdrel-test--column-row rec "working" 80)
                   "box     │ alias │ live  │ work"))
    (should (equal (herdrel-terminal-field rec 'agent) "claude"))
    (should (equal (herdrel-terminal-field
                    '(:status (:app "") :argv ["codex"]) 'agent)
                   "Codex"))
    (should (equal (herdrel-terminal-field '(:foreground (:name "zsh")) 'agent)
                   "zsh"))
    (should (equal (herdrel-terminal-field rec 'program) "Claude Code"))
    (should (equal (herdrel-terminal-field rec 'process) "zsh"))
    (should (equal (herdrel-terminal-field
                    '(:name "core" :labels (:herdrel.name "")) 'name)
                   "core"))
    (should-not (herdrel-terminal-field '(:title "live") 'name))
    (should (equal (herdrel-terminal-field
                    '(:foreground (:cwd "") :cwd "/start") 'cwd)
                   "/start"))
    (let ((herdrel-vt-buffer-name-fields '(group name agent address)))
      (should (equal (herdrel-vt-format-buffer-name "box/t7" rec)
                     "*herdrel: dev · alias · claude (box/t7)*")))))

(ert-deftest herdrel-buffer-name-group-is-opt-in ()
  (let ((herdrel--doc '(:groups [(:name "backend" :terminals ["box/t7"])]))
        (rec '(:address "box/t7" :name "API" :argv ["zsh"])))
    (should (equal herdrel-vt-buffer-name-fields '(name program address)))
    (should (equal (herdrel-vt-format-buffer-name "box/t7" rec)
                   "*herdrel: API · zsh (box/t7)*"))
    (let ((herdrel-vt-buffer-name-fields '(group name program address)))
      (should (equal (herdrel-vt-format-buffer-name "box/t7" rec)
                     "*herdrel: backend · API · zsh (box/t7)*"))
      (should (equal (herdrel-vt-format-buffer-name "t8" '(:argv ["zsh"]))
                     "*herdrel: zsh (t8)*")))))

(ert-deftest herdrel-fields-follow-doc-title-and-manual-rename ()
  (let* ((herdrel--state (herdrel-state-create))
         (herdrel--doc nil)
         (herdrel--doc-version 0)
         (herdrel--buffers (make-hash-table :test #'equal))
         (herdrel-vt-buffer-name-fields '(group title address))
         (rec '(:address "t9" :title "first")))
    (with-temp-buffer
      (setq-local herdrel-vt--address "t9")
      (puthash "t9" (current-buffer) herdrel--buffers)
      (puthash "t9" rec (herdrel-state-terminals herdrel--state))
      (cl-letf (((symbol-function 'herdrel--schedule-ui-refresh) #'ignore))
        (herdrel--cache-doc
         '(:value (:groups [(:name "dev" :terminals ["t9"])])))
        (should (equal (buffer-name) "*herdrel: dev · first (t9)*"))
        (herdrel--on-state-change herdrel--state 'event
                                  '(:type "title" :terminal "t9"
                                    :_record (:address "t9" :title "second")))
        (should (equal (buffer-name) "*herdrel: dev · second (t9)*"))
        (rename-buffer "manual-rename-t9")
        (herdrel--cache-doc '(:value (:groups [])))
        (should (equal (buffer-name) "manual-rename-t9"))))))

(ert-deftest herdrel-fields-stable-duplicate-buffer-names ()
  (let ((herdrel-vt-buffer-name-fields '(program))
        (rec '(:address "t2" :foreground (:name "zsh"))))
    (with-temp-buffer
      (rename-buffer "*herdrel: zsh*" t)
      (with-temp-buffer
        (setq-local herdrel-vt--address "t2")
        (herdrel-vt-sync-buffer-name (current-buffer) rec)
        (let ((assigned (buffer-name)))
          (should-not (equal assigned "*herdrel: zsh*"))
          (herdrel-vt-sync-buffer-name (current-buffer) rec)
          (should (equal assigned (buffer-name))))))))

(ert-deftest herdrel-buffer-name-function-override-and-fallback ()
  (let* ((herdrel--doc nil)
         (herdrel-vt-buffer-name-fields '(name address))
         (herdrel-vt-buffer-name-format "<%s>")
         (herdrel-vt-buffer-name-function
          (lambda (address record)
            (when-let* ((group (herdrel-terminal-field record 'group)))
              (format "[%s] %s (%s)"
                      group (herdrel-terminal-field record 'program)
                      address)))))
    (should (equal (herdrel-vt-format-buffer-name
                    "box/t7"
                    '(:labels (:herdrel.group "backend") :argv ["zsh"]))
                   "[backend] zsh (box/t7)"))
    (should (equal (herdrel-vt-format-buffer-name "t1" '(:name "API"))
                   "<API (t1)>"))
    (should (equal (herdrel-vt-format-buffer-name "t1") "<t1>"))
    (let ((herdrel-vt-buffer-name-function
           (lambda (&rest _) (error "broken user function"))))
      (should (equal (herdrel-vt-format-buffer-name "t1" '(:name "API"))
                     "<API (t1)>")))))

(ert-deftest herdrel-buffer-name-function-follows-group-and-title ()
  (let* ((herdrel--state (herdrel-state-create))
         (herdrel--doc nil)
         (herdrel--doc-version 0)
         (herdrel--buffers (make-hash-table :test #'equal))
         (herdrel-vt-buffer-name-fields '(address))
         (herdrel-vt-buffer-name-function
          (lambda (_addr record)
            (format "%s/%s" (herdrel-terminal-field record 'group)
                    (herdrel-terminal-field record 'title)))))
    (with-temp-buffer
      (setq-local herdrel-vt--address "t9")
      (puthash "t9" (current-buffer) herdrel--buffers)
      (puthash "t9" '(:address "t9" :title "one")
               (herdrel-state-terminals herdrel--state))
      (cl-letf (((symbol-function 'herdrel--schedule-ui-refresh) #'ignore))
        (herdrel--cache-doc
         '(:value (:groups [(:name "ops" :terminals ["t9"])])))
        (should (equal (buffer-name) "ops/one"))
        (herdrel--on-state-change herdrel--state 'event
                                  '(:type "title" :terminal "t9"
                                    :_record (:address "t9" :title "two")))
        (should (equal (buffer-name) "ops/two"))
        (rename-buffer "manual-custom-t9")
        (herdrel--cache-doc '(:value (:groups [])))
        (should (equal (buffer-name) "manual-custom-t9"))))))

(provide 'herdrel-columns-test)
;;; herdrel-columns-test.el ends here
