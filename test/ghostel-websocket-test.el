;;; ghostel-websocket-test.el --- Native WebSocket codec tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise the native framing interface for an Emacs-owned socket.

;;; Code:

(require 'ghostel-test-helpers)

(declare-function ghostel-websocket-feed "dyn-loader-module" (client bytes))
(declare-function ghostel-websocket-encode "dyn-loader-module" (opcode bytes))

(ert-deftest ghostel-test-websocket-codec-dispatches-ordered-events ()
  "A partial upgrade survives reload and delivers later frames in order."
  :tags '(native)
  (pcase-let ((`(,client . ,request)
               (ghostel-websocket-start "host.example:443" "/api/data" "rex.data.bytes.v1")))
    (should (string-match "Sec-WebSocket-Key: \\([^\r]+\\)\r\n" request))
    (let* ((key (match-string 1 request))
           (accept (base64-encode-string
                    (secure-hash 'sha1 (concat key "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
                                 nil nil t)
                    t))
           (response (concat "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
                             "Connection: Upgrade\r\nSec-WebSocket-Protocol: rex.data.bytes.v1\r\n"
                             "Sec-WebSocket-Accept: " accept "\r\n\r\n")))
      (should-not (ghostel-websocket-feed client (substring response 0 -1)))
      (let ((old-feed (symbol-function 'ghostel-websocket-feed)))
        (ghostel-reload-module)
        (should-not (eq old-feed (symbol-function 'ghostel-websocket-feed))))
      (pcase-let ((`((0) (9 . ,pong) (2 . ,message) (8 1000 . ,close))
                   (ghostel-websocket-feed
                    client (concat (substring response -1)
                                   (unibyte-string 2 2 255 0 #x89 1 32 #x80 1 1 #x88 2 3 232
                                                   #xc2 0)))))
        (should (equal message (unibyte-string 255 0 1)))
        (should (equal (substring pong 0 2) (unibyte-string #x8a #x81)))
        (should (= (logxor (aref pong 6) (aref pong 2)) 32))
        (should (equal (substring close 0 2) (unibyte-string #x88 #x82)))
        (should (= (logxor (aref close 6) (aref close 2)) 3))
        (should (= (logxor (aref close 7) (aref close 3)) 232)))))
  (let ((client (car (ghostel-websocket-start "host.example" "/" "rex.control.v1"))))
    (should (equal (ghostel-websocket-feed client "HTTP/1.1 403 Forbidden\r\n\r\n")
                   '((-1 . 403))))))

(ert-deftest ghostel-test-websocket-codec-encodes-client-mask ()
  "A binary payload survives a masked frame with its extended length."
  :tags '(native)
  (let* ((payload (apply #'unibyte-string (number-sequence 0 255)))
         (wire (ghostel-websocket-encode 2 payload)))
    (should (equal (substring wire 0 4) (unibyte-string #x82 #xfe 1 0)))
    (should (= (length wire) (+ (length payload) 8)))
    (dotimes (index (length payload))
      (should (= (aref payload index)
                 (logxor (aref wire (+ 8 index)) (aref wire (+ 4 (% index 4)))))))))

(provide 'ghostel-websocket-test)
;;; ghostel-websocket-test.el ends here
