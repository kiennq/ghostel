;;; rexel-port-forward.el --- Port forwards for rexel -*- lexical-binding: t; -*-

;; Author: Daniel Kraus <daniel@kraus.my>
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; TCP ports of the machine a Rex block runs on, forwarded to this one.
;; `rexel-port-forward' listens on a local port and relays each
;; connection to it through a tunnel block: a block without a view that
;; the server keeps in the session and that connects to the target for
;; every data stream its owner opens.  `rexel-port-forward-reverse'
;; forwards the other way: its tunnel block listens on a port of the
;; server's machine and has its owner open a data stream for every
;; connection, which rexel relays to a target this machine reaches.
;; A Unix socket can stand in for the port at either end, and
;; `rexel-forward-ssh-agent' forwards this machine's ssh agent that way.
;;
;; The server lists the ports the programs of a terminal listen on and
;; says when they change; `rexel-port-forward-new-ports' and
;; `rexel-port-forward-when-port-closes' say what follows from that.  A
;; link to localhost in a block buffer opens through a forward, see
;; `rexel-port-forward-links'.  rexel.el loads this file.

;;; Code:

(require 'browse-url)
(require 'cl-lib)
(require 'subr-x)
(require 'url-parse)
(require 'rexel-transfer)

(defvar rexel--conn)
(defvar rexel--session-id)
(defvar rexel--block-id)
(defvar rexel--exit-timeout)
(defvar rexel--writes-overdue)

(declare-function rexel--conn-host "rexel" (cl-x) t)
(declare-function rexel--conn-attaching "rexel" (cl-x) t)
(declare-function rexel--conn-client-id "rexel" (cl-x) t)
(declare-function rexel--conn-sessions "rexel" (cl-x) t)
(declare-function rexel--conn-name "rexel" (conn))
(declare-function rexel--ready-p "rexel" (conn))
(declare-function rexel--request "rexel" (conn method payload &optional callback))
(declare-function rexel--error-string "rexel" (err))
(declare-function rexel--ws-conn "rexel" (ws))
(declare-function rexel--ws-close "rexel" (ws &optional status reason))
(declare-function rexel--ws-ignore-close "rexel" (ws))
(declare-function rexel--ws-send-binary "rexel" (ws bytes))
(declare-function rexel--watched-write "rexel" (process on-stall write &optional size))
(declare-function rexel--open-data-ws "rexel"
                  (protocol hello on-message on-close &optional conn))
(declare-function rexel--hello "rexel" (ticket))
(declare-function rexel--handshake "rexel" (bytes))
(declare-function rexel--prompt-later "rexel" (function))
(declare-function rexel--choose "rexel" (prompt alist))
(declare-function rexel--ensure-block-buffer-context "rexel" ())

(defcustom rexel-port-forward-new-ports 'message
  "What happens when a program in a block starts to listen on a port.
`message' names the port in the echo area, t forwards it as
`rexel-port-forward' does, and nil does nothing.  This holds for the
blocks of servers on other machines, and for a port opened while rexel
is attached to the block's session."
  :type '(choice (const :tag "Name it in the echo area" message)
                 (const :tag "Forward it" t)
                 (const :tag "Nothing" nil))
  :group 'rexel)

(defcustom rexel-port-forward-when-port-closes 'remember
  "What happens to a forward when its block stops listening on the port.
`remember' closes the forward and opens it again, on the same local port
when that is free, once the block listens on the port again.  `close'
closes it for good, and `keep' leaves it open.  This holds for a port
the server listed for the block; a forward to another port or host stays
until `rexel-port-forward-close' or the end of its block."
  :type '(choice (const :tag "Close it, open it again with the port" remember)
                 (const :tag "Close it" close)
                 (const :tag "Keep it" keep))
  :group 'rexel)

(defcustom rexel-port-forward-links t
  "Whether a link to localhost in a block buffer opens through a forward.
With non-nil, opening an http or https link to localhost in a block of a
server on another machine forwards the link's port, as
`rexel-port-forward' does, and opens the link on the local port."
  :type 'boolean
  :group 'rexel)


;;; Forwards

(cl-defstruct (rexel--forward (:constructor rexel--make-forward) (:copier nil))
  "A local port forwarded to PORT on HOST, as the server of CONN reaches it.
With REVERSE it is a port of the server's machine, forwarded to PORT on
HOST as this machine reaches it.  BUFFER is the block buffer it was
opened from and SESSION that block's session, which holds the tunnel
block BLOCK, nil until the server made it.  MAKING is the mark of the
request for BLOCK while it is unanswered, THEN what to call once a
forward closed meanwhile has closed the block it gets, and TAKING
non-nil while BLOCK is taken back after a redial.  LISTENER is the
process listening on LISTEN-PORT and RELAYS are the connections it
accepted.  A reverse forward has no LISTENER: BLOCK listens on
LISTEN-PORT, nil until the server said that it does.
A Unix socket stands in for a port as its path, a string: PORT, with
HOST nil, for the target and LISTEN-PORT for where the forward listens.
WANT is where it was asked to listen, a port or a path, or nil.
With AGENT, the socket of an ssh agent on this machine, it is a reverse
forward of that agent to the terminals of SESSION: it has no BUFFER,
HOST or PORT, and its LISTEN-PORT is t once BLOCK listens."
  buffer conn session reverse host port listener listen-port want block making
  then taking relays agent)

(cl-defstruct (rexel--relay (:constructor rexel--make-relay) (:copier nil))
  "One connection to the port of FORWARD, relayed over a data stream.
CLIENT is the process of the local connection and WS the WebSocket of
the stream.  A reverse forward makes CLIENT, to its target, for the
connection REF that its tunnel block accepted; CLIENT is nil when that
failed.  STATE is nil until the tunnel block exists, `begin' while
the ticket is requested, `welcome' until the server answers the HELLO,
then `open' and at last `closed'.  OUT holds what waits to be written to
the stream and IN what waits for CLIENT, oldest first, each item bytes
or the symbol `eof'.  BACKLOG is the bytes CLIENT sent that are not
written yet.  BUSY has `out' or `in' while that side is written or a
timer is about to write it."
  forward client ref ws state out in (backlog 0) busy)

(defconst rexel--relay-backlog-bytes (* 1024 1024)
  "Bytes a relay holds for its stream before it stops reading its connection.")

(defconst rexel--relays-max 100
  "Connections a forward relays at a time; one more is refused.
A reverse forward leaves it unanswered, and the server resets it.
A forward whose target is its own local port, as one to a free port of a
server on this machine is, would relay each connection into the next.")

(defvar rexel--forwards nil
  "The open `rexel--forward's, newest first.")

(defvar-local rexel--forward-remembered nil
  "The forwards of this block that closed with their port, as (PORT . LISTENS).
LISTENS are the ports and sockets they listened on.  They are opened
again when the block listens on PORT again.")

(defconst rexel--tunnel-creator "com.superlogical.tunnel"
  "Creator name of Rex tunnel blocks.")

(defconst rexel--loopback-addresses '("127.0.0.1" "::1" "0.0.0.0" "::")
  "Addresses a port is bound to when the machine's localhost reaches it.")

(defun rexel--forward-find (conn host port &optional reverse listen)
  "Return the forward to PORT on HOST through CONN, or nil.
With REVERSE it is the reverse forward to there.  With LISTEN it is the
one that listens there or was asked to, and else one that listens on a
port."
  (seq-find (lambda (forward)
              (and (eq conn (rexel--forward-conn forward))
                   (equal port (rexel--forward-port forward))
                   (equal host (rexel--forward-host forward))
                   (eq (not reverse) (not (rexel--forward-reverse forward)))
                   (if listen
                       (member listen
                               (list (rexel--forward-want forward)
                                     (rexel--forward-listen-port forward)))
                     (not (stringp (rexel--forward-want forward))))))
            rexel--forwards))

(defun rexel--forward-of-block (conn bid)
  "Return the forward on CONN whose tunnel block is BID, or nil."
  (seq-find (lambda (forward)
              (and (eq conn (rexel--forward-conn forward))
                   (equal bid (rexel--forward-block forward))))
            rexel--forwards))

(defun rexel--forward-url (forward)
  "Return the URL of the port FORWARD listens on, on the machine it does.
For a socket, return its path."
  (let ((listen (rexel--forward-listen-port forward)))
    (if (stringp listen)
        listen
      (format "http://localhost:%d/" listen))))

(defun rexel--forward-target (forward)
  "Return the target of FORWARD as \"port N\", or \"HOST:N\" on another host.
For a socket, return its path."
  (let ((host (rexel--forward-host forward))
        (port (rexel--forward-port forward)))
    (cond ((stringp port) port)
          ((equal host "localhost") (format "port %d" port))
          (t (format "%s:%d" host port)))))

(defun rexel--forward-remote (forward)
  "Return the end of FORWARD on its server's machine, as \"port N on NAME\".
It is the target, the port or the socket a reverse forward listens on,
or the session of an ssh agent forward."
  (format "%s on %s"
          (cond ((rexel--forward-agent forward)
                 (let ((sid (rexel--forward-session forward)))
                   (format "the session %s"
                           (or (alist-get sid (rexel--conn-sessions
                                               (rexel--forward-conn forward))
                                          nil nil #'equal)
                               sid))))
                ((not (rexel--forward-reverse forward))
                 (rexel--forward-target forward))
                ((stringp (rexel--forward-want forward))
                 (rexel--forward-want forward))
                ((rexel--forward-listen-port forward)
                 (format "port %d" (rexel--forward-listen-port forward)))
                (t "a port"))
          (rexel--conn-name (rexel--forward-conn forward))))

(defun rexel--forward-name (forward)
  "Return what a message calls FORWARD, as \"forward to port N on NAME\"."
  (format (cond ((rexel--forward-agent forward) "ssh agent forward to %s")
                ((rexel--forward-reverse forward) "reverse forward from %s")
                (t "forward to %s"))
          (rexel--forward-remote forward)))

(defun rexel--forward-describe (forward)
  "Return a line saying what FORWARD forwards."
  (cond
   ((rexel--forward-agent forward)
    (format "this machine's ssh agent serves %s" (rexel--forward-remote forward)))
   ((rexel--forward-reverse forward)
    (format "%s forwards to %s%s" (rexel--forward-remote forward)
            (rexel--forward-target forward)
            (if (member (rexel--forward-host forward) '("localhost" nil))
                " here"
              "")))
   (t
    (format "%s forwards to %s"
            (rexel--forward-url forward) (rexel--forward-remote forward)))))

(defun rexel--forward-label (forward listen)
  "Return the label of the tunnel block of FORWARD, which listens on LISTEN.
It reads as the argument of ssh's -L, and after -R for a reverse forward;
that of an ssh agent forward names no port.
`rexel--forward-close-leftovers' knows a block of rexel by its start."
  (let ((host (rexel--forward-host forward))
        (port (rexel--forward-port forward)))
    (if (rexel--forward-agent forward)
        "rexel -R ssh-agent"
      (format "rexel %s%s:%s" (if (rexel--forward-reverse forward) "-R " "")
              listen (if host (format "%s:%d" host port) port)))))

(defun rexel--forward-port-free-p (port)
  "Return non-nil if nothing accepts connections on PORT of this machine."
  (not (or
        ;; A forward would relay a connection to its port.
        (seq-some (lambda (forward)
                    (and (not (rexel--forward-reverse forward))
                         (eql port (rexel--forward-listen-port forward))))
                  rexel--forwards)
        ;; Emacs binds with SO_REUSEADDR: a listener on 127.0.0.1 takes the
        ;; connections of one on every address, and a program on ::1 alone
        ;; those to localhost, which a forward's URL names.
        (seq-some (lambda (address)
                    (ignore-errors
                      (delete-process
                       (make-network-process
                        :name "rexel-probe" :host (car address) :service port
                        :family (cdr address) :noquery t))
                      t))
                  '(("127.0.0.1" . ipv4) ("::1" . ipv6))))))

(defun rexel--forward-free-socket (path)
  "Delete the Unix socket at PATH of this machine that nothing listens on.
Signal an error for one that is or may be in use, and for another file."
  (when-let* ((attributes (file-attributes path)))
    (cond ((not (eq ?s (aref (file-attribute-modes attributes) 0)))
           (user-error "%s is no socket" path))
          ;; A connection to a forward's socket would open a relay.
          ((seq-some (lambda (forward)
                       (and (rexel--forward-listener forward)
                            (stringp (rexel--forward-listen-port forward))
                            (file-equal-p
                             path (rexel--forward-listen-port forward))))
                     rexel--forwards)
           (user-error "A forward listens on %s" path))
          ;; A connection that fails for want of permission tells nothing.
          ((not (file-writable-p path))
           (user-error "No permission to connect to %s, which may be in use"
                       path))
          ;; Only a connection the socket refuses tells that nothing listens.
          ((condition-case nil
               (progn
                 (delete-process
                  (make-network-process :name "rexel-probe" :family 'local
                                        :service path :noquery t))
                 t)
             (file-error nil))
           (user-error "A program listens on %s" path))
          (t (delete-file path)))))

(defun rexel--forward-listen (forward preferred)
  "Return a process listening on this machine for the connections of FORWARD.
With PREFERRED a path, it listens on that Unix socket, which only this
user can connect to, and signals a `user-error' when it cannot.  Else it
listens on 127.0.0.1, on port PREFERRED, or on a free port when that one
is taken or nil."
  (cl-flet ((listen (&rest where)
              (apply #'make-network-process
                     :name (concat "rexel " (rexel--forward-name forward))
                     :server t :coding 'binary :noquery t
                     :plist (list :forward forward)
                     :filter #'rexel--relay-filter
                     :sentinel #'rexel--relay-sentinel
                     where)))
    (if (stringp preferred)
        (condition-case err
            (progn (rexel--forward-free-socket preferred)
                   (with-file-modes #o600
                     (listen :family 'local :service preferred)))
          (user-error (signal (car err) (cdr err)))
          (error (user-error "Cannot listen on %s: %s" preferred
                             (error-message-string err))))
      (or (and preferred (rexel--forward-port-free-p preferred)
               (ignore-errors
                 (listen :host "127.0.0.1" :family 'ipv4 :service preferred)))
          (listen :host "127.0.0.1" :family 'ipv4 :service t)))))

(defun rexel--forward-open (host port &optional listen reverse)
  "Forward a port of this machine to PORT on HOST; return the forward.
HOST is as the server of this buffer's block reaches it.  The local port
is LISTEN, by default PORT, or a free one when that is taken.  With
REVERSE, forward a port of the server's machine, LISTEN if given, to
PORT on HOST as this machine reaches it.  PORT, with HOST nil, and
LISTEN can each be the path of a Unix socket instead.  A forward the
connection has to the target already is returned as it is; with LISTEN,
only one that listens there or was asked to."
  (or (rexel--forward-find rexel--conn host port reverse listen)
      (let ((forward (rexel--make-forward
                      :buffer (current-buffer) :conn rexel--conn
                      :session rexel--session-id :reverse reverse
                      :host host :port port :want listen)))
        (unless reverse
          (let ((listener (rexel--forward-listen
                           forward (or listen (and (integerp port) port)))))
            (setf (rexel--forward-listener forward) listener
                  (rexel--forward-listen-port forward)
                  (process-contact listener :service))))
        (push forward rexel--forwards)
        (rexel--forward-make-block forward)
        forward)))

(defun rexel--forward-make-block (forward &optional again)
  "Have the server make the tunnel block of FORWARD.
The connections accepted meanwhile are relayed once it exists.  The
block of a reverse forward listens where the forward did or was asked
to, else on its target's port number, else on a port the server picks.
After a first `conflict' on a port or of an ssh agent forward the block
is asked for once more, with AGAIN, which leaves the port to the server;
any other error closes FORWARD."
  (let* ((conn (rexel--forward-conn forward))
         (sid (rexel--forward-session forward))
         (reverse (rexel--forward-reverse forward))
         (agent (rexel--forward-agent forward))
         (host (rexel--forward-host forward))
         (port (rexel--forward-port forward))
         (want (rexel--forward-want forward))
         (listen (cond ((not reverse) (rexel--forward-listen-port forward))
                       ((stringp want) want)
                       (again 0)
                       (t (or (rexel--forward-listen-port forward) want
                              (and (integerp port) port) 0))))
         (target (cond ((stringp port) port)
                       (port (format "%s:%d" host port))))
         (mark (list nil)))
    (setf (rexel--forward-block forward) nil
          (rexel--forward-taking forward) nil
          (rexel--forward-making forward) mark)
    (rexel--request
     conn "session.new_block"
     `((session_id . ,sid)
       (flavor . ,(concat rexel--tunnel-creator (if reverse ".listen" ".dial")))
       (options . ,(cond
                    (agent '((ssh_agent . t) (client_target . "ssh-agent")))
                    (reverse `(,(cons (if (stringp listen) 'path 'port) listen)
                               (client_target . ,target)))
                    (t `(,@(if (stringp port)
                               `((path . ,port))
                             `((host . ,host) (port . ,port)))
                         (client_address
                          . ,(if (stringp listen)
                                 listen
                               (format "127.0.0.1:%d" listen)))))))
       (label . ,(rexel--forward-label forward listen)))
     (lambda (result err)
       (let ((bid (alist-get 'block_id result))
             (current (eq mark (rexel--forward-making forward))))
         (when current
           (setf (rexel--forward-making forward) nil))
         (cond
          ;; The forward closed meanwhile, or a later request makes its block.
          ((not (and current (memq forward rexel--forwards)))
           (let ((then (and current
                            (cl-shiftf (rexel--forward-then forward) nil))))
             (cond (bid (rexel--forward-close-block conn sid bid then))
                   (then (funcall then)))))
          ;; A session has one agent tunnel at a time.
          ((and agent (not again) (equal (alist-get 'code err) "conflict"))
           (rexel--forward-replace-agent forward))
          ;; The port is taken on the server's machine.
          ((and reverse (not again) (integerp listen) (> listen 0)
                (equal (alist-get 'code err) "conflict"))
           (rexel--forward-make-block forward t))
          (err
           (message "rexel: cannot open the %s: %s"
                    (rexel--forward-name forward) (rexel--error-string err))
           (rexel--forward-close forward))
          (t
           (setf (rexel--forward-block forward) bid)
           (rexel--forward-start-relays forward)
           (cond (agent (rexel--forward-listens forward t))
                 ((not reverse))
                 ((eql listen 0) (rexel--forward-ask-port forward))
                 (t (rexel--forward-listens forward listen))))))))))

(defun rexel--forward-replace-agent (forward)
  "Close the ssh agent tunnel in the session of FORWARD, then make its block.
The tunnel is another client's, or one this client left behind, which
may have been closed by now."
  (let* ((conn (rexel--forward-conn forward))
         (sid (rexel--forward-session forward))
         (pending 1))
    (cl-flet ((done ()
                (when (and (zerop (cl-decf pending))
                           (memq forward rexel--forwards))
                  (rexel--forward-make-block forward t))))
      (rexel--request
       conn "session.list_blocks" `((session_id . ,sid))
       (lambda (result _err)
         (seq-doseq (block (alist-get 'blocks result))
           (when (equal (alist-get 'flavor block)
                        (concat rexel--tunnel-creator ".listen"))
             (let ((bid (alist-get 'block_id block)))
               (cl-incf pending)
               (rexel--request
                conn (concat rexel--tunnel-creator ".info")
                `((session_id . ,sid) (block_id . ,bid))
                (lambda (info _err)
                  (if (and (alist-get 'ssh_agent info)
                           (memq forward rexel--forwards))
                      (rexel--forward-close-block conn sid bid #'done)
                    (done)))))))
         (done))))))

(defun rexel--forward-ask-port (forward)
  "Ask the server for the port the block of the reverse FORWARD listens on."
  (let ((bid (rexel--forward-block forward)))
    (rexel--request
     (rexel--forward-conn forward) (concat rexel--tunnel-creator ".info")
     `((session_id . ,(rexel--forward-session forward)) (block_id . ,bid))
     (lambda (result err)
       (when (and (memq forward rexel--forwards)
                  (equal bid (rexel--forward-block forward)))
         (let ((address (alist-get 'address result)))
           (if (and address (string-match ":\\([0-9]+\\)\\'" address))
               (rexel--forward-listens
                forward (string-to-number (match-string 1 address)))
             (message "rexel: cannot open the %s: %s" (rexel--forward-name forward)
                      (if err (rexel--error-string err) "the server names no port"))
             (rexel--forward-close forward))))))))

(defun rexel--forward-listens (forward port)
  "Note that the block of the reverse FORWARD listens on PORT.
PORT can be a socket's path.  Show the forward when it did not before."
  (unless (equal port (cl-shiftf (rexel--forward-listen-port forward) port))
    (rexel--forward-show forward)))

(defun rexel--forward-ready-p (forward)
  "Return non-nil when a stream of FORWARD can be opened.
It needs the tunnel block, owned by this client, and a connection
attached to the block's session."
  (let ((conn (rexel--forward-conn forward)))
    (and (rexel--forward-block forward)
         (not (rexel--forward-taking forward))
         (rexel--ready-p conn)
         (not (member (rexel--forward-session forward)
                      (rexel--conn-attaching conn))))))

(defun rexel--forward-start-relays (forward)
  "Start the relays of FORWARD that wait for a stream, once one can open."
  (when (rexel--forward-ready-p forward)
    (dolist (relay (reverse (rexel--forward-relays forward)))
      (unless (rexel--relay-state relay)
        (rexel--relay-start relay)))))

(defun rexel--forward-close-block (conn sid bid &optional then)
  "Close the tunnel block BID of session SID on CONN, then call THEN.
THEN is called at once when CONN cannot take the request."
  (let ((then (or then #'ignore)))
    (if (not (rexel--ready-p conn))
        (funcall then)
      (condition-case nil
          (rexel--request conn "block.close"
                          `((session_id . ,sid) (block_id . ,bid))
                          (lambda (&rest _) (funcall then)))
        (error (funcall then))))))

(defun rexel--forward-close (forward &optional then)
  "Close FORWARD: its listener, its connections and its tunnel block.
Call THEN once the server has answered, or at once without a block.  A block
still being made is closed when it arrives, and THEN called after that."
  (if (not (memq forward rexel--forwards))
      (when then (funcall then))
    (setq rexel--forwards (delq forward rexel--forwards))
    (when-let* ((listener (rexel--forward-listener forward)))
      (when (process-live-p listener)
        (delete-process listener))
      ;; Emacs leaves the file of a socket it listened on.
      (when (stringp (rexel--forward-listen-port forward))
        (ignore-errors (delete-file (rexel--forward-listen-port forward)))))
    (mapc #'rexel--relay-close (copy-sequence (rexel--forward-relays forward)))
    (let ((bid (rexel--forward-block forward))
          (conn (rexel--forward-conn forward)))
      (cond (bid (rexel--forward-close-block
                  conn (rexel--forward-session forward) bid then))
            ((and (rexel--forward-making forward) (rexel--ready-p conn))
             (setf (rexel--forward-then forward) then))
            (then (funcall then))))))

(defun rexel--forwards-close (forwards &optional then)
  "Close FORWARDS and call THEN once the server has answered for each."
  (let ((pending (1+ (length forwards))))
    (cl-flet ((done ()
                (when (and (zerop (cl-decf pending)) then)
                  (funcall then))))
      (dolist (forward forwards)
        (rexel--forward-close forward #'done))
      (done))))

(defun rexel--buffer-forwards (buf)
  "Return the forwards opened from the block buffer BUF."
  (seq-filter (lambda (forward) (eq buf (rexel--forward-buffer forward)))
              rexel--forwards))

(defun rexel--session-forwards (conn &optional sid)
  "Return the forwards whose tunnel blocks session SID on CONN holds.
Without SID, return those of every session on CONN."
  (seq-filter (lambda (forward)
                (and (eq conn (rexel--forward-conn forward))
                     (or (null sid)
                         (equal sid (rexel--forward-session forward)))))
              rexel--forwards))

(defun rexel--forward-block-closed (conn bid)
  "Close the forward on CONN whose tunnel block BID closed on the server."
  (when-let* ((forward (rexel--forward-of-block conn bid)))
    (setf (rexel--forward-block forward) nil)
    (rexel--forward-close forward)
    (message "rexel: the %s was closed on the server"
             (rexel--forward-name forward))))

(defun rexel--forwards-resume (conn sid)
  "Take back the tunnel blocks of session SID on CONN after a redial.
A block that cannot be taken is closed, if the server still has it, and
made again, as is one whose request went with the connection.  The
relays whose ticket was requested on the dropped connection ask again."
  (dolist (forward (rexel--session-forwards conn sid))
    (dolist (relay (rexel--forward-relays forward))
      (when (eq (rexel--relay-state relay) 'begin)
        (setf (rexel--relay-state relay) nil)))
    (if-let* ((bid (rexel--forward-block forward)))
        (progn
          ;; A tunnel has no owner once its owner's connection dropped, and
          ;; only its owner may open its streams.
          (setf (rexel--forward-taking forward) t)
          (rexel--request
           conn "session.own_block"
           `((session_id . ,sid) (block_ids . ,(vector bid)) (mode . "take"))
           (lambda (_result err)
             (when (and (memq forward rexel--forwards)
                        (equal bid (rexel--forward-block forward)))
               (setf (rexel--forward-taking forward) nil)
               (if err
                   (progn (rexel--forward-close-block conn sid bid)
                          ;; An agent tunnel another client made meanwhile
                          ;; stays.
                          (rexel--forward-make-block
                           forward (and (rexel--forward-agent forward) t)))
                 (rexel--forward-start-relays forward)
                 ;; The answer naming its port went with the connection.
                 (when (and (rexel--forward-reverse forward)
                            (not (rexel--forward-listen-port forward)))
                   (rexel--forward-ask-port forward)))))))
      (rexel--forward-make-block forward))))

(defun rexel--forwards-move (forwards sid)
  "Make the tunnel blocks of FORWARDS again in session SID.
Their blocks are in the session their buffers' tab left, which they
would keep from being empty.  Each is made once the old one closed,
which frees a reverse forward's port.  A block still being made stays."
  (dolist (forward forwards)
    (let ((conn (rexel--forward-conn forward))
          (old (rexel--forward-session forward))
          (bid (rexel--forward-block forward)))
      (unless (rexel--forward-making forward)
        (setf (rexel--forward-session forward) sid
              (rexel--forward-block forward) nil)
        (mapc #'rexel--relay-close (copy-sequence (rexel--forward-relays forward)))
        (cl-flet ((make ()
                    (when (memq forward rexel--forwards)
                      (rexel--forward-make-block forward))))
          (if bid
              (rexel--forward-close-block conn old bid #'make)
            (make)))))))

(defun rexel--forward-close-leftovers (conn sid &optional then)
  "Close the tunnel blocks a rexel left behind in session SID on CONN.
Those have a label as `rexel--forward-label' makes it and no owner: a
tunnel loses its owner when the owner's connection ends.  After a redial
they include this client's own, which it still owns if the server resumed
it: the block of a forward closed while the connection was down, and one
whose making the server never confirmed.  While a forward is being made,
a block this client owns can be that forward's and stays.
Call THEN once the server has answered for each."
  (let ((pending 1))
    (cl-flet ((done ()
                (when (and (zerop (cl-decf pending)) then)
                  (funcall then))))
      (if (not (rexel--conn-host conn))
          (done)
        (rexel--request
         conn "session.list_blocks" `((session_id . ,sid))
         (lambda (result _err)
           (seq-doseq (block (alist-get 'blocks result))
             (let ((bid (alist-get 'block_id block))
                   (owner (alist-get 'owner block)))
               (when (and (equal (alist-get 'creator_name block) rexel--tunnel-creator)
                          (string-prefix-p "rexel " (or (alist-get 'label block) ""))
                          (or (null owner)
                              (and (equal owner (rexel--conn-client-id conn))
                                   (not (seq-some #'rexel--forward-making
                                                  (rexel--session-forwards conn sid)))))
                          (not (seq-some (lambda (forward)
                                           (equal bid (rexel--forward-block forward)))
                                         rexel--forwards)))
                 (cl-incf pending)
                 (rexel--forward-close-block conn sid bid #'done))))
           (done)))))))

(defun rexel--forwards-leave (&optional conn)
  "Close the tunnel blocks of the forwards on CONN, by default of all.
This is for an Emacs about to leave the server.  Wait up to
`rexel--exit-timeout' seconds for the server's answers."
  (when-let* ((forwards (if conn
                            (rexel--session-forwards conn)
                          (copy-sequence rexel--forwards))))
    (let ((end (+ (float-time) rexel--exit-timeout))
          done)
      (rexel--forwards-close forwards (lambda () (setq done t)))
      (while (and (not done) (< (float-time) end))
        (accept-process-output nil 0.05)))))


;;; Relays

(defun rexel--relay-of (process)
  "Return the relay of PROCESS, a connection a forward's listener accepted.
A new one is started when its forward can open a stream, and waits for
that otherwise.  A connection to a forward that closed, or that relays
`rexel--relays-max' already, is closed and has no relay."
  (or (process-get process :relay)
      (let ((forward (process-get process :forward)))
        (if (or (not (memq forward rexel--forwards))
                (>= (length (rexel--forward-relays forward)) rexel--relays-max))
            (ignore (delete-process process))
          (let ((relay (rexel--make-relay :forward forward :client process)))
            (process-put process :relay relay)
            (push relay (rexel--forward-relays forward))
            (when (rexel--forward-ready-p forward)
              (rexel--relay-start relay))
            relay)))))

(defun rexel--relay-sentinel (process _change)
  "Start the relay of an accepted PROCESS and end the one of a closed one.
A connection made for a reverse forward gets what waited for it to open.
Emacs closes a connection whose peer ends its side, so what the other
side of the stream still sends then is lost."
  (when-let* ((forward (process-get process :forward))
              ((not (eq process (rexel--forward-listener forward)))))
    (if (process-live-p process)
        (when-let* ((relay (rexel--relay-of process))
                    ((rexel--relay-in relay)))
          (rexel--relay-later relay 'in))
      (when-let* ((relay (process-get process :relay)))
        (rexel--relay-queue relay 'out 'eof)))))

(defun rexel--relay-filter (process bytes)
  "Send BYTES, which the local connection PROCESS sent, to its stream.
They go in messages a Unix socket's send buffer takes at once.  A connection
far ahead of its stream is not read until the stream has caught up."
  (when-let* ((relay (rexel--relay-of process)))
    (when (> (cl-incf (rexel--relay-backlog relay) (length bytes))
             rexel--relay-backlog-bytes)
      (set-process-filter process t))
    (apply #'rexel--relay-queue relay 'out
           (seq-partition bytes rexel--upload-chunk-bytes))))

(defun rexel--forward-requested (conn bid event)
  "Relay the connection the tunnel block BID on CONN accepted to its target.
EVENT is the payload of the block's `connection_requested' event.
One that names another client is ignored."
  (when-let* ((forward (rexel--forward-of-block conn bid))
              ;; Every client of the session gets the event, and only the one it
              ;; names may open the connection's stream.
              ((equal (alist-get 'client event) (rexel--conn-client-id conn)))
              ((< (length (rexel--forward-relays forward)) rexel--relays-max)))
    (let ((relay (rexel--make-relay :forward forward
                                    :ref (alist-get 'ref event))))
      (push relay (rexel--forward-relays forward))
      (setf (rexel--relay-client relay)
            (ignore-errors
              (apply #'make-network-process
                     :name (concat "rexel " (rexel--forward-name forward))
                     :nowait t :coding 'binary :noquery t
                     :plist (list :forward forward :relay relay)
                     :filter #'rexel--relay-filter
                     :sentinel #'rexel--relay-sentinel
                     (let ((host (rexel--forward-host forward))
                           (port (rexel--forward-port forward)))
                       (if host
                           (list :host host :service port)
                         (list :family 'local
                               :service (or (rexel--forward-agent forward)
                                            port)))))))
      ;; The server resets a connection whose stream is not opened within
      ;; 30 s, so the stream does not wait for the target.  One to a target
      ;; that cannot be reached is opened too, and ended at once: no
      ;; sentinel tells of a socket that is gone.
      (rexel--relay-start relay)
      (unless (process-live-p (rexel--relay-client relay))
        (rexel--relay-queue relay 'out 'eof)))))

(defun rexel--relay-start (relay)
  "Ask for the data stream of RELAY and connect it."
  (let ((forward (rexel--relay-forward relay)))
    (setf (rexel--relay-state relay) 'begin)
    (condition-case nil
        (rexel--request
         (rexel--forward-conn forward) "data.connect"
         `((session_id . ,(rexel--forward-session forward))
           (block_id . ,(rexel--forward-block forward))
           (data_ref_id . ,(or (rexel--relay-ref relay)
                               (concat "conn:" (rexel--uuid))))
           (subprotocol . "rex.data.bytes.v1"))
         (lambda (result err)
           (cond
            ((eq (rexel--relay-state relay) 'closed))
            (err
             (message "rexel: %s: %s"
                      (rexel--forward-name forward) (rexel--error-string err))
             (rexel--relay-close relay))
            (t
             (condition-case nil
                 (rexel--relay-connect relay (alist-get 'ticket result))
               (error (rexel--relay-close relay)))))))
      (error (rexel--relay-close relay)))))

(defun rexel--relay-connect (relay ticket)
  "Connect the stream of RELAY to the data endpoint with TICKET."
  (setf (rexel--relay-state relay) 'welcome
        (rexel--relay-ws relay)
        (rexel--open-data-ws
         "rex.data.bytes.v1" (rexel--hello ticket)
         (lambda (_ws bytes)
           (rexel--on-relay-message relay bytes))
         (lambda (_ws) (rexel--relay-close relay))
         (rexel--forward-conn (rexel--relay-forward relay)))))

(defun rexel--on-relay-message (relay bytes)
  "Handle BYTES, one message of the data stream of RELAY.
After the WELCOME every message is for the local connection, and an
empty one says that the other side sends no more."
  (pcase (rexel--relay-state relay)
    ('welcome
     (if (eq (rexel--handshake bytes) 'welcome)
         (progn
           (setf (rexel--relay-state relay) 'open)
           (rexel--relay-later relay 'out))
       (rexel--relay-close relay)))
    ('open
     (if (string-empty-p bytes)
         (rexel--relay-queue relay 'in 'eof)
       (if (> (+ (apply #'+
                        (mapcar (lambda (item)
                                  (if (stringp item) (length item) 0))
                                (rexel--relay-in relay)))
                 (length bytes))
              rexel--relay-backlog-bytes)
           (rexel--relay-close relay)
         (rexel--relay-queue relay 'in bytes))))))

(defun rexel--relay-queue (relay side &rest items)
  "Queue ITEMS for SIDE of RELAY and have that side's queue written.
SIDE is `out' for the stream or `in' for the local connection, and an
item bytes or the symbol `eof'."
  (unless (eq (rexel--relay-state relay) 'closed)
    (if (eq side 'out)
        (progn (cl-callf nconc (rexel--relay-out relay) items)
               (rexel--relay-send relay))
      (cl-callf nconc (rexel--relay-in relay) items)
      (rexel--relay-later relay 'in))))

(defun rexel--relay-later (relay side &optional delay)
  "Write what SIDE of RELAY has queued from a timer, after DELAY seconds.
A message handler must not wait for room in a socket.  The native WebSocket
decoder runs message handlers in turn; a filter running again inside such
a wait would handle later frames before the rest of these."
  (unless (memq side (rexel--relay-busy relay))
    (push side (rexel--relay-busy relay))
    (run-at-time (or delay 0) nil
                 (lambda ()
                   (setf (rexel--relay-busy relay)
                         (delq side (rexel--relay-busy relay)))
                   (if (eq side 'out)
                       (rexel--relay-send relay)
                     (rexel--relay-deliver relay))))))

(defun rexel--relay-send (relay)
  "Write the next item queued for the stream of RELAY.
Those after it go from a timer each, as an upload's chunks do: a message
written before the server read the last one waits 20 ms for room.
At `eof' the stream sends one empty binary frame, then closes with 1000."
  (when (and (eq (rexel--relay-state relay) 'open)
             (not (memq 'out (rexel--relay-busy relay))))
    (if rexel--writes-overdue
        (rexel--relay-later relay 'out 0.01)
      (when-let* ((item (pop (rexel--relay-out relay))))
        (let ((ws (rexel--relay-ws relay))
              (process (rexel--ws-conn (rexel--relay-ws relay)))
              (client (rexel--relay-client relay))
              accepted)
          (push 'out (rexel--relay-busy relay))
          (unwind-protect
              (condition-case nil
                  (setq accepted
                        (rexel--watched-write
                         process (lambda () (rexel--relay-close relay))
                         (lambda ()
                           (if (stringp item)
                               (rexel--ws-send-binary ws item)
                             (rexel--ws-ignore-close ws)
                             (let ((empty-accepted
                                    (rexel--ws-send-binary ws "")))
                               (if empty-accepted
                                   (progn
                                     (rexel--ws-close ws 1000 "")
                                     t)
                                 nil))))
                         (if (stringp item) (length item) 0)))
                (error
                 (setq accepted nil)
                 (rexel--relay-close relay)))
            (setf (rexel--relay-busy relay)
                  (delq 'out (rexel--relay-busy relay))))
          (if accepted
              (progn
                (unless (stringp item)
                  (rexel--relay-close relay))
                (when (and (stringp item)
                           (< (cl-decf (rexel--relay-backlog relay) (length item))
                              (/ rexel--relay-backlog-bytes 2))
                           (eq (process-filter client) t)
                           (process-live-p client))
                  (set-process-filter client #'rexel--relay-filter))
                (when (and (eq (rexel--relay-state relay) 'open)
                           (rexel--relay-out relay))
                  (rexel--relay-later relay 'out (rexel--upload-pause ws))))
            ;; The bounded native send queue was full.  Put this item back
            ;; at the front and retry it without advancing backlog or offsets.
            (when (eq (rexel--relay-state relay) 'open)
              (push item (rexel--relay-out relay))
              (rexel--relay-later relay 'out 0.01))))))))

(defun rexel--relay-connecting-p (relay)
  "Return non-nil while the local connection of RELAY is being made."
  (when-let* ((client (rexel--relay-client relay)))
    (eq (process-status client) 'connect)))

(defun rexel--relay-deliver (relay)
  "Write the items queued for the local connection of RELAY, oldest first.
At `eof' the connection is told that no more follows; it stays open for
what it still sends.  A connection that is still being made takes
nothing yet."
  (when (and (eq (rexel--relay-state relay) 'open)
             (not (memq 'in (rexel--relay-busy relay)))
             (not (rexel--relay-connecting-p relay)))
    (let* ((client (rexel--relay-client relay))
           items)
      (push 'in (rexel--relay-busy relay))
      (unwind-protect
          (condition-case nil
              ;; What is queued during a write is written after it.
              (while (setq items (cl-shiftf (rexel--relay-in relay) nil))
                (dolist (item items)
                  (when (process-live-p client)
                    (if (eq item 'eof)
                        (process-send-eof client)
                      (rexel--watched-write
                       client (lambda () (rexel--relay-close relay))
                       (lambda () (process-send-string client item))
                       (length item))))))
            (error (rexel--relay-close relay)))
        (setf (rexel--relay-busy relay)
              (delq 'in (rexel--relay-busy relay)))))))

(defun rexel--relay-close (relay)
  "End RELAY: close its local connection and drop its stream."
  (unless (eq (rexel--relay-state relay) 'closed)
    (setf (rexel--relay-state relay) 'closed)
    (let ((forward (rexel--relay-forward relay)))
      (setf (rexel--forward-relays forward)
            (delq relay (rexel--forward-relays forward))))
    ;; A connection that failed is no live process, and one all the same.
    (when-let* ((client (rexel--relay-client relay)))
      (delete-process client))
    (when-let* ((ws (rexel--relay-ws relay)))
      (rexel--ws-ignore-close ws)
      (ignore-errors (rexel--ws-close ws nil nil)))))


;;; Listening ports

(defvar-local rexel--ports 'unknown
  "The ports the programs of this block listen on, or `unknown'.
Each is (PORT HOST LABEL), see `rexel--ports-parse'.")

(defun rexel--ports-complete-p (result)
  "Return non-nil if a port missing from RESULT is closed.
RESULT is a reply of the terminal's `ports' method or the payload of its
`ports_changed' event."
  (and (equal (alist-get 'status result) "ok")
       (not (alist-get 'truncated result))))

(defun rexel--ports-parse (result)
  "Return the ports in RESULT as (PORT HOST LABEL)s, lowest port first.
RESULT is as for `rexel--ports-complete-p'.  HOST is where the block's
server reaches PORT: \"localhost\" for a port bound to a loopback address
or to every address, else the address.  LABEL names the process holding
the port, or is nil."
  (let (ports)
    (seq-doseq (entry (alist-get 'ports result))
      (let* ((port (alist-get 'port entry))
             (address (alist-get 'address entry))
             (host (if (member address rexel--loopback-addresses)
                       "localhost"
                     address))
             (known (assq port ports)))
        (when (equal (alist-get 'protocol entry) "tcp")
          (cond ((null known)
                 (push (list port host
                             (rexel--ports-label
                              (alist-get 'pid entry)
                              (alist-get 'processes result)))
                       ports))
                ((equal host "localhost")
                 (setcar (cdr known) host))))))
    (sort ports (lambda (a b) (< (car a) (car b))))))

(defun rexel--ports-label (pid processes)
  "Return a name for the process PID among PROCESSES, or nil.
It is the last part of its script, its argv0 or its name, whichever the
server gives first."
  (when-let* ((process (seq-find (lambda (p) (eql pid (alist-get 'pid p)))
                                 processes))
              (name (or (alist-get 'script process) (alist-get 'argv0 process)
                        (alist-get 'name process))))
    (file-name-nondirectory name)))

(defun rexel--ports-request (callback)
  "Call CALLBACK in this buffer with the server's list of the block's ports.
The list is as for `rexel--ports-complete-p'."
  (let ((buf (current-buffer)))
    (rexel--request
     rexel--conn "com.superlogical.terminal.ports"
     `((session_id . ,rexel--session-id) (block_id . ,rexel--block-id))
     (lambda (result err)
       (cond (err (message "rexel: terminal.ports: %s" (rexel--error-string err)))
             ((buffer-live-p buf)
              (with-current-buffer buf (funcall callback result))))))))

(defun rexel--ports-note (result)
  "Remember the ports in RESULT for this block and return those new in it.
RESULT is as for `rexel--ports-complete-p'.  Nothing is new in the first
list.  A list that may leave out ports forgets none."
  (let* ((ports (rexel--ports-parse result))
         (old rexel--ports)
         (known (listp old)))
    (setq rexel--ports
          (if (or (not known) (rexel--ports-complete-p result))
              ports
            (append ports (seq-remove (lambda (entry) (assq (car entry) ports))
                                      old))))
    (and known
         (seq-remove (lambda (entry) (assq (car entry) old)) ports))))

(defun rexel--ports-update (result)
  "Follow RESULT, the server's list of the ports this block listens on.
Close the forwards of the ports gone from it and open or name those new
in it, as `rexel-port-forward-when-port-closes' and
`rexel-port-forward-new-ports' say.  RESULT is as for
`rexel--ports-complete-p'."
  (when (rexel--conn-host rexel--conn)
    (let* ((old rexel--ports)
           (new (rexel--ports-note result))
           (ports (rexel--ports-parse result))
           named)
      (when (and (listp old) (rexel--ports-complete-p result)
                 (not (eq rexel-port-forward-when-port-closes 'keep)))
        (dolist (forward (rexel--buffer-forwards (current-buffer)))
          (let ((port (rexel--forward-port forward))
                (host (rexel--forward-host forward)))
            (when (and (not (rexel--forward-reverse forward))
                       (integerp port)
                       (equal host (nth 1 (assq port old)))
                       (not (equal host (nth 1 (assq port ports)))))
              (when (eq rexel-port-forward-when-port-closes 'remember)
                (push (rexel--forward-listen-port forward)
                      (alist-get port rexel--forward-remembered)))
              (rexel--forward-close forward)
              (message "rexel: %s: port %d closed, and its forward"
                       (buffer-name) port)))))
      (pcase-dolist (`(,port ,host ,label) ports)
        (let ((listens (alist-get port rexel--forward-remembered)))
          (cond
           ((rexel--forward-find rexel--conn host port)
            (setf (alist-get port rexel--forward-remembered nil t) nil))
           ((or listens (and (assq port new)
                             (eq rexel-port-forward-new-ports t)))
            (setf (alist-get port rexel--forward-remembered nil t) nil)
            (dolist (listen (or listens (list nil)))
              ;; A socket can be in use by now.
              (condition-case err
                  (message "rexel: %s"
                           (rexel--forward-describe
                            (rexel--forward-open host port listen)))
                (user-error
                 (message "rexel: %s: %s" (buffer-name)
                          (error-message-string err))))))
           ((and (assq port new) (eq rexel-port-forward-new-ports 'message))
            (push (format "%s listens on port %d" (or label "a program") port)
                  named)))))
      (when named
        (message "rexel: %s: %s (%s forwards)" (buffer-name)
                 (string-join (nreverse named) ", ")
                 (substitute-command-keys "\\[rexel-port-forward]"))))))

(defun rexel--ports-fetch ()
  "Ask the server for this block's ports and follow its answer."
  (rexel--ports-request #'rexel--ports-update))


;;; Links

(defconst rexel--forward-handler
  (cons (concat "\\`https?://\\(?:localhost\\|127\\.0\\.0\\.1\\|0\\.0\\.0\\.0"
                "\\|\\[::1?\\]\\)\\(?:[:/?#]\\|\\'\\)")
        #'rexel--forward-browse)
  "The entry of `browse-url-handlers' for links to localhost in block buffers.")

(defun rexel--forward-browse (url &rest args)
  "Open URL, a link to localhost, with ARGS as `browse-url' does.
In a block buffer of a server on another machine, forward the link's port
first and open the link on the local port; see `rexel-port-forward-links'."
  (when (and rexel-port-forward-links
             (ignore-errors (rexel--forward-ensure-context) t))
    (let* ((parsed (url-generic-parse-url url))
           (forward (rexel--forward-open "localhost" (url-port parsed))))
      (unless (member (url-host parsed) '("localhost" "127.0.0.1"))
        (setf (url-host parsed) "127.0.0.1"))
      (setf (url-portspec parsed) (rexel--forward-listen-port forward))
      (setq url (url-recreate-url parsed))
      (message "rexel: %s" (rexel--forward-describe forward))))
  (let ((browse-url-handlers (remq rexel--forward-handler browse-url-handlers)))
    (apply #'browse-url url args)))

(defun rexel--forward-setup ()
  "Prepare this block buffer for forwards: its links and its list of ports.
A connection lost meanwhile asks for the ports when it is back."
  (setq-local browse-url-handlers
              (cons rexel--forward-handler
                    (remq rexel--forward-handler browse-url-handlers)))
  (when (and (rexel--conn-host rexel--conn) (rexel--ready-p rexel--conn))
    (rexel--ports-fetch)))


;;; Commands

(defun rexel--forward-parse-target (string)
  "Return (HOST PORT LISTEN) for STRING, the target of a forward, or nil.
The target is a port, a HOST:PORT, a URL or the path of a Unix socket,
which has a slash; an address with colons is in brackets.  A port
alone, and a name or address of the machine itself, give the host
\"localhost\"; a socket gives a nil HOST and its path as PORT.  LISTEN
is where the forward is to listen, a port or a socket's path before the
target and a colon, as in the argument of ssh's -L, or nil."
  (let* ((split (string-match "\\`\\([0-9]+\\|[^:]*/[^:]*\\):\\(.+\\)\\'" string))
         (listen (and split (match-string 1 string)))
         (target (if split (match-string 2 string) string))
         (listen (if (and listen (not (string-search "/" listen)))
                     (string-to-number listen)
                   listen))
         (url (and (string-search "://" target) (url-generic-parse-url target)))
         (socket (and (not url) (string-search "/" target)))
         ;; An address with colons needs its brackets, or its start would
         ;; read as LISTEN.
         (plain (and (not url) (not socket)
                     (string-match (concat "\\`\\(?:\\(\\[[^]]+\\]\\|[^:]+\\):\\)?"
                                           "\\([0-9]+\\)\\'")
                                   target)))
         (host (cond (url (url-host url))
                     (plain (or (match-string 1 target) "localhost"))))
         (port (cond (url (url-port url))
                     (socket (and (not (string-search ":" target)) target))
                     (plain (string-to-number (match-string 2 target)))))
         (host (and host (string-trim host "\\[" "\\]"))))
    (when (and (if socket
                   port
                 (and (integerp port) (<= 1 port 65535)
                      host (not (string-empty-p host))))
               (or (not (integerp listen)) (<= 1 listen 65535)))
      (list (if (member host rexel--loopback-addresses) "localhost" host)
            port listen))))

(defun rexel--forward-socket (path local)
  "Return PATH, the path of a Unix socket, as a forward takes it.
It is absolute or starts at ~/: with LOCAL the home directory of this
user, and else that of the account the server runs as, which the server
puts in.  Anything that is no string is returned as it is."
  (cond ((not (stringp path)) path)
        ((not (string-match-p "\\`~?/" path))
         (user-error "Not an absolute path or one from ~/: %s" path))
        ((not local) path)
        ;; The buffer's directory can be remote, and a ".." can make a remote
        ;; name of one that was none.
        ((let ((expanded (let (file-name-handler-alist)
                           (expand-file-name path))))
           (and (not (file-remote-p path)) (not (file-remote-p expanded))
                expanded)))
        (t (user-error "Not a path of this machine: %s" path))))

(defun rexel--forward-read-target (&optional reverse)
  "Read the target of a forward on this block's server.
With REVERSE, read the target of a reverse forward from there.
Return what `rexel--forward-parse-target' does for it."
  (let ((string (string-trim
                 (read-string
                  (format (if reverse
                              "Forward from %s to port, host:port, URL or socket: "
                            "Forward port, host:port, URL or socket on %s: ")
                          (rexel--conn-name rexel--conn))))))
    (or (rexel--forward-parse-target string)
        (user-error "Not a port, a host:port, a URL or a socket: %s" string))))

(defun rexel--forward-show (forward)
  "Say what FORWARD forwards and put its URL in the kill ring.
For a socket that is its path.  An ssh agent forward has neither."
  (unless (rexel--forward-agent forward)
    (kill-new (rexel--forward-url forward)))
  (message "rexel: %s" (rexel--forward-describe forward)))

(defun rexel--forward-choose (ports)
  "Read one of PORTS, each a (PORT HOST LABEL), and return its (HOST PORT)."
  (let ((choices (mapcar
                  (pcase-lambda (`(,port ,host ,label))
                    (cons (concat (number-to-string port)
                                  (and label (concat " " label))
                                  (and (rexel--forward-find rexel--conn host port)
                                       " (forwarded)"))
                          (list host port)))
                  ports)))
    (or (cdr (assoc (completing-read "Forward port: " choices nil t) choices))
        (user-error "No port chosen"))))

(defun rexel--forward-make (reverse host port &optional listen)
  "Open and return the forward to PORT on HOST that listens on LISTEN.
With REVERSE it is a reverse forward.  The arguments are those of
`rexel-port-forward' and `rexel-port-forward-reverse'."
  (rexel--forward-open (and (not (stringp port)) (or host "localhost"))
                       (rexel--forward-socket port reverse)
                       (rexel--forward-socket listen (not reverse))
                       reverse))

(defun rexel-port-forward (&optional port host listen)
  "Forward PORT of the current block's machine to a port of this one.
HOST is another host the block's server reaches PORT on, and PORT can be
the path of a Unix socket of the block's machine instead.  Without PORT,
forward the port the block's programs listen on; read one of them when
there are several, and a target when there is none.  Interactively, a
prefix argument reads a target in any case: a port, a HOST:PORT, a URL
or a socket's path, and before it and a colon, if you like, LISTEN.

The forward listens on LISTEN, a port of this machine or the path of a
socket that only you can connect to, and without LISTEN on port PORT.
In place of a port that is taken, and for a socket without LISTEN, it
listens on a free port.  Its URL, or its socket's path, is shown and put
in the kill ring.
It ends with `rexel-port-forward-close', with its block, and as
`rexel-port-forward-when-port-closes' says when the block stops
listening on the port."
  (interactive
   (progn
     (rexel--forward-ensure-context)
     (and current-prefix-arg
          (pcase-let ((`(,host ,port ,listen) (rexel--forward-read-target)))
            (list port host listen)))))
  (rexel--forward-ensure-context)
  (if port
      (rexel--forward-show (rexel--forward-make nil host port listen))
    (rexel--ports-request
     (lambda (result)
       (rexel--ports-note result)
       (let ((ports (rexel--ports-parse result))
             (buf (current-buffer)))
         (if (and ports (null (cdr ports)))
             (rexel--forward-show
              (rexel--forward-open (nth 1 (car ports)) (caar ports)))
           (rexel--prompt-later
            (lambda ()
              (when (buffer-live-p buf)
                (with-current-buffer buf
                  (condition-case err
                      (let ((target (if ports
                                        (rexel--forward-choose ports)
                                      (rexel--forward-read-target))))
                        (rexel--forward-ensure-context)
                        (rexel--forward-show
                         (apply #'rexel--forward-make nil target)))
                    (user-error
                     (message "%s" (error-message-string err))))))))))))))

(defun rexel--forward-ensure-context ()
  "Signal an error unless this buffer's block can have a forward."
  (rexel--ensure-block-buffer-context)
  (unless (rexel--conn-host rexel--conn)
    (user-error "This block runs on this machine and needs no forward"))
  (when (member rexel--session-id (rexel--conn-attaching rexel--conn))
    (user-error "The session is still being reattached")))

(defun rexel-port-forward-reverse (port &optional host listen)
  "Forward PORT of this machine to a port of the current block's machine.
HOST is another host this machine reaches PORT on, and PORT can be the
path of a Unix socket of this machine instead.  Interactively, read a
port, a HOST:PORT, a URL or a socket's path, and before it and a colon,
if you like, LISTEN.

The block's server listens on LISTEN, a port of its machine or the path
of a socket there that only the account it runs as can connect to, and
without LISTEN on port PORT.  In place of a port that is taken, and for
a socket without LISTEN, it listens on a port it picks.  Emacs connects
each connection to PORT.  A port the server listens on is on 127.0.0.1,
where every user and program of its machine reaches it.  The port's URL
there, or the socket's path, is shown and put in the kill ring.  The
forward ends with `rexel-port-forward-close' and with its block."
  (interactive
   (progn
     (rexel--forward-ensure-context)
     (pcase-let ((`(,host ,port ,listen) (rexel--forward-read-target t)))
       (list port host listen))))
  (rexel--forward-ensure-context)
  (let ((forward (rexel--forward-make t host port listen)))
    ;; A new one is shown once the server says where it listens.
    (when (rexel--forward-listen-port forward)
      (rexel--forward-show forward))))

(defun rexel-forward-ssh-agent (&optional socket)
  "Forward this machine's ssh agent to the session of the current block.
ssh and git in every terminal of the session then use the keys of the
agent at SOCKET, by default the one SSH_AUTH_SOCK names, and the keys
stay on this machine.  Interactively, a prefix argument reads SOCKET.

A session has one forwarded agent: this one replaces that of another
Rex client.  It ends with `rexel-port-forward-close', a detach and its
session.  Whoever can act as the account the server runs as can use the
agent meanwhile, as with ssh -A.  A shell whose startup files set
SSH_AUTH_SOCK does not reach it."
  (interactive
   (progn
     (rexel--forward-ensure-context)
     (list (and current-prefix-arg
                (let ((socket (getenv "SSH_AUTH_SOCK")))
                  (read-file-name "Socket of the ssh agent: "
                                  (and socket (file-name-directory socket))
                                  socket t))))))
  (rexel--forward-ensure-context)
  (let* ((socket (or socket (getenv "SSH_AUTH_SOCK")))
         (socket (if (member socket '(nil ""))
                     (user-error "SSH_AUTH_SOCK names no ssh agent")
                   (expand-file-name socket)))
         (old (seq-find #'rexel--forward-agent
                        (rexel--session-forwards rexel--conn rexel--session-id))))
    (unless (file-exists-p socket)
      (user-error "No ssh agent at %s" socket))
    (if (and old (equal socket (rexel--forward-agent old)))
        (when (rexel--forward-listen-port old)
          (rexel--forward-show old))
      ;; The new tunnel replaces the old one, should that still be there.
      (when old
        (rexel--forward-close old))
      (let ((forward (rexel--make-forward
                      :conn rexel--conn :session rexel--session-id
                      :reverse t :agent socket)))
        (push forward rexel--forwards)
        (rexel--forward-make-block forward)))))

(defun rexel-port-forward-close (forward)
  "Close FORWARD, of a port or of the ssh agent.
Interactively, read one of the open forwards.
Only one is closed without asking."
  (interactive
   (list (rexel--choose
          "Close forward: "
          (or (mapcar (lambda (forward)
                        (cons (rexel--forward-describe forward) forward))
                      rexel--forwards)
              (user-error "Nothing is forwarded")))))
  (rexel--forward-close forward)
  (message "rexel: closed the %s" (rexel--forward-name forward)))

(provide 'rexel-port-forward)
;;; rexel-port-forward.el ends here
