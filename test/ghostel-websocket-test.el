;;; ghostel-websocket-test.el --- Generic native connection tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise the public generic raw connection API over TCP and Windows pipes.

;;; Code:

(require 'ghostel-test-helpers)

(declare-function ghostel-open-connection "ghostel")
(declare-function ghostel-connection-send "ghostel")
(declare-function ghostel-connection-close "ghostel")

(ert-deftest ghostel-test-generic-connection-tcp ()
  "A native TCP WebSocket connection delivers typed events."
  :tags '(native)
  (let* (server
         (server-buffer (generate-new-buffer " *ghostel-generic-tcp-server*"))
         opened messages)
    (unwind-protect
        (progn
          (setq server
                (make-process
                 :name "ghostel-test-generic-tcp-server"
                 :buffer server-buffer
                 :noquery t :sentinel #'ignore :connection-type 'pipe
                 :command
                 (list (ghostel-test--python) "-u"
                       (expand-file-name "generic_websocket.py"
                                         (ghostel-test--fixture-directory)))))
          (ghostel-test--wait-until
           (lambda ()
             (with-current-buffer server-buffer
               (goto-char (point-min))
               (looking-at "[0-9]+\r?\n")))
           server 5)
          (let* ((port (with-current-buffer server-buffer
                         (goto-char (point-min))
                         (string-to-number
                          (buffer-substring (point) (line-end-position)))))
                 (token
                  (ghostel-open-connection
                   :endpoint (list :tcp "127.0.0.1" port)
                   :path "/api/control"
                   :protocol "rex.control.v1"
                   :on-open (lambda (_connection)
                              (setq opened t))
                   :on-message (lambda (connection opcode payload)
                                 (push (cons opcode payload) messages)
                                 (when (and (= opcode 1)
                                            (equal payload "hello"))
                                   (ghostel-connection-send connection 2 "outbound"))))))
            (should (integerp token))
            (ghostel-test--wait-until (lambda () opened) nil 5)
            (ghostel-test--wait-until
             (lambda () (>= (length messages) 2))
             nil 5)
            (ghostel-connection-close token 1000 "done")
            (ghostel-test--wait-until
             (lambda () (not (process-live-p server)))
             nil 10)))
      (when (process-live-p server)
        (delete-process server))
      (kill-buffer server-buffer))))

(ert-deftest ghostel-test-generic-connection-api-no-public-codec ()
  "Public Elisp exposes tokens and never starts or feeds a public codec."
  :tags '(native)
  (should-not (fboundp 'ghostel-websocket-start))
  (should-not (fboundp 'ghostel-websocket-feed))
  (should-not (fboundp 'ghostel-websocket-encode))
  (should-not (fboundp 'ghostel-open-terminal-stream))
  (should-not (fboundp 'ghostel-open-terminal-stream-over))
  (should-not (fboundp 'ghostel-close-terminal-stream))
  (should-not (ghostel-connection-close 999999 1000 "already closed"))
  (should-not (ghostel-terminal-close 999999)))

(ert-deftest ghostel-test-generic-connection-named-pipe ()
  "A Windows named-pipe WebSocket connection opens and closes."
  :tags '(native windows)
  (unless (eq system-type 'windows-nt)
    (ert-skip "Windows named pipes are unavailable"))
  (let* (server
         (server-buffer (generate-new-buffer " *ghostel-generic-pipe-server*"))
         opened binary echo closed)
    (unwind-protect
        (progn
          (setq server
                (make-process
                 :name "ghostel-test-generic-pipe-server"
                 :buffer server-buffer
                 :noquery t :sentinel #'ignore :connection-type 'pipe
                 :command
                 (list (ghostel-test--python) "-u"
                       (expand-file-name "named_pipe_websocket.py"
                                         (ghostel-test--fixture-directory)))))
          (ghostel-test--wait-until
           (lambda ()
             (with-current-buffer server-buffer
               (goto-char (point-min))
               (> (buffer-size) 0)))
           server 5)
          (let* ((name (with-current-buffer server-buffer
                         (goto-char (point-min))
                         (buffer-substring (point) (line-end-position))))
                 (token
                  (ghostel-open-connection
                   :endpoint (list :named-pipe name)
                   :path "/api/named"
                   :protocol "rex.named.v1"
                   :on-open (lambda (connection)
                              (setq opened t)
                              (ghostel-connection-send connection 1 "pipe-hello"))
                   :on-message (lambda (_connection opcode payload)
                                 (when (= opcode 2)
                                   (if binary
                                       (setq echo payload)
                                     (setq binary payload))))
                   :on-close (lambda (_connection status reason)
                               (setq closed (cons status reason))))))
            (should (integerp token))
            (ghostel-test--wait-until (lambda () opened) nil 5)
            (ghostel-test--wait-until (lambda () binary) nil 5)
            (should (equal binary "pipe-ready"))
            (ghostel-test--wait-until (lambda () echo) nil 5)
            (should (equal echo "pipe-echo"))
            (ghostel-connection-close token 1000 "done")
            (ghostel-test--wait-until
             (lambda () (not (process-live-p server)))
             nil 5)))
      (when (process-live-p server)
        (delete-process server))
      (kill-buffer server-buffer))))

(ert-deftest ghostel-test-generic-connection-token-routing-across-reload ()
  "Raw connection tokens keep routing to the native handle after reload."
  :tags '(native)
  (let* (server
         (server-buffer (generate-new-buffer " *ghostel-generic-reload-server*"))
         opened messages)
    (unwind-protect
        (progn
          (setq server
                (make-process
                 :name "ghostel-test-generic-reload-server"
                 :buffer server-buffer
                 :noquery t :sentinel #'ignore :connection-type 'pipe
                 :command
                 (list (ghostel-test--python) "-u"
                       (expand-file-name "generic_websocket.py"
                                         (ghostel-test--fixture-directory)))))
          (ghostel-test--wait-until
           (lambda ()
             (with-current-buffer server-buffer
               (goto-char (point-min))
               (looking-at "[0-9]+\r?\n")))
           server 5)
          (let* ((port (with-current-buffer server-buffer
                         (goto-char (point-min))
                         (string-to-number
                          (buffer-substring (point) (line-end-position)))))
                 (token
                  (ghostel-open-connection
                   :endpoint (list :tcp "127.0.0.1" port)
                   :path "/api/control"
                   :protocol "rex.control.v1"
                   :on-open (lambda (_connection) (setq opened t))
                   :on-message (lambda (_connection opcode payload)
                                 (push (cons opcode payload) messages)))))
            (should (integerp token))
            (ghostel-test--wait-until (lambda () opened) nil 5)
            (ghostel-test--wait-until
             (lambda () (>= (length messages) 2))
             nil 5)
            (let ((old-handle (gethash token ghostel--connection-handles)))
              (should (user-ptrp old-handle))
              (ghostel-reload-module)
              (should (eq old-handle
                          (gethash token ghostel--connection-handles)))
              (should (ghostel-connection-send token 2 "outbound"))
              (ghostel-connection-close token 1000 "done")
              (ghostel-test--wait-until
               (lambda () (not (process-live-p server)))
               nil 10))))
      (when (process-live-p server)
        (delete-process server))
      (kill-buffer server-buffer))))

(provide 'ghostel-websocket-test)
;;; ghostel-websocket-test.el ends here
