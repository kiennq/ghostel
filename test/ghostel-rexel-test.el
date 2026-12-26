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

(ert-deftest ghostel-rexel-test-attach-offers-individual-blocks ()
  "The attach picker lists terminal blocks only, with the focused one first."
  (let* ((view
          `((active_window_id . "tab")
            (windows
             ((window_id . "tab")
              (focused_block_id . "block-2")
              (layers
               ((kind . "tiled")
                (blocks
                 ((block_id . "block-1") (creator_name . ,rexel--terminal-creator))
                 ((block_id . "block-2") (creator_name . ,rexel--terminal-creator)))))))))
         (choices (rexel--attach-choices view nil '(("tab" . 1)))))
    (should (equal (mapcar #'cdr choices) '((block . "block-2") (block . "block-1"))))))

(ert-deftest ghostel-rexel-test-websocket-request-targets ()
  "Control and terminal upgrades keep the endpoint's reverse proxy path."
  (let ((rexel--ws-connections nil)
        requests)
    (cl-letf (((symbol-function 'rexel--ensure-native-module) #'ignore)
              ((symbol-function 'ghostel-open-connection)
               (lambda (&rest args)
                 (push args requests)
                 (if (plist-get args :terminal) 2 1))))
      (dolist (case '(("http://127.0.0.1:7297/proxy/rex" "/proxy/rex"
                       (:tcp "127.0.0.1" 7297))
                      ("npipe:////./pipe/rex" "" (:named-pipe "\\\\.\\pipe\\rex"))))
        (pcase-let ((`(,server ,prefix ,endpoint) case))
          (setq requests nil)
          (let* ((ws (rexel--ws-open server "/api/control" "rex.control.v1" nil nil nil))
                 (message (car requests)))
            (funcall (plist-get message :on-open) 1)
            (funcall (plist-get message :on-close) 1 1000 "")
            (should (= (rexel--ws-close-status ws) 1000)))
          (with-temp-buffer
            (setq rexel--conn (rexel--make-conn :endpoint server)
                  rexel--stream (rexel--make-stream))
            (rexel--open-stream "hello"))
          (pcase-let ((`(,terminal ,message) requests))
            (should (equal (plist-get message :endpoint) endpoint))
            (should (equal (plist-get terminal :endpoint) endpoint))
            (should (equal (plist-get message :framing)
                           (list :websocket :protocol "rex.control.v1"
                                 :path (concat prefix "/api/control") :host nil)))
            (should (bufferp (plist-get terminal :terminal)))
            (should (equal (plist-get terminal :framing)
                           (list :websocket :path (concat prefix "/api/data")
                                 :protocol "rex.data.terminal.v1" :host nil
                                 :no-reply t)))
            (should (equal (plist-get terminal :hello) "hello"))))))))

(ert-deftest ghostel-rexel-test-terminal-ack-rechecks-stream ()
  "A terminal callback acknowledges only the stream it actually handled."
  (with-temp-buffer
    (let ((buffer (current-buffer))
          (stream (rexel--make-stream))
          (token (list nil))
          acks)
      (setq rexel--stream stream
            rexel--data-state 'snapshot)
      (setf (rexel--stream-native-token stream) token)
      (cl-letf (((symbol-function 'ghostel-connection-ack)
                 (lambda (&rest args) (push (cons (current-buffer) args) acks))))
        (with-temp-buffer
          (let ((other (current-buffer)))
            (funcall (rexel--stream-callback
                      buffer stream token
                      (lambda ()
                        (set-buffer other)
                        '("marker" . "tail"))
                      'message)
                     42)))
        (funcall (rexel--stream-callback
                  buffer stream token (lambda () (setq rexel--stream nil)) 'control)
                 42)
        (should (equal acks (list (list buffer 42 "marker" "tail"))))))))

(ert-deftest ghostel-rexel-test-disconnect-interactive ()
  "Interactive `rexel-disconnect' picks active or stuck hosts and errors if none."
  (should (commandp 'rexel-disconnect))
  (let ((rexel--conns nil))
    (should-error (call-interactively #'rexel-disconnect) :type 'user-error)
    (should-not (rexel-disconnect nil)))
  (let* ((local (rexel--make-conn :host nil :forwarding "ssh://local"))
         (remote (rexel--make-conn :host "devbox"))
         (rexel--conns (list local))
         disconnected)
    (cl-letf (((symbol-function 'rexel--disconnect)
               (lambda (conn) (push conn disconnected))))
      (call-interactively #'rexel-disconnect)
      (should (equal disconnected (list local))))
    (setq rexel--conns (list local remote)
          disconnected nil)
    (with-temp-buffer
      (setq rexel--conn remote)
      (let (seen-prompt seen-default)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (prompt _table &optional _pred _req _init _hist def)
                     (setq seen-prompt prompt seen-default def)
                     "this machine"))
                  ((symbol-function 'rexel--disconnect)
                   (lambda (conn) (push conn disconnected))))
          (call-interactively #'rexel-disconnect)
          (should (equal seen-default "devbox"))
          (should (string-match-p "devbox" seen-prompt))
          (should (equal disconnected (list local))))))))

(provide 'ghostel-rexel-test)
;;; ghostel-rexel-test.el ends here
