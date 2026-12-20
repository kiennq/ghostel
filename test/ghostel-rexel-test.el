;;; ghostel-rexel-test.el --- Vendored Rexel extension tests -*- lexical-binding: t; -*-

;;; Commentary:

;; Verify the vendored package loads from the Ghostel extension directory.

;;; Code:

(require 'ert)
(require 'ghostel)

(add-to-list 'load-path
             (expand-file-name "../extensions/rexel"
                               (file-name-directory (or load-file-name
                                                        buffer-file-name))))
(require 'rexel)
(require 'rexel-project)

(ert-deftest ghostel-rexel-test-vendored-package-loads ()
  "The vendored Rexel package and project integration load."
  (should (featurep 'rexel))
  (should (featurep 'rexel-project))
  (should (fboundp 'rexel-attach))
  (should (fboundp 'rexel-new-session)))

(ert-deftest ghostel-rexel-test-vendored-endpoints ()
  "The vendored package maps named pipes and plain TCP to Ghostel."
  (should (equal '(:named-pipe "\\\\.\\pipe\\rexel")
                 (rexel--ghostel-endpoint "npipe:////./pipe/rexel")))
  (should (equal '(:tcp "127.0.0.1" 7297)
                 (rexel--ghostel-endpoint "http://127.0.0.1:7297"))))

(provide 'ghostel-rexel-test)
;;; ghostel-rexel-test.el ends here
