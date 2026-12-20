;;; ghostel-connection-test.el --- Generic raw and line connection tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Focused native tests for raw bytes, line framing, process pipes and fed bytes.

;;; Code:

(require 'ghostel-test-helpers)

(declare-function ghostel-open-connection "ghostel")
(declare-function ghostel-connection-send "ghostel")
(declare-function ghostel-connection-feed "ghostel")
(declare-function ghostel-connection-close "ghostel")
(declare-function ghostel-terminal-ack "ghostel")
(declare-function ghostel-terminal-close "ghostel")

(ert-deftest ghostel-test-generic-raw-tcp-and-send ()
  "A native raw TCP connection delivers bytes and generic send."
  :tags '(native)
  (let* (server
         (server-buffer (generate-new-buffer " *ghostel-generic-raw-server*"))
         opened data)
    (unwind-protect
        (progn
          (setq server
                (make-process
                 :name "ghostel-test-generic-raw-server"
                 :buffer server-buffer
                 :noquery t :sentinel #'ignore :connection-type 'pipe
                 :command
                 (list (ghostel-test--python) "-u"
                       (expand-file-name "raw_tcp.py"
                                         (ghostel-test--fixture-directory))
                       "echo")))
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
                   :framing :raw
                   :on-open (lambda (_connection) (setq opened t))
                   :on-data (lambda (_connection bytes)
                              (push bytes data))
                   :on-close (lambda (_connection _status _reason) nil))))
            (should (integerp token))
            (ghostel-test--wait-until (lambda () opened) nil 5)
            (ghostel-test--wait-until
             (lambda ()
               (equal "raw-ready" (apply #'concat (reverse data))))
             nil 5)
            (should (ghostel-connection-send token "ping"))
            (ghostel-test--wait-until
             (lambda ()
               (equal "raw-readyping" (apply #'concat (reverse data))))
             nil 5)
            (should (ghostel-connection-close token 1000 "done"))
            (should-not (ghostel-connection-close 999999))))
      (when (and (processp server) (process-live-p server))
        (delete-process server))
      (kill-buffer server-buffer))))

(ert-deftest ghostel-test-generic-line-tcp-split-and-eof ()
  "Native line framing joins chunks, accepts CRLF and emits EOF partial."
  :tags '(native)
  (let* (server
         (server-buffer (generate-new-buffer " *ghostel-generic-line-server*"))
         lines closed)
    (unwind-protect
        (progn
          (setq server
                (make-process
                 :name "ghostel-test-generic-line-server"
                 :buffer server-buffer
                 :noquery t :sentinel #'ignore :connection-type 'pipe
                 :command
                 (list (ghostel-test--python) "-u"
                       (expand-file-name "raw_tcp.py"
                                         (ghostel-test--fixture-directory))
                       "lines")))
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
                   :framing (list :lines :separator "\n")
                   :on-data (lambda (_connection line)
                              (push line lines))
                   :on-close (lambda (_connection status reason)
                               (setq closed (cons status reason))))))
            (should (integerp token))
            (ghostel-test--wait-until
             (lambda () (= (length lines) 3))
             nil 5)
            (should (equal (nreverse lines)
                           '("first" "second" "partial")))
            (ghostel-test--wait-until (lambda () closed) nil 5)
            (should-not (car closed))
            (should (equal (cdr closed) "EOF"))))
      (when (and (processp server) (process-live-p server))
        (delete-process server))
      (kill-buffer server-buffer))))

(ert-deftest ghostel-test-generic-line-custom-separator ()
  "A native TCP line stream accepts a caller-provided split separator."
  :tags '(native)
  (let* (server
         (server-buffer (generate-new-buffer " *ghostel-generic-custom-line-server*"))
         lines closed)
    (unwind-protect
        (progn
          (setq server
                (make-process
                 :name "ghostel-test-generic-custom-line-server"
                 :buffer server-buffer
                 :noquery t :sentinel #'ignore :connection-type 'pipe
                 :command
                 (list (ghostel-test--python) "-u"
                       (expand-file-name "raw_tcp.py"
                                         (ghostel-test--fixture-directory))
                       "custom-lines")))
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
                   :framing (list :lines :separator "||")
                   :on-data (lambda (_connection line)
                              (push line lines))
                   :on-close (lambda (_connection status reason)
                               (setq closed (cons status reason))))))
            (should (integerp token))
            (ghostel-test--wait-until
             (lambda () (= (length lines) 3))
             nil 5)
            (should (equal (nreverse lines)
                           '("alpha" "beta" "partial")))
            (ghostel-test--wait-until (lambda () closed) nil 5)
            (should-not (car closed))
            (should (equal (cdr closed) "EOF"))))
      (when (and (processp server) (process-live-p server))
        (delete-process server))
      (kill-buffer server-buffer))))

