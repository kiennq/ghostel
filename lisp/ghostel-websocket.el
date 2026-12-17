;;; ghostel-websocket.el --- Standalone WebSocket fallback -*- lexical-binding: t; -*-

;; Copyright (c) 2026 Ghostel contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is NOT part of GNU Emacs.

;;; Commentary:

;; A small Emacs-Lisp WebSocket client for sockets that have already been
;; opened by the caller.  It has no third-party dependency and provides the
;; mechanical names needed by the Rexel integration.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url-parse)

(define-error 'ghostel-websocket-incomplete-frame
  "Incomplete WebSocket frame")
(define-error 'ghostel-websocket-unparseable-frame
  "Unparseable WebSocket frame")
(define-error 'ghostel-websocket-received-error-http-response
  "Received HTTP response instead of WebSocket upgrade")
(define-error 'ghostel-websocket-connection-error
  "WebSocket connection error")
(define-error 'ghostel-websocket-invalid-handshake
  "Invalid WebSocket handshake")

(defcustom ghostel-websocket-max-frame-size (* 64 1024 1024)
  "Maximum payload size accepted by `ghostel-websocket'."
  :type 'integer
  :group 'ghostel)

(defcustom ghostel-websocket-max-handshake-size (* 64 1024)
  "Maximum HTTP upgrade response kept by `ghostel-websocket'."
  :type 'integer
  :group 'ghostel)

(defconst ghostel-websocket-guid
  "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  "GUID used to calculate a WebSocket handshake accept value.")

(cl-defstruct (ghostel-websocket
               (:constructor ghostel-websocket--create
                (&key conn url protocols on-open on-message on-close on-error
                      accept-string (ready-state 'connecting) inflight-input
                      handshake-buffer fragmented-opcode fragmented-payload
                      fragmented-payload-tail fragmented-payload-length
                      close-sent close-received close-status selected-protocol
                      input-tail input-length close-callback-called key)))
  conn
  url
  protocols
  on-open
  on-message
  on-close
  on-error
  accept-string
  ready-state
  inflight-input
  handshake-buffer
  fragmented-opcode
  fragmented-payload
  fragmented-payload-tail
  fragmented-payload-length
  close-sent
  close-received
  close-status
  selected-protocol
  input-tail
  input-length
  close-callback-called
  key)

(cl-defstruct (ghostel-websocket-frame
               (:constructor make-ghostel-websocket-frame
                (&key opcode (payload "") (length nil) (completep t)
                      masked mask)))
  opcode
  payload
  length
  completep
  masked
  mask)

(defun ghostel-websocket-create (&rest args)
  "Create a WebSocket wrapper from keyword ARGS.
The socket process must have already been opened and is stored in
the `:conn' keyword.  The process is linked to the result through
the `:websocket' process property."
  (let ((ws (apply #'ghostel-websocket--create args)))
    (let ((conn (ghostel-websocket-conn ws)))
      (when conn
        (ignore-errors (process-put conn :websocket ws))))
    (let ((input (ghostel-websocket-inflight-input ws)))
      (setf (ghostel-websocket-input-length ws)
            (if input (length input) 0)))
    ws))

;; A compatibility spelling used by older callers which mechanically
;; replace the constructor name.
(defalias 'ghostel-websocket-inner-create #'ghostel-websocket-create)

(defun ghostel-websocket--payload-unibyte (payload &optional utf-8)
  "Return PAYLOAD as unibyte, optionally encoding it as UTF-8."
  (cond
   ((not (stringp payload))
    (error "WebSocket payload must be a string"))
   ((and utf-8 (multibyte-string-p payload))
    (encode-coding-string payload 'utf-8 t))
   ((multibyte-string-p payload)
    (string-as-unibyte payload))
   (t payload)))

(defun ghostel-websocket--utf8-p (payload)
  "Return non-nil if PAYLOAD contains valid UTF-8 bytes."
  (let* ((bytes (ghostel-websocket--payload-unibyte payload))
         (length (length bytes))
         (i 0)
         valid)
    (setq valid t)
    (while (and valid (< i length))
      (let ((byte (aref bytes i)))
        (cond
         ((< byte #x80) (cl-incf i))
         ((and (<= #xc2 byte) (<= byte #xdf)
               (< (1+ i) length)
               (let ((b (aref bytes (1+ i))))
                 (and (<= #x80 b) (<= b #xbf))))
          (cl-incf i 2))
         ((and (= byte #xe0)
               (< (+ i 2) length)
               (let ((b1 (aref bytes (1+ i)))
                     (b2 (aref bytes (+ i 2))))
                 (and (<= #xa0 b1) (<= b1 #xbf)
                      (<= #x80 b2) (<= b2 #xbf))))
          (cl-incf i 3))
         ((and (or (and (<= #xe1 byte) (<= byte #xec))
                   (and (<= #xee byte) (<= byte #xef)))
               (< (+ i 2) length)
               (let ((b1 (aref bytes (1+ i)))
                     (b2 (aref bytes (+ i 2))))
                 (and (<= #x80 b1) (<= b1 #xbf)
                      (<= #x80 b2) (<= b2 #xbf))))
          (cl-incf i 3))
         ((and (= byte #xed)
               (< (+ i 2) length)
               (let ((b1 (aref bytes (1+ i)))
                     (b2 (aref bytes (+ i 2))))
                 (and (<= #x80 b1) (<= b1 #x9f)
                      (<= #x80 b2) (<= b2 #xbf))))
          (cl-incf i 3))
         ((and (= byte #xf0)
               (< (+ i 3) length)
               (let ((b1 (aref bytes (1+ i)))
                     (b2 (aref bytes (+ i 2)))
                     (b3 (aref bytes (+ i 3))))
                 (and (<= #x90 b1) (<= b1 #xbf)
                      (<= #x80 b2) (<= b2 #xbf)
                      (<= #x80 b3) (<= b3 #xbf))))
          (cl-incf i 4))
         ((and (<= #xf1 byte) (<= byte #xf3)
               (< (+ i 3) length)
               (let ((b1 (aref bytes (1+ i)))
                     (b2 (aref bytes (+ i 2)))
                     (b3 (aref bytes (+ i 3))))
                 (and (<= #x80 b1) (<= b1 #xbf)
                      (<= #x80 b2) (<= b2 #xbf)
                      (<= #x80 b3) (<= b3 #xbf))))
          (cl-incf i 4))
         ((and (= byte #xf4)
               (< (+ i 3) length)
               (let ((b1 (aref bytes (1+ i)))
                     (b2 (aref bytes (+ i 2)))
                     (b3 (aref bytes (+ i 3))))
                 (and (<= #x80 b1) (<= b1 #x8f)
                      (<= #x80 b2) (<= b2 #xbf)
                      (<= #x80 b3) (<= b3 #xbf))))
          (cl-incf i 4))
         (t (setq valid nil)))))
    valid))

(defun ghostel-websocket-frame-text (frame)
  "Return the text payload of FRAME decoded as UTF-8."
  (let ((payload (and frame (ghostel-websocket-frame-payload frame))))
    (if (stringp payload)
        (condition-case nil
            (decode-coding-string payload 'utf-8 t)
          (error payload))
      payload)))

(defun ghostel-websocket-genkey ()
  "Generate a base64-encoded random WebSocket handshake key."
  (let ((bytes
         (apply #'unibyte-string
                (mapcar (lambda (_ignored)
                          (random 256))
                        (make-list 16 nil)))))
    (base64-encode-string bytes t)))

(defun ghostel-websocket-calculate-accept (key)
  "Calculate the RFC 6455 Sec-WebSocket-Accept value for KEY."
  (unless (and (stringp key) (not (string-empty-p key)))
    (error "WebSocket handshake key must be a non-empty string"))
  (base64-encode-string
   (sha1 (concat key ghostel-websocket-guid) nil nil t)
   t))

(defun ghostel-websocket--host-header (url)
  "Return a Host header value for WebSocket URL."
  (let* ((parsed (url-generic-parse-url (or url "")))
         (host (or (url-host parsed) "rex"))
         (port (url-port parsed))
         (type (downcase (or (url-type parsed) "ws"))))
    (when (and (> (length host) 0)
               (= (aref host 0) ?:))
      (setq host (concat "[" host "]")))
    (when (and (stringp host)
               (string-match-p "[\r\n]" host))
      (signal 'ghostel-websocket-unparseable-frame
              '("Host header contains a forbidden CR or LF")))
    (if (and port (not (if (equal type "wss") (= port 443) (= port 80))))
        (format "%s:%d" host port)
      host)))

(defun ghostel-websocket--handshake-path (url)
  "Return the request-target for WebSocket URL."
  (let* ((parsed (url-generic-parse-url (or url "")))
         (path (url-filename parsed)))
    (when (or (null path) (string-empty-p path))
      (setq path "/"))
    (unless (string-prefix-p "/" path)
      (setq path (concat "/" path)))
    (when (string-match-p "[\r\n]" path)
      (signal 'ghostel-websocket-unparseable-frame
              '("Request target contains a forbidden CR or LF")))
    path))

(defun ghostel-websocket--protocols (protocols)
  "Normalize PROTOCOLS into a list of non-empty strings."
  (let ((list (cond ((null protocols) nil)
                    ((listp protocols) protocols)
                    (t (list protocols)))))
    (mapcar (lambda (protocol)
              (unless (and (stringp protocol) (not (string-empty-p protocol)))
                (error "WebSocket protocols must be non-empty strings"))
              (when (string-match-p "[\r\n]" protocol)
                (signal 'ghostel-websocket-unparseable-frame
                        '("WebSocket protocol contains a forbidden CR or LF")))
              protocol)
            list)))

(defun ghostel-websocket-ensure-handshake
    (url conn key protocols &optional _tail1 _tail2 _tail3)
  "Send once the HTTP upgrade handshake for CONN.
URL, KEY and PROTOCOLS describe the WebSocket opening.  The final
three arguments are compatibility tail arguments and are ignored."
  (let* ((ws (and conn (ignore-errors (process-get conn :websocket))))
         (sent (and conn (ignore-errors
                          (process-get conn :ghostel-websocket-handshake-sent)))))
    (unless ws
      (setq ws (and conn (ignore-errors (process-get conn :websocket)))))
    (when (and ws (not sent))
      (let* ((key (or key (ghostel-websocket-genkey)))
             (protocol-list (ghostel-websocket--protocols protocols))
             (accept (ghostel-websocket-calculate-accept key))
             (headers
              (concat
               "GET " (ghostel-websocket--handshake-path url) " HTTP/1.1\r\n"
               "Host: " (ghostel-websocket--host-header url) "\r\n"
               "Upgrade: websocket\r\n"
               "Connection: Upgrade\r\n"
               "Sec-WebSocket-Key: " key "\r\n"
               "Sec-WebSocket-Version: 13\r\n"
               (if protocol-list
                   (concat "Sec-WebSocket-Protocol: "
                           (mapconcat #'identity protocol-list ", ")
                           "\r\n")
                 "")
               "\r\n")))
        (setf (ghostel-websocket-key ws) key
              (ghostel-websocket-accept-string ws) accept)
        (process-put conn :ghostel-websocket-handshake-sent t)
        (process-put conn :websocket ws)
        (ignore-errors (process-send-string conn headers))
        headers))))

(defun ghostel-websocket--opcode-number (opcode)
  "Return the numeric WebSocket opcode for OPCODE."
  (cond ((eq opcode 'continuation) 0)
        ((eq opcode 'text) 1)
        ((eq opcode 'binary) 2)
        ((eq opcode 'close) 8)
        ((eq opcode 'ping) 9)
        ((eq opcode 'pong) 10)
        ((integerp opcode) opcode)
        (t (error "Unknown WebSocket opcode %S" opcode))))

(defun ghostel-websocket--opcode-symbol (opcode)
  "Return a symbolic WebSocket opcode for OPCODE."
  (pcase opcode
    (0 'continuation)
    (1 'text)
    (2 'binary)
    (8 'close)
    (9 'ping)
    (10 'pong)
    (_ (signal 'ghostel-websocket-unparseable-frame
               (list (format "Reserved WebSocket opcode %d" opcode))))))

(defun ghostel-websocket-get-payload-len (input)
  "Return the payload length and header length for length bytes INPUT.
The result is `(PAYLOAD-LENGTH . LENGTH-BYTES)`, where LENGTH-BYTES
includes the first length octet.  Throw
`ghostel-websocket-incomplete-frame' with nil when INPUT is short."
  (unless (stringp input)
    (throw 'ghostel-websocket-incomplete-frame nil))
  (when (< (length input) 1)
    (throw 'ghostel-websocket-incomplete-frame nil))
  (let* ((input (ghostel-websocket--payload-unibyte input))
         (marker (logand (aref input 0) #x7f)))
    (cond
     ((<= marker 125)
      (cons marker 1))
     ((= marker #x7e)
      (when (< (length input) 3)
        (throw 'ghostel-websocket-incomplete-frame nil))
      (let ((length (logior (ash (aref input 1) 8)
                            (aref input 2))))
        (when (< length 126)
          (signal 'ghostel-websocket-unparseable-frame
                  '("WebSocket 16-bit length is not minimal")))
        (when (> length ghostel-websocket-max-frame-size)
          (signal 'ghostel-websocket-unparseable-frame
                  (list (format "WebSocket frame is %d bytes" length))))
        (cons length 3)))
     ((= marker #x7f)
      (when (< (length input) 9)
        (throw 'ghostel-websocket-incomplete-frame nil))
      (when (not (zerop (logand (aref input 1) #x80)))
        (signal 'ghostel-websocket-unparseable-frame
                '("WebSocket 64-bit length has its high bit set")))
      (let ((length 0)
            (i 1))
        (while (< i 9)
          (setq length (+ (* length 256) (aref input i)))
          (cl-incf i))
        (when (< length 65536)
          (signal 'ghostel-websocket-unparseable-frame
                  '("WebSocket 64-bit length is not minimal")))
        (when (> length ghostel-websocket-max-frame-size)
          (signal 'ghostel-websocket-unparseable-frame
                  (list (format "WebSocket frame is %d bytes" length))))
        (cons length 9)))
     (t
      (signal 'ghostel-websocket-unparseable-frame
              '("Invalid WebSocket payload length marker"))))))

(defun ghostel-websocket-read-frame (input)
  "Read one WebSocket frame from INPUT.
This helper deliberately accepts both masked and unmasked frames.
FRAME-LENGTH includes the header and mask, matching the mechanical
Rexel frame contract.  The outer process filter rejects masks received
from a server."
  (unless (stringp input)
    (throw 'ghostel-websocket-incomplete-frame nil))
  (let ((input (ghostel-websocket--payload-unibyte input)))
    (when (< (length input) 2)
      (throw 'ghostel-websocket-incomplete-frame nil))
    (let* ((first (aref input 0))
           (second (aref input 1))
           (fin (not (zerop (logand first #x80))))
           (rsv (logand first #x70))
           (opcode-number (logand first #x0f))
           (masked (not (zerop (logand second #x80))))
           (length-result
            (catch 'ghostel-websocket-incomplete-frame
              (let ((length-input
                     (substring input 1 (min (length input) 10))))
                (when (and (> (length length-input) 0) masked)
                  (setq length-input
                        (concat
                         (unibyte-string
                          (logand (aref length-input 0) #x7f))
                         (substring length-input 1))))
                (ghostel-websocket-get-payload-len length-input))))
           (payload-length (and length-result (car length-result)))
           (length-bytes (and length-result (cdr length-result)))
           (header-length
            (and length-bytes (+ 1 length-bytes (if masked 4 0)))))
      (when (not (zerop rsv))
        (signal 'ghostel-websocket-unparseable-frame
                '("Reserved WebSocket RSV bits are set")))
      (unless (memq opcode-number '(0 1 2 8 9 10))
        (signal 'ghostel-websocket-unparseable-frame
                (list (format "Reserved WebSocket opcode %d" opcode-number))))
      (when (and (memq opcode-number '(8 9 10)) (not fin))
        (signal 'ghostel-websocket-unparseable-frame
                '("A WebSocket control frame is fragmented")))
      (when (and length-result (> payload-length ghostel-websocket-max-frame-size))
        (signal 'ghostel-websocket-unparseable-frame
                (list (format "WebSocket frame is %d bytes" payload-length))))
      (when (and length-result
                 (memq opcode-number '(8 9 10))
                 (> payload-length 125))
        (signal 'ghostel-websocket-unparseable-frame
                '("A WebSocket control frame is over 125 bytes")))
      (unless length-result
        (throw 'ghostel-websocket-incomplete-frame nil))
      (when (< (length input) header-length)
        (throw 'ghostel-websocket-incomplete-frame nil))
      (when (< (length input) (+ header-length payload-length))
        (throw 'ghostel-websocket-incomplete-frame nil))
      (let* ((payload-start header-length)
             (payload (substring input payload-start
                                 (+ payload-start payload-length)))
             (mask (and masked (substring input
                                          (- header-length 4)
                                          header-length))))
        (when masked
          (let ((unmasked (make-string payload-length 0))
                (i 0))
            (while (< i payload-length)
              (aset unmasked i
                    (logxor (aref payload i)
                            (aref mask (% i 4))))
              (cl-incf i))
            (setq payload unmasked)))
        (when (= opcode-number 8)
          (when (= payload-length 1)
            (signal 'ghostel-websocket-unparseable-frame
                    '("A close frame has only one status byte")))
          (when (>= payload-length 2)
            (let ((status (logior (ash (aref payload 0) 8)
                                  (aref payload 1))))
              (when (or (< status 1000) (> status 4999)
                        (memq status '(1004 1005 1006 1015)))
                (signal 'ghostel-websocket-unparseable-frame
                        (list (format "Invalid WebSocket close status %d"
                                      status))))
              (when (> payload-length 2)
                (unless (ghostel-websocket--utf8-p
                         (substring payload 2))
                  (signal 'ghostel-websocket-unparseable-frame
                          '("A close frame has invalid UTF-8 reason text")))))))
        (when (and (= opcode-number 1) fin
                   (not (ghostel-websocket--utf8-p payload)))
          (signal 'ghostel-websocket-unparseable-frame
                  '("A text frame has invalid UTF-8 payload")))
        (make-ghostel-websocket-frame
         :opcode (ghostel-websocket--opcode-symbol opcode-number)
         :payload payload
         :length (+ header-length payload-length)
         :completep fin
         :masked masked
         :mask mask)))))

(defun ghostel-websocket-encode-frame (frame should-mask)
  "Encode FRAME, masking its payload when SHOULD-MASK is non-nil."
  (unless (ghostel-websocket-frame-p frame)
    (error "Expected a ghostel-websocket-frame"))
  (let* ((opcode-number
          (ghostel-websocket--opcode-number
           (ghostel-websocket-frame-opcode frame)))
         (payload
          (ghostel-websocket--payload-unibyte
           (or (ghostel-websocket-frame-payload frame) "")
           (eq opcode-number 1)))
         (payload-length (length payload)))
    (when (not (memq opcode-number '(0 1 2 8 9 10)))
      (signal 'ghostel-websocket-unparseable-frame
              (list (format "Reserved WebSocket opcode %d" opcode-number))))
    (when (> payload-length ghostel-websocket-max-frame-size)
      (signal 'ghostel-websocket-unparseable-frame
              (list (format "WebSocket frame is %d bytes" payload-length))))
    (when (and (memq opcode-number '(8 9 10))
               (> payload-length 125))
      (signal 'ghostel-websocket-unparseable-frame
              '("A WebSocket control frame is over 125 bytes")))
    (when (and (= opcode-number 1)
               (not (ghostel-websocket--utf8-p payload)))
      (signal 'ghostel-websocket-unparseable-frame
              '("A text frame has invalid UTF-8 payload")))
    (setf (ghostel-websocket-frame-length frame) payload-length)
    (let* ((first (+ (if (ghostel-websocket-frame-completep frame) #x80 0)
                     opcode-number))
           (length-byte
            (cond ((< payload-length 126) payload-length)
                  ((< payload-length 65536) #x7e)
                  (t #x7f)))
           (masked-byte (if should-mask (+ #x80 length-byte) length-byte))
           (head (unibyte-string first masked-byte))
           (mask nil)
           (wire payload))
      (cond
       ((< payload-length 126))
       ((< payload-length 65536)
        (setq head (concat head
                           (unibyte-string
                            (ash payload-length -8)
                            (logand payload-length #xff)))))
       (t
        (let ((bytes nil)
              (i 0)
              (value payload-length))
          (while (<= i 7)
            (setq bytes
                  (append bytes
                          (list (logand
                                 (ash value (- (* (- 7 i) 8)))
                                 #xff))))
            (cl-incf i))
          (setq head
                (concat head
                        (apply #'unibyte-string
                               bytes))))))
      (when should-mask
        (setq mask
              (apply #'unibyte-string
                     (mapcar (lambda (_ignored) (random 256))
                             (make-list 4 nil))))
        (let ((masked-payload (make-string payload-length 0))
              (i 0))
          (while (< i payload-length)
            (aset masked-payload i
                  (logxor (aref payload i)
                          (aref mask (% i 4))))
            (cl-incf i))
          (setq wire masked-payload))
        (setq head (concat head mask)))
      (setf (ghostel-websocket-frame-masked frame) (and should-mask t)
            (ghostel-websocket-frame-mask frame) mask)
      (concat head wire))))

(defun ghostel-websocket-openp (ws)
  "Return non-nil when WS has an open live process."
  (and (ghostel-websocket-p ws)
       (eq (ghostel-websocket-ready-state ws) 'open)
       (let ((conn (ghostel-websocket-conn ws)))
         (or (null conn)
             (ignore-errors (process-live-p conn))))))

(defun ghostel-websocket-try-callback (&rest args)
  "Invoke a callback from ARGS and route callback exceptions to on-error.
Direct `(WS NAME . CALLBACK-ARGS)` and mechanical
`(ACCESSOR NAME WS . CALLBACK-ARGS)` spellings are accepted."
  (let (ws name callback callback-args)
    (cond
     ((and args (ghostel-websocket-p (car args)))
      (setq ws (car args)
            name (cadr args)
            callback-args (cddr args)))
      ((and (>= (length args) 2)
            (symbolp (car args))
            (ghostel-websocket-p (cadr args)))
       (setq name (car args)
             ws (cadr args)
             callback-args (cddr args)))
     ((and (>= (length args) 3)
           (ghostel-websocket-p (nth 2 args)))
      (setq name (cadr args)
            ws (nth 2 args)
            callback-args (nthcdr 3 args)))
     (t nil))
    (when ws
       (let* ((normalized
               (pcase name
                 ((or 'on-open 'open 'ghostel-websocket-on-open) 'on-open)
                 ((or 'on-message 'message 'ghostel-websocket-on-message)
                  'on-message)
                 ((or 'on-close 'close 'ghostel-websocket-on-close) 'on-close)
                 ((or 'on-error 'error 'ghostel-websocket-on-error) 'on-error)
                 (_ name)))
              (callback
               (pcase normalized
                 ('on-open (ghostel-websocket-on-open ws))
                 ('on-message (ghostel-websocket-on-message ws))
                 ('on-close (ghostel-websocket-on-close ws))
                 ('on-error (ghostel-websocket-on-error ws))
                 (_ nil))))
        (when (functionp callback)
           (if (eq normalized 'on-error)
              (condition-case nil
                  (apply callback (cons ws callback-args))
                (error nil))
            (condition-case err
                (apply callback (cons ws callback-args))
              (error
               (let ((error-callback (ghostel-websocket-on-error ws)))
                 (when (functionp error-callback)
                   (condition-case nil
                       (funcall error-callback ws normalized err)
                     (error nil))))))))))))

(defun ghostel-websocket-send (ws frame)
  "Send FRAME on open WS."
  (unless (ghostel-websocket-openp ws)
    (error "WebSocket is not open"))
  (let ((bytes (ghostel-websocket-encode-frame frame t)))
    (let ((conn (ghostel-websocket-conn ws)))
      (when conn
        (process-send-string conn bytes)))
    frame))

(defun ghostel-websocket-send-text (ws text)
  "Send TEXT as one WebSocket text frame on WS."
  (ghostel-websocket-send
   ws
   (make-ghostel-websocket-frame
    :opcode 'text :payload text :completep t)))

(defun ghostel-websocket--delete-process (process)
  "Delete PROCESS when it is live."
  (when (and process (ignore-errors (process-live-p process)))
    (ignore-errors (delete-process process))))

(defun ghostel-websocket-close (ws &optional status reason)
  "Send a close frame and close WS.
STATUS defaults to 1000; REASON, when non-nil, is UTF-8 text."
  (unless (ghostel-websocket-p ws)
    (error "Expected a ghostel-websocket"))
  (let* ((status (or status 1000))
         (reason (or reason ""))
         (reason-bytes (ghostel-websocket--payload-unibyte reason t))
         (payload
          (if (and (integerp status) (>= status 1000) (<= status 4999)
                   (not (memq status '(1004 1005 1006 1015))))
              (concat (unibyte-string (ash status -8)
                                      (logand status #xff))
                      reason-bytes)
            ""))
         (frame
          (make-ghostel-websocket-frame
           :opcode 'close :payload payload :completep t)))
    (setf (ghostel-websocket-close-sent ws) t)
    (when (ghostel-websocket-openp ws)
      (ignore-errors
        (process-send-string
         (ghostel-websocket-conn ws)
         (ghostel-websocket-encode-frame frame t))))
    (setf (ghostel-websocket-ready-state ws) 'closed)
    (unless (ghostel-websocket-close-callback-called ws)
      (setf (ghostel-websocket-close-callback-called ws) t)
      (ghostel-websocket-try-callback ws 'on-close))
    (ghostel-websocket--delete-process (ghostel-websocket-conn ws))
    frame))

(defun ghostel-websocket--append-input (ws output)
  "Append OUTPUT to the incomplete input of WS."
  (unless (stringp output)
    (setq output ""))
  (when (> (length output) 0)
    (let* ((head (or (ghostel-websocket-inflight-input ws) ""))
           (head-length (length head)))
      (if (string-empty-p head)
          (progn
            (setf (ghostel-websocket-inflight-input ws) output
                  (ghostel-websocket-input-tail ws) nil
                  (ghostel-websocket-input-length ws) (length output)))
        (let ((tail (ghostel-websocket-input-tail ws)))
          (setf (ghostel-websocket-input-tail ws)
                (cons output tail)
                (ghostel-websocket-input-length ws)
                (+ (or (and (> (ghostel-websocket-input-length ws) 0)
                            (ghostel-websocket-input-length ws))
                       head-length)
                   (length output))))))))

(defun ghostel-websocket--input-byte (ws offset)
  "Return the byte at OFFSET in the buffered input of WS."
  (let* ((head (or (ghostel-websocket-inflight-input ws) ""))
         (length (length head)))
    (if (< offset length)
        (aref head offset)
      (setq offset (- offset length))
      (let ((chunks (nreverse (copy-sequence
                               (ghostel-websocket-input-tail ws)))))
        (catch 'found
          (dolist (chunk chunks)
            (if (< offset (length chunk))
                (throw 'found (aref chunk offset))
              (setq offset (- offset (length chunk)))))
          nil)))))

(defun ghostel-websocket--input-buffer (ws)
  "Return a flat copy of all buffered input in WS."
  (let ((head (or (ghostel-websocket-inflight-input ws) ""))
        (tail (ghostel-websocket-input-tail ws)))
    (if tail
        (apply #'concat (cons head (nreverse tail)))
      head)))

(defun ghostel-websocket--input-substring (ws start end)
  "Return substring START through END in the buffered input of WS."
  (substring (ghostel-websocket--input-buffer ws) start end))

(defun ghostel-websocket--input-prefix (ws start end)
  "Return from WS the buffered bytes from START up to exclusive END.
Only a short prefix is copied."
  (let* ((head (or (ghostel-websocket-inflight-input ws) ""))
         (head-length (length head))
         (bytes nil)
         (i start))
    (while (< i end)
      (push (ghostel-websocket--input-byte ws i) bytes)
      (cl-incf i))
    (apply #'unibyte-string (nreverse bytes))))

(defun ghostel-websocket--complete-frame-length (ws)
  "Return the length of the first complete frame in WS, or nil.
An incomplete frame throws the incomplete-frame event."
  (let ((length (or (ghostel-websocket-input-length ws)
                    (length (or (ghostel-websocket-inflight-input ws) "")))))
    (unless (>= length 2)
      (throw 'ghostel-websocket-incomplete-frame nil))
    (let ((second (ghostel-websocket--input-byte ws 1)))
      (when (not (zerop (logand second #x80)))
        (signal 'ghostel-websocket-unparseable-frame
                '("A server WebSocket frame is masked")))
      (let* ((length-input
              (ghostel-websocket--input-prefix ws 1 (min length 10)))
             (length-result
              (catch 'ghostel-websocket-incomplete-frame
                (ghostel-websocket-get-payload-len length-input)))
             (payload-length (and length-result (car length-result)))
             (header-bytes (and length-result (cdr length-result))))
        (unless length-result
          (throw 'ghostel-websocket-incomplete-frame nil))
        (let ((total (+ 1 header-bytes payload-length)))
          (and (>= length total) total))))))

(defun ghostel-websocket--close-status-payload (payload)
  "Return close status from PAYLOAD, or 1005 for no status."
  (cond ((< (length payload) 2) 1005)
        (t (logior (ash (aref payload 0) 8)
                   (aref payload 1)))))

(defun ghostel-websocket--fragment-payload (ws)
  "Return the assembled fragmented payload of WS."
  (let ((first (ghostel-websocket-fragmented-payload ws))
        (tail (ghostel-websocket-fragmented-payload-tail ws)))
    (if tail
        (apply #'concat (cons first (nreverse tail)))
      (or first ""))))

(defun ghostel-websocket--append-fragment (ws payload)
  "Append fragment PAYLOAD to WS's fragmented payload."
  (let* ((first (ghostel-websocket-fragmented-payload ws))
         (length (or (ghostel-websocket-fragmented-payload-length ws) 0))
         (payload-length (length payload)))
    (when (> (+ length payload-length) ghostel-websocket-max-frame-size)
      (signal 'ghostel-websocket-unparseable-frame
              '("A fragmented WebSocket message is too large")))
    (if (null first)
        (progn
          (setf (ghostel-websocket-fragmented-payload ws) payload
                (ghostel-websocket-fragmented-payload-length ws)
                payload-length))
      (setf (ghostel-websocket-fragmented-payload-tail ws)
            (cons payload (ghostel-websocket-fragmented-payload-tail ws))
            (ghostel-websocket-fragmented-payload-length ws)
            (+ length payload-length)))))

(defun ghostel-websocket--reset-fragment (ws)
  "Reset fragmented-message state on WS."
  (setf (ghostel-websocket-fragmented-opcode ws) nil
        (ghostel-websocket-fragmented-payload ws) nil
        (ghostel-websocket-fragmented-payload-tail ws) nil
        (ghostel-websocket-fragmented-payload-length ws) nil))

(defun ghostel-websocket--process-frame (ws frame)
  "Process one parsed server FRAME for WS.
Return non-nil when the process should stop frame parsing."
  (let* ((opcode (ghostel-websocket-frame-opcode frame))
         (payload (ghostel-websocket-frame-payload frame))
         (complete (ghostel-websocket-frame-completep frame)))
    (cond
     ((eq opcode 'ping)
      (when (ghostel-websocket-openp ws)
        (condition-case err
            (ghostel-websocket-send
             ws
             (make-ghostel-websocket-frame
              :opcode 'pong :payload payload :completep t))
          (error
           (ghostel-websocket-try-callback
            ws 'on-error 'send err))))
      nil)
     ((eq opcode 'pong) nil)
     ((eq opcode 'close)
      (let ((status (ghostel-websocket--close-status-payload payload)))
        (setf (ghostel-websocket-close-status ws) status
              (ghostel-websocket-close-received ws) t)
        (unless (ghostel-websocket-close-sent ws)
          (setf (ghostel-websocket-close-sent ws) t)
          (ignore-errors
            (process-send-string
             (ghostel-websocket-conn ws)
             (ghostel-websocket-encode-frame
              (make-ghostel-websocket-frame
               :opcode 'close :payload payload :completep t)
              t))))
        (setf (ghostel-websocket-ready-state ws) 'closed)
        (unless (ghostel-websocket-close-callback-called ws)
          (setf (ghostel-websocket-close-callback-called ws) t)
          (ghostel-websocket-try-callback ws 'on-close))
        (ghostel-websocket--delete-process (ghostel-websocket-conn ws))
        t))
     ((memq opcode '(text binary))
      (cond
       ((and complete (ghostel-websocket-fragmented-opcode ws))
        (signal 'ghostel-websocket-unparseable-frame
                '("A new data frame arrived during fragmentation")))
       ((not complete)
        (setf (ghostel-websocket-fragmented-opcode ws) opcode)
        (ghostel-websocket--reset-fragment ws)
        (setf (ghostel-websocket-fragmented-opcode ws) opcode)
        (ghostel-websocket--append-fragment ws payload))
       (t
        (ghostel-websocket-try-callback ws 'on-message frame)))
      nil)
     ((eq opcode 'continuation)
      (let ((fragment-opcode (ghostel-websocket-fragmented-opcode ws)))
        (unless fragment-opcode
          (signal 'ghostel-websocket-unparseable-frame
                  '("A continuation frame has no initial data frame")))
        (ghostel-websocket--append-fragment ws payload)
        (if complete
            (let ((combined (ghostel-websocket--fragment-payload ws))
                  (result-opcode fragment-opcode))
              (when (and (eq result-opcode 'text)
                         (not (ghostel-websocket--utf8-p combined)))
                (signal 'ghostel-websocket-unparseable-frame
                        '("A fragmented text frame has invalid UTF-8 payload")))
              (ghostel-websocket--reset-fragment ws)
              (ghostel-websocket-try-callback
               ws 'on-message
               (make-ghostel-websocket-frame
                :opcode result-opcode
                :payload combined
                :length (length combined)
                :completep t)))
           nil))))))

(defun ghostel-websocket--process-buffer (ws buffer)
  "Parse all complete frames in BUFFER for WS."
  (let ((length (length buffer))
        (position 0)
        stop)
    (while (and (not stop) (<= (+ position 2) length))
      (let* ((length-result
              (catch 'ghostel-websocket-incomplete-frame
                (ghostel-websocket-get-payload-len
                 (substring buffer (1+ position)
                            (min length (+ position 10))))))
             (payload-length (and length-result (car length-result)))
             (header-bytes (and length-result (cdr length-result))))
        (unless length-result
          (setq stop t))
        (when length-result
          (let* ((second (aref buffer (1+ position)))
                 (total (+ 1 header-bytes
                           (if (not (zerop (logand second #x80))) 4 0)
                           payload-length)))
            (when (not (zerop (logand second #x80)))
              (signal 'ghostel-websocket-unparseable-frame
                      '("A server WebSocket frame is masked")))
            (if (< (- length position) total)
                (setq stop t)
              (let ((frame
                     (ghostel-websocket-read-frame
                      (substring buffer position (+ position total)))))
                (setq position (+ position total))
                (setq stop (ghostel-websocket--process-frame ws frame))))))))
    (setf (ghostel-websocket-inflight-input ws)
          (substring buffer position)
          (ghostel-websocket-input-tail ws) nil
          (ghostel-websocket-input-length ws)
          (- length position))))

(defun ghostel-websocket--handshake-headers (header-block)
  "Parse HEADER-BLOCK into a case-folded alist."
  (let ((headers nil))
    (dolist (line (cdr (split-string header-block "\r\n")))
      (when (string-match "\\`\\([^:]+\\):[ \t]*\\(.*\\)\\'" line)
        (push (cons (downcase (string-trim (match-string 1 line)))
                    (string-trim (match-string 2 line)))
              headers)))
    headers))

(defun ghostel-websocket--handshake-error (ws type err)
  "Report ERR of TYPE for WS and close the process."
  (setf (ghostel-websocket-ready-state ws) 'closed)
  (ghostel-websocket-try-callback ws 'on-error type err)
  (unless (ghostel-websocket-close-callback-called ws)
    (setf (ghostel-websocket-close-callback-called ws) t)
    (ghostel-websocket-try-callback ws 'on-close))
  (ghostel-websocket--delete-process (ghostel-websocket-conn ws)))

(defun ghostel-websocket--accept-handshake (ws response remaining)
  "Validate RESPONSE and open WS with trailing REMAINING bytes."
  (let* ((headers (ghostel-websocket--handshake-headers response))
         (upgrade (cdr (assoc-string "upgrade" headers t)))
         (connection (cdr (assoc-string "connection" headers t)))
         (accept (cdr (assoc-string "sec-websocket-accept" headers t)))
         (selected (cdr (assoc-string "sec-websocket-protocol" headers t)))
         (protocols
          (ghostel-websocket--protocols
           (ghostel-websocket-protocols ws)))
         (valid t))
    (unless (and upgrade
                 (string-match-p "\\bwebsocket\\b" (downcase upgrade)))
      (setq valid nil))
    (unless (and connection
                 (let ((upgrade-token nil))
                   (dolist (token (split-string connection ","))
                     (when (equal (downcase (string-trim token)) "upgrade")
                       (setq upgrade-token t)))
                   upgrade-token))
      (setq valid nil))
    (unless (and accept
                 (ghostel-websocket-accept-string ws)
                 (equal accept (ghostel-websocket-accept-string ws)))
      (setq valid nil))
    (when selected
      (unless (and protocols (member selected protocols))
        (setq valid nil)))
    (if (not valid)
        (ghostel-websocket--handshake-error
         ws 'handshake
         (list 'ghostel-websocket-unparseable-frame
               "Invalid WebSocket 101 handshake"))
      (setf (ghostel-websocket-ready-state ws) 'open
            (ghostel-websocket-selected-protocol ws) selected
            (ghostel-websocket-inflight-input ws) remaining
            (ghostel-websocket-input-tail ws) nil
            (ghostel-websocket-input-length ws) (length remaining))
      (ghostel-websocket-try-callback ws 'on-open)
      (when (ghostel-websocket-openp ws)
        (condition-case err
            (when (> (length remaining) 0)
              (ghostel-websocket--process-buffer ws remaining))
          (ghostel-websocket-unparseable-frame
           (ghostel-websocket--handshake-error
            ws 'frame
            (cons 'ghostel-websocket-unparseable-frame (cdr err))))
          (error
           (ghostel-websocket--handshake-error ws 'frame err)))))))

(defun ghostel-websocket--outer-handshake (ws output)
  "Process a handshake fragment OUTPUT for WS."
  (let* ((old (or (ghostel-websocket-handshake-buffer ws) ""))
         (buffer (concat old output))
         (length (length buffer)))
    (setf (ghostel-websocket-handshake-buffer ws) buffer)
    (cond
     ((> length ghostel-websocket-max-handshake-size)
      (ghostel-websocket--handshake-error
       ws 'handshake
       (list 'ghostel-websocket-invalid-handshake
             "WebSocket handshake response is too large"))
      (setf (ghostel-websocket-handshake-buffer ws) nil))
     (t
      (let ((end (string-search "\r\n\r\n" buffer)))
        (unless (null end)
          (let* ((response (substring buffer 0 (+ end 4)))
                 (remaining (substring buffer (+ end 4)))
                 (lines (split-string response "\r\n"))
                 (status-line (or (car lines) ""))
                 (status nil))
            (when (string-match
                   "\\`HTTP/[0-9.]+[ \t]+\\([0-9][0-9][0-9]\\)"
                   status-line)
              (setq status (string-to-number (match-string 1 status-line))))
            (setf (ghostel-websocket-handshake-buffer ws) nil)
            (cond
             ((null status)
              (ghostel-websocket--handshake-error
               ws 'handshake
               (list 'ghostel-websocket-unparseable-frame
                     "Invalid HTTP status line")))
             ((not (= status 101))
              (ghostel-websocket--handshake-error
               ws 'handshake
               (list 'ghostel-websocket-received-error-http-response
                     status)))
             (t
              (ghostel-websocket--accept-handshake
               ws response remaining))))))))))

(defun ghostel-websocket-sentinel
    (url conn key protocols &optional _tail1 _tail2 _tail3)
  "Return a process sentinel for a WebSocket on CONN.
URL, KEY, PROTOCOLS and the final ignored arguments have the same
spelling as `ghostel-websocket-ensure-handshake'."
  (lambda (process change)
    (let ((ws (and process (ignore-errors
                            (process-get process :websocket)))))
      (when ws
        (if (eq (process-status process) 'open)
            (ignore-errors
              (ghostel-websocket-ensure-handshake
               url process key protocols nil nil nil))
          (unless (equal change "deleted\n")
            (let ((connecting
                   (eq (ghostel-websocket-ready-state ws) 'connecting)))
              (setf (ghostel-websocket-ready-state ws) 'closed)
              (when connecting
                (ghostel-websocket-try-callback
                 ws 'on-error 'sentinel
                 (list 'ghostel-websocket-connection-error change)))
              (unless (ghostel-websocket-close-callback-called ws)
                (setf (ghostel-websocket-close-callback-called ws) t)
                (ghostel-websocket-try-callback ws 'on-close)))))))))

(defun ghostel-websocket-outer-filter (ws output)
  "Feed OUTPUT from a WebSocket process to WS."
  (unless (ghostel-websocket-p ws)
    (error "Expected a ghostel-websocket"))
  (cond
   ((eq (ghostel-websocket-ready-state ws) 'connecting)
    (ghostel-websocket--outer-handshake ws output))
   ((memq (ghostel-websocket-ready-state ws) '(open closing))
    (condition-case err
        (progn
          (ghostel-websocket--append-input ws output)
          (catch 'ghostel-websocket-incomplete-frame
            (let ((total (ghostel-websocket--complete-frame-length ws)))
              (when total
                (let ((buffer (ghostel-websocket--input-buffer ws)))
                  (setf (ghostel-websocket-input-tail ws) nil
                        (ghostel-websocket-input-length ws)
                        (length buffer))
                  (ghostel-websocket--process-buffer ws buffer))))))
      (ghostel-websocket-incomplete-frame nil)
      (ghostel-websocket-unparseable-frame
       (ghostel-websocket--handshake-error
        ws 'frame
        (cons 'ghostel-websocket-unparseable-frame (cdr err))))
      (error
       (ghostel-websocket--handshake-error ws 'frame err))))
   (t nil)))

(provide 'ghostel-websocket)
;;; ghostel-websocket.el ends here
