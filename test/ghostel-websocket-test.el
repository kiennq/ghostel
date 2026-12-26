;;; ghostel-websocket-test.el --- Generic native connection tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise the public generic raw connection API over TCP and Windows pipes.

;;; Code:

(require 'ghostel-test-helpers)

(declare-function ghostel-open-connection "ghostel")
(declare-function ghostel-connection-send "ghostel")
(declare-function ghostel-connection-close "ghostel")

(defconst ghostel-test--idle-send-sample-count 3)
(defconst ghostel-test--idle-send-latency-limit-ms 100.0)

(defun ghostel-test--measure-generic-connection-idle-send-latency
    (endpoint path protocol)
  "Measure idle and back-to-back send-to-echo round trips on ENDPOINT.
PATH and PROTOCOL select the WebSocket fixture.  Return an alist of
latencies in milliseconds, measured at the Emacs on-message callback."
  (let (opened ready received received-at idle-latencies immediate-latencies token)
    (unwind-protect
        (progn
          (setq token
                (ghostel-open-connection
                 :endpoint endpoint
                 :framing (list :websocket :path path :protocol protocol)
                 :on-open (lambda (_connection)
                            (setq opened t))
                 :on-message
                 (lambda (_connection opcode payload)
                   (cond
                    ((and (= opcode 1)
                          (equal payload "idle-ready"))
                     (setq ready t))
                    ((= opcode 2)
                     (setq received payload
                           received-at (float-time)))))))
          (should (integerp token))
          (ghostel-test--wait-until (lambda () opened) nil 5)
          (ghostel-test--wait-until (lambda () ready) nil 5)
          (dotimes (index (* 2 ghostel-test--idle-send-sample-count))
            (when (< index ghostel-test--idle-send-sample-count)
              (sleep-for 0.1))
            (let* ((payload (format "idle-latency-%d" (1+ index)))
                   (started (float-time)))
              (setq received nil
                    received-at nil)
              (should (ghostel-connection-send token payload))
              (ghostel-test--wait-until
               (lambda () (equal received payload))
               nil 2)
              (let ((latency (* (- received-at started) 1000.0)))
                (if (< index ghostel-test--idle-send-sample-count)
                    (push latency idle-latencies)
                  (push latency immediate-latencies)))))
          (ghostel-connection-close token 1000 "done")
          (setq token nil)
          (list (cons "idle" (nreverse idle-latencies))
                (cons "back-to-back" (nreverse immediate-latencies))))
      (when (integerp token)
        (ignore-errors (ghostel-connection-close token 1000 "done"))))))

(defun ghostel-test--assert-generic-connection-idle-send-latency
    (transport latencies)
  "Assert each phase's median in LATENCIES is below the native send limit.
TRANSPORT names the connection in a focused ERT failure."
  (dolist (phase latencies)
    (let* ((ordered (sort (copy-sequence (cdr phase)) #'<))
           (median (nth (/ (length ordered) 2) ordered))
           (samples
            (mapconcat (lambda (latency) (format "%.1f" latency))
                       (cdr phase) ", ")))
      (message "%s %s-send samples: %s ms (median %.1f ms)"
               transport (car phase) samples median)
      (unless (< median ghostel-test--idle-send-latency-limit-ms)
        (ert-fail
         (format
          "%s %s send median %.1f ms exceeds %.1f ms; samples: %s ms"
          transport (car phase) median ghostel-test--idle-send-latency-limit-ms
          samples))))))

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
                   :framing '(:websocket :path "/api/control" :protocol "rex.control.v1")
                   :on-open (lambda (_connection)
                              (setq opened t))
                   :on-message (lambda (connection opcode payload)
                                 (push (cons opcode payload) messages)
                                 (when (and (= opcode 1)
                                            (equal payload "hello"))
                                   (ghostel-connection-send connection "outbound"))))))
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