(ert-deftest ghostel-test-generic-fed-send-feed-close ()
  "Caller-fed raw bytes support open, feed, generic send and EOF close."
  :tags '(native)
  (let (opened data closed token)
    (unwind-protect
        (progn
          (setq token
                (ghostel-open-connection
                 :endpoint '(:fed)
                 :framing :raw
                 :on-open (lambda (_connection) (setq opened t))
                 :on-data (lambda (_connection bytes)
                            (push bytes data))
                 :on-close (lambda (_connection status reason)
                             (setq closed (cons status reason)))))
          (should (integerp token))
          (ghostel-test--wait-until (lambda () opened) nil 5)
          (should (ghostel-connection-feed token "abc"))
          (should (ghostel-connection-send token "wire"))
          (should (ghostel-connection-send token "wire" '(:opcode 1)))
          (should-error (ghostel-terminal-ack token nil) :type 'error)
          (should-error (ghostel-terminal-close token) :type 'error)
          (ghostel-test--wait-until
           (lambda () (member "abc" data))
           nil 5)
          (ghostel-connection-feed token nil)
          (ghostel-test--wait-until (lambda () closed) nil 5)
          (should-not (car closed))
          (should (equal (cdr closed) "EOF")))
      (when (integerp token)
        (ignore-errors (ghostel-connection-close token nil))))))

(ert-deftest ghostel-test-generic-process-line-pipe ()
  "A :process endpoint uses an Emacs binary pipe and native line framing."
  :tags '(native)
  (let (opened lines token)
    (unwind-protect
        (progn
          (setq token
                (ghostel-open-connection
                 :endpoint
                 (list :process
                       (list (ghostel-test--python) "-u" "-c"
                             (concat "import sys;"
                                     "sys.stdout.buffer.write(b'process-ready\\n');"
                                     "sys.stdout.buffer.flush();"
                                     "[(sys.stdout.buffer.write(b'process-echo:'+line),"
                                     "sys.stdout.buffer.flush())"
                                     " for line in sys.stdin.buffer]"
                                     )))
                 :framing (list :lines :separator "\n")
                 :on-open (lambda (_connection) (setq opened t))
                 :on-data (lambda (_connection line)
                            (push line lines))
                 :on-close (lambda (_connection _status _reason) nil)))
          (should (integerp token))
          (ghostel-test--wait-until (lambda () opened) nil 5)
          (ghostel-test--wait-until
           (lambda () (member "process-ready" lines))
           nil 5)
          (should (ghostel-connection-send token "ping\n"))
          (ghostel-test--wait-until
           (lambda () (member "process-echo:ping" lines))
           nil 5)
          (should-not (ghostel-connection-close token nil)))
      (when (integerp token)
        (ignore-errors (ghostel-connection-close token nil))))))

(ert-deftest ghostel-test-generic-invalid-framing ()
  "Invalid framing values are rejected by the native framing parser."
  :tags '(native)
  (should-error
   (ghostel-open-connection
    :endpoint '(:fed)
    :framing 42)
   :type 'error))

(ert-deftest ghostel-test-generic-fed-line-feed-eof ()
  "Fed line framing drains split lines and final partial data before EOF."
  :tags '(native)
  (let (opened lines closed token)
    (unwind-protect
        (progn
          (setq token
                (ghostel-open-connection
                 :endpoint '(:fed)
                 :framing (list :lines :separator "\n")
                 :on-open (lambda (_connection) (setq opened t))
                 :on-data (lambda (_connection line)
                            (push line lines))
                 :on-close (lambda (_connection status reason)
                             (setq closed (cons status reason)))))
          (should (integerp token))
          (ghostel-test--wait-until (lambda () opened) nil 5)
          (should (ghostel-connection-feed token "first\r"))
          (should (ghostel-connection-feed token "\nsecond\npartial"))
          (ghostel-connection-feed token nil)
          (ghostel-test--wait-until
           (lambda () (= (length lines) 3))
           nil 5)
          (should (equal (nreverse lines)
                         '("first" "second" "partial")))
          (ghostel-test--wait-until (lambda () closed) nil 5)
          (should-not (car closed))
          (should (equal (cdr closed) "EOF")))
      (when (integerp token)
        (ignore-errors (ghostel-connection-close token nil))))))

(ert-deftest ghostel-test-generic-token-kind-routing ()
  "Message and terminal operations reject tokens from the wrong kind."
  :tags '(native)
  (let ((terminal-token 987654321)
        (message-token 987654322))
    (unwind-protect
        (progn
          (puthash terminal-token :terminal ghostel--connection-kinds)
          (puthash message-token :message ghostel--connection-kinds)
          (should-error (ghostel-connection-send terminal-token "data")
                        :type 'error)
          (should-error (ghostel-connection-feed terminal-token "data")
                        :type 'error)
          (should-error (ghostel-connection-close terminal-token)
                        :type 'error)
          (should-error (ghostel-terminal-ack message-token nil)
                        :type 'error)
          (should-error (ghostel-terminal-close message-token)
                        :type 'error))
      (remhash terminal-token ghostel--connection-kinds)
      (remhash message-token ghostel--connection-kinds))))

(provide 'ghostel-connection-test)
;;; ghostel-connection-test.el ends here
