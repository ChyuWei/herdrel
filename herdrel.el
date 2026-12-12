;;; herdrel.el --- Native Emacs frontend for Herdr Core -*- lexical-binding: t; -*-

;; Copyright (C) 2026
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: ChyuWei
;; Version: 0.1.0
;; URL: https://github.com/ChyuWei/herdrel
;; Keywords: terminals, tools, processes
;; Package-Requires: ((emacs "28.1") (ghostel "0.65.0"))

;;; Commentary:

;; Native Emacs frontend for Herdr Core (`hc connect').
;;
;; This top-level entry point loads the full `herdrel' package:
;; - `herdrel-session': Core connection, event state, groups, and RPC APIs
;; - `herdrel-ui': terminal/machine list buffers, completion, and menus
;; - `herdrel-extras': compose, `project.el', bookmarks/desktop, mode-line,
;;   TRAMP, file upload, and optional Evil integration
;;
;; Autoloaded commands in `herdrel-session', `herdrel-ui', and
;; `herdrel-extras' can also be invoked independently without loading this
;; umbrella file first.

;;; Code:

(require 'herdrel-session)
(require 'herdrel-ui)
(require 'herdrel-extras)

(provide 'herdrel)
;;; herdrel.el ends here