(ert-deftest ghostel-test-generic-connection-tcp-idle-send-latency ()
  "Native TCP wakes idle and back-to-back receives when a send is queued.
Regression: polling sends every 250ms makes this round trip 243-253ms."
  :tags '(native)
  (let* (server
         (server-buffer
          (generate-new-buffer " *ghostel-generic-tcp-echo-server*"))
         latencies)
    (unwind-protect
        (progn
          (setq server
                (make-process
                 :name "ghostel-test-generic-tcp-echo-server"
                 :buffer server-buffer
                 :noquery t :sentinel #'ignore :connection-type 'pipe
                 :command
                 (list (ghostel-test--python) "-u"
                       (expand-file-name "native_websocket_echo.py"
                                         (ghostel-test--fixture-directory))
                       "--tcp")))
          (ghostel-test--wait-until
           (lambda ()
             (with-current-buffer server-buffer
               (goto-char (point-min))
               (looking-at "[0-9]+\r?\n")))
           server 5)
          (let ((port
                 (with-current-buffer server-buffer
                   (goto-char (point-min))
                   (string-to-number
                    (buffer-substring (point) (line-end-position))))))
            (setq latencies
                  (ghostel-test--measure-generic-connection-idle-send-latency
                   (list :tcp "127.0.0.1" port)
                   "/api/echo-tcp"
                   "rex.echo.tcp.v1"))
            (ghostel-test--assert-generic-connection-idle-send-latency
             "native TCP" latencies)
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
  (should-not (fboundp 'ghostel-open-terminal))
  (should-not (fboundp 'ghostel-close-terminal-stream))
  (should-not (ghostel-connection-close 999999 1000 "already closed")))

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
                   :framing '(:websocket :path "/api/named" :protocol "rex.named.v1")
                   :on-open (lambda (connection)
                              (setq opened t)
                              (ghostel-connection-send connection "pipe-hello" '(:opcode 1)))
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

(ert-deftest ghostel-test-generic-connection-named-pipe-idle-send-latency ()
  "Native Windows pipe wakes idle and back-to-back receives on send.
Regression: polling sends every 250ms makes this round trip 252-255ms."
  :tags '(native windows)
  (unless (eq system-type 'windows-nt)
    (ert-skip "Windows named pipes are unavailable"))
  (let* (server
         (server-buffer
          (generate-new-buffer " *ghostel-generic-pipe-echo-server*"))
         latencies)
    (unwind-protect
        (progn
          (setq server
                (make-process
                 :name "ghostel-test-generic-pipe-echo-server"
                 :buffer server-buffer
                 :noquery t :sentinel #'ignore :connection-type 'pipe
                 :command
                 (list (ghostel-test--python) "-u"
                       (expand-file-name "native_websocket_echo.py"
                                         (ghostel-test--fixture-directory))
                       "--named-pipe")))
          (ghostel-test--wait-until
           (lambda ()
             (with-current-buffer server-buffer
               (goto-char (point-min))
               (looking-at ".+\r?\n")))
           server 5)
          (let ((name
                 (with-current-buffer server-buffer
                   (goto-char (point-min))
                   (buffer-substring (point) (line-end-position)))))
            (setq latencies
                  (ghostel-test--measure-generic-connection-idle-send-latency
                   (list :named-pipe name)
                   "/api/echo-named"
                   "rex.echo.named.v1"))
            (ghostel-test--assert-generic-connection-idle-send-latency
             "native Windows named pipe" latencies)
            (ghostel-test--wait-until
             (lambda () (not (process-live-p server)))
             nil 10)))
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
                   :framing '(:websocket :path "/api/control" :protocol "rex.control.v1")
                   :on-open (lambda (_connection) (setq opened t))
                   :on-message (lambda (_connection opcode payload)
                                 (push (cons opcode payload) messages)))))
            (should (integerp token))
            (ghostel-test--wait-until (lambda () opened) nil 5)
            (ghostel-test--wait-until
             (lambda () (>= (length messages) 2))
             nil 5)
            (let* ((pipe (ghostel--connection-pipe token))
                   (old-handle (process-get pipe 'ghostel--connection-handle)))
              (should (user-ptrp old-handle))
              (ghostel-reload-module)
              (should (eq old-handle
                          (process-get (ghostel--connection-pipe token)
                                       'ghostel--connection-handle)))
              (should (ghostel-connection-send token "outbound"))
              (ghostel-connection-close token 1000 "done")
              (ghostel-test--wait-until
               (lambda () (not (process-live-p server)))
               nil 10))))
      (when (process-live-p server)
        (delete-process server))
      (kill-buffer server-buffer))))

(provide 'ghostel-websocket-test)
;;; ghostel-websocket-test.el ends here
