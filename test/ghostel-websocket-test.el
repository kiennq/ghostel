;;; ghostel-websocket-test.el --- Pure ERT tests for ghostel-websocket -*- lexical-binding: t; -*-

;;; Commentary:

;; Handshake, frame parsing, masking and close-control tests run without
;; a live WebSocket server or the Ghostel native module.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'subr-x)
(require 'ghostel-websocket)

(ert-deftest ghostel-websocket-test-key-and-accept ()
  "Generate keys and calculate the RFC 6455 accept value."
  (let ((key (ghostel-websocket-genkey)))
    (should (= 24 (length key)))
    (should (= 16 (length (base64-decode-string key)))))
  (should
   (equal "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
          (ghostel-websocket-calculate-accept
           "dGhlIHNhbXBsZSBub25jZQ=="))))

(ert-deftest ghostel-websocket-test-payload-lengths ()
  "Decode short, 16-bit and 64-bit payload lengths."
  (should (equal '(125 . 1)
                 (ghostel-websocket-get-payload-len
                  (unibyte-string 125))))
  (should (equal '(126 . 3)
                 (ghostel-websocket-get-payload-len
                  (unibyte-string 126 0 126))))
  (should (equal '(65536 . 9)
                 (ghostel-websocket-get-payload-len
                  (unibyte-string #x7f 0 0 0 0 0 1 0 0 0))))
  (should-not
   (catch 'ghostel-websocket-incomplete-frame
     (ghostel-websocket-get-payload-len
      (unibyte-string 126))))
  (should-error
   (ghostel-websocket-get-payload-len
    (unibyte-string #x7f #x80 0 0 0 0 0 0 1))
   :type 'ghostel-websocket-unparseable-frame))

(ert-deftest ghostel-websocket-test-encode-and-read-frame ()
  "Encode text and binary frames and decode masked and unmasked payloads."
  (let* ((text (make-ghostel-websocket-frame
                :opcode 'text :payload "hello" :completep t))
         (bytes (ghostel-websocket-encode-frame text nil))
         (frame (ghostel-websocket-read-frame bytes)))
    (should (equal (unibyte-string #x81 5) (substring bytes 0 2)))
    (should (equal "hello" (ghostel-websocket-frame-payload frame)))
    (should (eq 'text (ghostel-websocket-frame-opcode frame)))
    (should (equal "hello" (ghostel-websocket-frame-text frame))))
  (let* ((binary-payload
          (apply #'unibyte-string
                 (mapcar (lambda (i) (% i 256))
                         (number-sequence 0 299))))
         (binary (make-ghostel-websocket-frame
                  :opcode 'binary :payload binary-payload :completep t))
         (bytes (ghostel-websocket-encode-frame binary nil))
         (frame (ghostel-websocket-read-frame bytes)))
    (should (equal (unibyte-string #x82 #x7e 1 44)
                   (substring bytes 0 4)))
    (should (equal binary-payload
                   (ghostel-websocket-frame-payload frame)))
    (should (= 304 (ghostel-websocket-frame-length frame)))
    (should (eq 'binary (ghostel-websocket-frame-opcode frame))))
  (let* ((text (make-ghostel-websocket-frame
                :opcode 'text :payload "masked" :completep t))
         (bytes (ghostel-websocket-encode-frame text t))
         (frame (ghostel-websocket-read-frame bytes)))
    (should (not (zerop (logand (aref bytes 1) #x80))))
    (should (ghostel-websocket-frame-masked frame))
    (should (equal "masked"
                   (ghostel-websocket-frame-payload frame))))
  (let* ((payload (make-string 4096 ?x))
         (binary (make-ghostel-websocket-frame
                  :opcode 'binary :payload payload :completep t))
         (bytes (ghostel-websocket-encode-frame binary t))
         (frame (ghostel-websocket-read-frame bytes)))
    (should (ghostel-websocket-frame-masked frame))
    (should (= 4104 (ghostel-websocket-frame-length frame)))
    (should (equal payload (ghostel-websocket-frame-payload frame)))))

(ert-deftest ghostel-websocket-test-frame-validation ()
  "Reject reserved opcodes, fragmented controls and invalid lengths."
  (should-error
   (ghostel-websocket-read-frame (unibyte-string #x83 0))
   :type 'ghostel-websocket-unparseable-frame)
  (should-error
   (ghostel-websocket-read-frame (unibyte-string #x09 126 0 126))
   :type 'ghostel-websocket-unparseable-frame)
  (should-not
   (catch 'ghostel-websocket-incomplete-frame
     (ghostel-websocket-read-frame
      (unibyte-string #x82 126 1))))
  (let* ((close (make-ghostel-websocket-frame
                 :opcode 'close
                 :payload (unibyte-string #x0f #xa6)
                 :completep t))
         (frame (ghostel-websocket-read-frame
                 (ghostel-websocket-encode-frame close nil))))
    (should (= 4006
               (ghostel-websocket--close-status-payload
                (ghostel-websocket-frame-payload frame))))))

(ert-deftest ghostel-websocket-test-fragmented-frames ()
  "Assemble a fragmented text message and deliver one complete frame."
  (let* ((process (make-pipe-process :name "ghostel-ws-fragment"
                                     :noquery t))
         (messages nil)
         (ws (ghostel-websocket-create
              :conn process :url "ws://rex/test"
              :ready-state 'open
              :on-message (lambda (_ws frame)
                            (push (ghostel-websocket-frame-text frame)
                                  messages)))))
    (unwind-protect
        (progn
          (ghostel-websocket-outer-filter
           ws (unibyte-string #x01 2 ?f ?o))
          (should-not messages)
          (ghostel-websocket-outer-filter
           ws (unibyte-string #x80 2 ?o ?b))
          (should (equal '("foob") messages)))
      (when (process-live-p process)
        (delete-process process)))))

(ert-deftest ghostel-websocket-test-ping-and-close ()
  "Answer a ping and close a connection through a close frame."
  (let* ((process (make-pipe-process :name "ghostel-ws-controls"
                                     :noquery t))
         (closed nil)
         (sent nil)
         (ws (ghostel-websocket-create
              :conn process :url "ws://rex/test"
              :ready-state 'open
              :on-close (lambda (_ws) (setq closed t)))))
    (unwind-protect
        (cl-letf (((symbol-function 'process-send-string)
                   (lambda (_process bytes)
                     (push bytes sent))))
          (ghostel-websocket-outer-filter
           ws (concat (unibyte-string #x89 4) "ping"))
          (should (= 1 (length sent)))
          (let ((pong (car sent)))
            (should (= #x8a (aref pong 0)))
            (should (= #x84 (aref pong 1))))
          (ghostel-websocket-outer-filter
           ws (concat (unibyte-string #x88 2 #x03 #xe8)))
          (should closed)
          (should (eq 'closed
                      (ghostel-websocket-ready-state ws))))
      (when (process-live-p process)
        (delete-process process)))))

(ert-deftest ghostel-websocket-test-fragmented-handshake ()
  "Open only on a complete 101 response and deliver a trailing frame."
  (let* ((process (make-pipe-process :name "ghostel-ws-handshake"
                                     :noquery t))
         (key "dGhlIHNhbXBsZSBub25jZQ==")
         (accept (ghostel-websocket-calculate-accept key))
         (opened nil)
         (messages nil)
         (ws (ghostel-websocket-create
              :conn process :url "ws://rex/test"
              :protocols '("rex.control.v1")
              :accept-string accept
              :on-open (lambda (_ws) (setq opened t))
              :on-message (lambda (_ws frame)
                            (push (ghostel-websocket-frame-text frame)
                                  messages)))))
    (unwind-protect
        (progn
          (ghostel-websocket-outer-filter
           ws (concat "HTTP/1.1 101 Switching Protocols\r\n"
                      "Upgrade: websocket\r\n"))
          (should-not opened)
          (ghostel-websocket-outer-filter
           ws (concat "Connection: Upgrade\r\n"
                      "Sec-WebSocket-Accept: " accept "\r\n"
                      "Sec-WebSocket-Protocol: rex.control.v1\r\n\r\n"
                      (unibyte-string #x81 2) "ok"))
          (should opened)
          (should (eq 'open (ghostel-websocket-ready-state ws)))
          (should (equal '("ok") messages)))
      (when (process-live-p process)
        (delete-process process)))))

(ert-deftest ghostel-websocket-test-http-error-and-mask-rejection ()
  "Report HTTP refusals and reject masked server frames."
  (let* ((process (make-pipe-process :name "ghostel-ws-errors"
                                     :noquery t))
         (errors nil)
         (ws (ghostel-websocket-create
              :conn process :url "ws://rex/test"
              :on-error (lambda (_ws type err)
                          (push (list type err) errors)))))
    (unwind-protect
        (progn
          (ghostel-websocket-outer-filter
           ws (concat "HTTP/1.1 403 Forbidden\r\n"
                      "Content-Length: 0\r\n\r\n"))
          (should
           (equal
            '(handshake (ghostel-websocket-received-error-http-response 403))
            (car errors))))
      (when (process-live-p process)
        (delete-process process))))
  (let* ((process (make-pipe-process :name "ghostel-ws-mask"
                                     :noquery t))
         (errors nil)
         (ws (ghostel-websocket-create
              :conn process :url "ws://rex/test"
              :ready-state 'open
              :on-error (lambda (_ws type err)
                          (push (list type err) errors)))))
    (unwind-protect
        (progn
          (ghostel-websocket-outer-filter
           ws (ghostel-websocket-encode-frame
               (make-ghostel-websocket-frame
                :opcode 'text :payload "bad" :completep t)
               t))
          (should errors)
          (should (eq 'closed (ghostel-websocket-ready-state ws))))
      (when (process-live-p process)
        (delete-process process)))))

(ert-deftest ghostel-websocket-test-ensure-handshake-once ()
  "Send one bounded request handshake and retain the process websocket."
  (let* ((process (make-pipe-process :name "ghostel-ws-ensure"
                                     :noquery t))
         (sent nil)
         (ws (ghostel-websocket-create
              :conn process :url "ws://rex/control"
              :protocols '("rex.control.v1"))))
    (unwind-protect
        (cl-letf (((symbol-function 'process-send-string)
                   (lambda (_process request)
                     (push request sent))))
          (ghostel-websocket-ensure-handshake
           "ws://rex/control" process
           "dGhlIHNhbXBsZSBub25jZ==" '("rex.control.v1")
           nil nil nil)
          (ghostel-websocket-ensure-handshake
           "ws://rex/control" process
           "dGhlIHNhbXBsZSBub25jZ==" '("rex.control.v1")
           nil nil nil)
          (should (= 1 (length sent)))
          (should (string-match-p "Sec-WebSocket-Key:"
                                  (car sent)))
          (should (string-match-p "Sec-WebSocket-Protocol: rex.control.v1"
                                  (car sent)))
          (should (eq ws (process-get process :websocket))))
      (when (process-live-p process)
        (delete-process process)))))

(provide 'ghostel-websocket-test)
;;; ghostel-websocket-test.el ends here
