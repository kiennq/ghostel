;;; rexel.el --- Rex multiplexer client for ghostel -*- lexical-binding: t; -*-

;; Copyright (c) 2026 Daniel Kraus <daniel@kraus.my>

;; Author: Daniel Kraus <daniel@kraus.my>
;; URL: https://github.com/kiennq/ghostel
;; Version: 0.8.0
;; Package-Requires: ((emacs "28.1") (ghostel "0.70.0"))
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is NOT part of GNU Emacs.

;;; Commentary:

;; Attach to Rex (https://www.superlogical.com/rex) sessions and show each
;; terminal block as a ghostel buffer.
;;
;; Rex streams a terminal as a libghostty snapshot followed by the raw
;; PTY bytes.  Both go straight into ghostel's terminal engine, so
;; scrollback, search, copy mode and key encoding behave as in a local
;; terminal.  Keystrokes travel back over Rex's control connection.
;;
;; `rexel-attach' picks a session and `rexel-new-session' creates one.
;; `rexel' shows one session of its own, as `ghostel' shows a terminal,
;; and `rexel-project' in rexel-project.el the session of a project.
;; In a block buffer `rexel-prefix-key' (C-c C-r) prefixes the block and
;; session commands in `rexel-prefix-map'.
;;
;; This vendored copy uses Ghostel's native transport and requires the
;; matching Ghostel release.  The standalone Rexel repository remains
;; separate upstream.
;;
;; A file dropped on a block buffer, pasted with `yank-media' or given to
;; `rexel-upload-file' is sent to the server's machine, and its path
;; there is typed into the terminal.  On this machine's server a local
;; file's own path is typed.  `rexel-download-file' copies a file from
;; the block's machine to this one.  Both are in rexel-transfer.el.
;;
;; `rexel-port-forward' forwards a port of the block's machine to this
;; one, and a link to localhost in a block buffer opens through such a
;; forward.  `rexel-port-forward-reverse' forwards a port of this machine
;; to the block's, and `rexel-forward-ssh-agent' this machine's ssh agent
;; to the terminals of a session.  That is in rexel-port-forward.el.
;;
;; `rex open' in a block opens a link in this machine's browser and
;; visits a file in Emacs, as `rexel-open-urls' allows.
;;
;; For other packages: `rexel-define-action' offers an action that Rex's
;; clients call, as "rex -C LABEL do ACTION" does, `rexel-request' calls
;; a method of Rex's control API, `rexel-show-block' shows a block by its
;; ID, `rexel-connect' connects to a server and `rexel-disconnect' leaves
;; it, and `rexel-event-functions' and `rexel-connection-functions' run
;; for the events a server sends and when a connection opens or ends.
;;
;; Both connections are WebSockets, on a server's Unix socket, Windows
;; named pipe, or network address, such as the one Rex's built-in Tailscale
;; gives it.
;; A server at an ssh:// address is reached through ssh, which forwards
;; its socket; that is in rexel-ssh.el.  Servers come from
;; `rexel-program' and `rexel-hosts'.

;;; Code:

(require 'bindat)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'url-util)
(require 'ghostel)
(require 'rexel-transfer)
(require 'rexel-port-forward)
(require 'rexel-ssh)

(declare-function ghostel-open-connection "ghostel"
                  (&rest args))
(declare-function ghostel-connection-send "ghostel" (conn opcode payload))
(declare-function ghostel-connection-close "ghostel" (conn &optional status reason))
(declare-function ghostel-open-terminal "ghostel"
                  (&rest args))
(declare-function ghostel-terminal-ack "ghostel" (term mode &optional tail))
(declare-function ghostel-terminal-close "ghostel" (term))
(declare-function ghostel-ensure-module "ghostel-module-install" ())

(defvar ghostel-annotation-function)
(defvar ghostel-buffer-name-function)


;;; Customization

(defgroup rexel nil
  "Rex multiplexer client for ghostel."
  :group 'ghostel
  :prefix "rexel-")

(defcustom rexel-program "rex"
  "The rex command-line program, used to find and start servers."
  :type 'string)

(defcustom rexel-hosts nil
  "Rex servers to offer besides those `rexel-program' knows.
Each entry is (LABEL . ENDPOINT) or (LABEL ENDPOINT...), the endpoints
being tried in order.  ENDPOINT is a network address such as
\"studio.tail1234.ts.net\", \"https://HOST:PORT\" or \"http://HOST:PORT\",
the absolute path of a Unix socket, a Windows named pipe such as
\"npipe:////./pipe/NAME\", or \"ssh://[USER@]HOST[:PORT][/SOCKET]\".
An address without a scheme is reached over https only.  A host alone,
without port or path, is tried on its scheme's port, then on Rex's port
7297.  An ssh:// address is reached through ssh, which has to log in
without asking.  SOCKET is the server's socket on the host; without it,
rex on the host tells the socket of the user's server.  An entry
replaces a host of the same label known to Rex."
  :type '(alist :key-type string
                :value-type (choice string (repeat string))))



(defcustom rexel-autostart-server t
  "Whether to start a Rex server when none is found.
That is this machine's server, which `rexel-start-server' starts, and
the user's server on a host at an ssh:// address that names no socket,
unless REX_AUTOSTART is off there.  `ask' asks first."
  :type '(choice (const :tag "Ask first" ask)
                 (const :tag "Always" t)
                 (const :tag "Never" nil)))

(defcustom rexel-server-arguments nil
  "Arguments for the `rex server start' of `rexel-start-server'.
Rex applies them only to a server it starts: one that runs keeps its
settings until `rex server stop'.  Windows discovers the local named pipe
automatically.  An optional TCP listener can be added with
\(\"--extra-listen\" \"http://127.0.0.1:7297\" \"--allow-anonymous\");
that admits every program on this machine."
  :type '(repeat string))

(defcustom rexel-session-label-function nil
  "Function turning a label given for a new session into the one used.
It receives the label, \"\" when none was given, in the buffer the
command runs from.  An empty or nil result lets the server choose one."
  :type '(choice (const :tag "None" nil) function))

(defcustom rexel-buffer-name-function #'rexel-buffer-name-by-tab
  "Function returning the name of a block buffer.
It is called in the buffer with one argument, the name of the block in
its session: the label of the block's tab, or the tab's number when it
has no label, and for a block that is not number 1 in its tab its number
too, as in 2.3.  `rexel-session-label' and `rexel-host' return the
session and its server, and `ghostel-title' and `default-directory' hold
the terminal's title and directory.  The function is called with every
view of the session and when the title or the directory changes.  A nil
result keeps the name, and a buffer renamed by hand keeps its name too."
  :type '(choice (function-item rexel-buffer-name-by-tab) function))

(defcustom rexel-default-session "emacs"
  "Label of the session `rexel' shows."
  :type 'string)

(defcustom rexel-default-session-function nil
  "Function returning the label of the session `rexel' shows.
It is called without arguments in the buffer the command runs from.  A
nil result, like no function, means `rexel-default-session'.
`rexel-project-session-label' gives each project a session of its own."
  :type '(choice (const :tag "None" nil)
                 (function-item rexel-project-session-label)
                 function))

(defcustom rexel-tramp-hosts nil
  "TRAMP prefixes of the machines Rex servers run on.
An alist of (LABEL . PREFIX): the files of the server labelled LABEL are
those under the TRAMP prefix PREFIX, such as \"/ssh:studio:\".  In a
directory under PREFIX, `rexel' and `rexel-project' use that server, and
the buffers of its blocks follow their shells' directories there.
Without an entry, a TRAMP directory finds the server labelled with its
host name, with that name in its network address, or at the ssh://
address of the directory's user, host and port.  A directory over ssh
with no such server uses the one at that ssh:// address.  The files of a
server reached at an ssh:// address are under its /ssh: prefix."
  :type '(alist :key-type (string :tag "Server label")
                :value-type (string :tag "TRAMP prefix")))

(defcustom rexel-attach-display 'ask
  "What `rexel-attach' shows of a session with several blocks.
`ask' reads a block, or a tab whose layout to show, from a list.
`focused' shows the active tab's focused block.  `layout' shows the
active tab's layout.  A block is shown with `pop-to-buffer', which keeps
the other windows; a tab with a split rebuilds the selected frame's
windows as `rexel-sync-layout' does, and a tab of one block shows it as
a block.  A session of one block is shown without asking."
  :type '(choice (const :tag "Ask for a block or a tab" ask)
                 (const :tag "The focused block" focused)
                 (const :tag "The active tab's layout" layout)))

(defcustom rexel-kill-buffer-action 'close
  "What killing a block buffer does to its block on the server.
`close' closes the block, which ends its program, and asks first when
the block runs a command.  `keep' leaves the block running; its buffer
returns with the session's next change.  `ask' asks which of the two to
do.  A buffer without a connection to its server leaves the block
running."
  :type '(choice (const :tag "Close the block" close)
                 (const :tag "Keep the block running" keep)
                 (const :tag "Ask" ask)))

(defcustom rexel-undoable-close t
  "Whether `rexel-undo-close' can reopen a block closed from Emacs.
The server then keeps a closed block's program running for about a minute,
out of every tab, so that the close can be undone.
With nil a close ends the program immediately."
  :type 'boolean)

(defcustom rexel-destroy-empty-sessions t
  "Whether a session is destroyed when its last block closes.
This holds for the sessions rexel is attached to, whatever closes the
block: a killed buffer, `rexel-close-block', a shell that exits, or
another Rex client.  A session with a block outside of every tab is not
empty.  With nil the session stays on the server without a tab."
  :type 'boolean)

(defcustom rexel-open-urls 'ask
  "What happens when a program on a server's machine asks to open a URL here.
`rex open' in a block asks, and so does a program that starts the BROWSER
a Rex terminal of a Linux server sets.  `ask' asks first.  With t, what
a program on the server's machine asks for is opened, and another Rex
client's request asks first.  nil refuses.
An http or https URL opens with `browse-url', and a link to localhost
as one in the program's block buffer does; see
`rexel-port-forward-links'.  A file is visited as any file is, with the
major mode and the file-local variables its name and contents choose.
Anything else is refused."
  :type '(choice (const :tag "Ask" ask)
                 (const :tag "Open it" t)
                 (const :tag "Refuse" nil)))

(defcustom rexel-client-label nil
  "Label the Rex servers show for this Emacs, or nil for none.
Rex's command line names a client by its label, as in \"rex -C LABEL do
ACTION\"; see `rexel-define-action'.  A label has at most 64 bytes.  rex
refuses one that two clients of a server have, as two Emacs sessions
with the same value do.  Set with Customize or `customize-set-variable',
it also labels the connections that are open; set otherwise, those
opened later."
  :type '(choice (const :tag "None" nil) string)
  :set (lambda (symbol label)
         (set-default symbol label)
         (when (fboundp 'rexel--label-connections)
           (rexel--label-connections))))

(defcustom rexel-environment nil
  "Environment variables for the shells of the blocks rexel creates.
A list of \"NAME=VALUE\" strings; a bare \"NAME\" removes a variable the
shell would get from the server's environment.  Rex sets its own
variables, such as TERM, after these.

With \"REX_CLIENT=LABEL\", LABEL being `rexel-client-label', \"rex do\" and
\"rex open\" in such a block ask this Emacs, whichever client owns the block,
and fail unless exactly one client has that label."
  :type '(repeat string))

(defcustom rexel-event-functions nil
  "Functions called with each event a Rex server sends this Emacs.
Each is called with TYPE, PAYLOAD, SESSION-ID and HOST: the event's
name, its fields as parsed JSON, the ID of the session it happened in,
nil for an event of the server itself, and the server's label as
`rexel-host' returns it.  A block's event has the type \"block_event\"
and in PAYLOAD the `block_id', the `name', such as \"bell\", and a
`payload' of its own.  The server sends the events of the sessions
Emacs is attached to, and see `rexel-request' for those of the others.

The functions run before rexel acts on the event, so the buffer of a
block that closed is still there.  They run in the connection's process
filter and must not prompt or wait; an error in one is shown as a message."
  :type 'hook)

(defcustom rexel-connection-functions nil
  "Functions called when a connection to a Rex server opens or ends.
Each is called with HOST, the server's label as `rexel-host' returns it,
and one of these symbols:

`connected'  The connection is open, for the first time or again.
`lost'       The connection dropped and rexel redials it, as it does while
             Emacs is attached to a session of the server.
`closed'     The connection ended, or could not be opened, and rexel does
             not redial it.

The functions run in the connection's process filter or sentinel or from
a timer and must not prompt or wait; an error in one is shown as a message."
  :type 'hook)

(defvar rexel-prefix-map)
(defvar rexel-block-mode-map)

(defun rexel--key (key)
  "Return KEY, a string in `kbd' syntax or a key vector, as a key."
  (if (stringp key) (kbd key) key))

(defcustom rexel-prefix-key "C-c C-r"
  "Prefix key for `rexel-prefix-map' in block buffers.
A string in `kbd' syntax or a key vector."
  :type 'key-sequence
  :set (lambda (symbol key)
         (when (boundp 'rexel-block-mode-map)
           (define-key rexel-block-mode-map
                       (rexel--key (default-value symbol)) nil)
           (define-key rexel-block-mode-map (rexel--key key) rexel-prefix-map))
         (set-default symbol key)))


;;; Server connection

(defvar rexel--connect-timeout 10
  "Seconds a connection may take to open its WebSocket or answer a ping.
A write gets this long plus the time its size takes; see
`rexel--watched-write'.")

(defvar rexel--ws-connections nil
  "Tracked Rexel WebSocket compatibility connections.")

(defvar rexel--default-port 7297
  "Port a Rex server listens on unless told another.")

(defconst rexel--version (package-get-version)
  "This package's version, sent in the hello.")

(defconst rexel--api-revision 31
  "Control API revision this client speaks.")

(cl-defstruct (rexel--conn (:constructor rexel--make-conn))
  "One control connection to a Rex server.

HOST is the server's label, nil for this machine's server.
ENDPOINTS are its addresses, each a Unix socket path, an http or https
URL or an ssh:// URL.  ENDPOINT is the one that last answered, and
UNTRIED are those left to try while a connection is being opened.
FORWARDING is the ssh:// endpoint whose forward the dial waits for, and
FAILURE why ssh did not forward one, for the message that the server
cannot be reached.

CLIENT-ID is the client's ID from the welcome, or t if it had none, and
nil unless the connection is open and welcomed.
TOKEN is the reconnect token of the latest welcome, and MAX-BYTES the
size of the largest message the server takes, also from it.
ON-READY are the callbacks to call with the connection at its next welcome.

DELAY is non-nil from the loss of the connection until the next
welcome, which then attaches the sessions again: the seconds the next
attempt to be scheduled waits.
TIMER is the timer of a scheduled attempt.

SESSIONS is an alist from the ID of an attached session to its label,
REVISIONS one to the revision of its view last applied, and
REFRESH-TIMERS one to the timer of its pending view refresh.
ATTACHING are the IDs of the sessions whose `session.attach' after a redial
is unanswered: the server refuses their typing and sizing until then.
LEFT are the IDs of the sessions detached from while the connection was
lost, until the server is told.
BLOCKS maps a block ID to its buffer.
NUMBERS is an alist from a session's ID to the numbers of its tabs and
blocks, see `rexel--view-numbers'.

PENDING maps a request ID to the callback for its response.
CLOSING are the IDs of the blocks whose `block.close' is unanswered.
HELD has a (BLOCK-ID . SESSION-ID) for each block closed so that
`rexel-undo-close' can reopen it, until its `block_closed' event.  The
server lists none of them in `session.list_blocks'.
MOVING has a (BLOCK-ID . SESSION-ID) for each block whose tab
`session.transfer_window' moves to that session, until its answer.
BUSY has a session's ID once for each unanswered request of
`rexel--busy-request' naming it.
DECLARING is non-nil while a `client.keymap' that declares the actions
is unanswered, and `again' once they changed since it was sent.
SCOPE is the `event_scope' of the `session.attach_all' the server last
answered, and SCOPE-WAITING the (SCOPE . FUNCTION) of each caller of
`rexel--with-all-sessions' waiting for such an answer.
WAITING has the callback of each unanswered `rexel-request', in a list
of its own.

TRAMP is the TRAMP prefix of the remote directory the server was last
used for, see `rexel--connect-directory'."
  ws endpoints endpoint untried forwarding failure host client-id token timer
  delay attaching left closing held moving busy tramp max-bytes declaring scope
  scope-waiting waiting
  (next-id 0)
  (pending (make-hash-table :test #'equal))
  (sessions nil)
  (revisions nil)
  (blocks (make-hash-table :test #'equal))
  (numbers nil)
  (on-ready nil)
  (refresh-timers nil))

(defvar rexel--conns nil
  "Open server connections, one per host.")

(defvar-local rexel--conn nil
  "The server connection of this block buffer.")

(defun rexel--parse-json (string)
  "Parse JSON STRING into alists with symbol keys; null and false are nil."
  (json-parse-string string :object-type 'alist
                     :null-object nil :false-object nil))

(defun rexel--program ()
  "Return the path of `rexel-program' or of the macOS app's copy, or nil."
  (or (executable-find rexel-program)
      (executable-find
       "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex")))

(defun rexel--rex-json (&rest args)
  "Return the parsed JSON output of `rexel-program' run with ARGS, or nil."
  (when-let* ((rex (rexel--program)))
    (with-temp-buffer
      (when (zerop (apply #'call-process rex nil t nil
                          "--autostart=false" "--timeout" "2s" args))
        (ignore-errors (rexel--parse-json (buffer-string)))))))

(defun rexel--network-endpoint-p (endpoint)
  "Return non-nil if ENDPOINT is an http or https URL, not a socket path."
  (let ((case-fold-search nil))
    (string-match-p "\\`https?://" endpoint)))

(defun rexel--named-pipe-endpoint-p (endpoint)
  "Return non-nil if ENDPOINT names a Windows named pipe."
  (and (stringp endpoint)
       (let ((case-fold-search t))
         (or (string-prefix-p "npipe:" endpoint)
             (string-prefix-p "pipe:" endpoint)
             (string-prefix-p "\\\\.\\pipe\\" endpoint)
             (string-prefix-p "//./pipe/" endpoint)))))

(defun rexel--named-pipe-name (endpoint)
  "Return the Windows pipe name represented by named-pipe ENDPOINT.
Accept both `npipe:////./pipe/NAME' and `\\\\.\\pipe\\NAME' forms."
  (let ((name (if (string-match-p "\\`npipe:" endpoint)
                  (substring endpoint (length "npipe:"))
                (if (string-match-p "\\`pipe:" endpoint)
                    (substring endpoint (length "pipe:"))
                  endpoint))))
    (when (and (stringp name)
               (string-match "/pipe/" name))
      (setq name (concat "\\\\.\\pipe\\"
                         (mapconcat #'identity
                                    (split-string
                                     (substring name (+ (match-beginning 0) 6))
                                     "/" t)
                                    "\\"))))
    (if (and (stringp name)
             (string-prefix-p "\\\\.\\pipe\\" name))
        name
      nil)))

(defun rexel--plain-network-endpoint-p (endpoint)
  "Return non-nil if ENDPOINT is a plain HTTP URL owned by Zig."
  (and (rexel--network-endpoint-p endpoint)
       (string-prefix-p "http://" endpoint t)))

(defun rexel--tcp-host-port (endpoint)
  "Return (HOST PORT) for plain HTTP ENDPOINT."
  (let* ((url (url-generic-parse-url endpoint))
         (host (url-host url))
         (port (url-port url)))
    (when (and (stringp host)
               (integerp port))
      (list (replace-regexp-in-string "\\`\\[\\|\\]\\'" "" host) port))))

(defun rexel--normalize-endpoint (address)
  "Return the server ADDRESS as a socket, pipe or an http, https or ssh URL.
A unix:// URL or an absolute file name gives the socket path; an
address without a scheme gives an https URL; an ssh:// URL stays one.
Return nil for anything else, such as another scheme or an http URL
with user information or a query."
  (let ((case-fold-search t)
        (host-and-path "\\([^/@?#[:space:]]+\\(?:/[^?#[:space:]]*\\)?\\)\\'"))
    (cond ((not (stringp address)) nil)
          ((rexel--named-pipe-endpoint-p address) address)
          ((string-match "\\`unix://\\(.*\\)\\'" address)
           (let ((path (url-unhex-string (match-string 1 address))))
             (and (file-name-absolute-p path) path)))
          ((string-match "\\`ssh://\\([^/?#[:space:]]+\\)\\(/[^?#]*\\)?\\'" address)
           (let ((path (match-string 2 address)))
             (concat "ssh://" (match-string 1 address)
                     (and path (not (equal path "/")) path))))
          ((file-name-absolute-p address) (expand-file-name address))
          ((or (string-match (concat "\\`\\(https?\\)://" host-and-path) address)
               (and (not (string-search "://" address))
                    (string-match (concat "\\`\\(\\)" host-and-path) address)))
           (let ((scheme (match-string 1 address))
                 (rest (match-string 2 address)))
             (concat (if (string-empty-p scheme) "https" (downcase scheme)) "://"
                     (replace-regexp-in-string "/+\\'" "" rest)))))))

(defun rexel--with-default-port (endpoint)
  "Return the endpoints to try for ENDPOINT, itself first.
A URL without port and path is tried on `rexel--default-port' too."
  (let ((url (and (rexel--network-endpoint-p endpoint)
                  (url-generic-parse-url endpoint))))
    (if (and url (not (url-portspec url)) (string-empty-p (url-filename url)))
        (list endpoint (format "%s:%d" endpoint rexel--default-port))
      (list endpoint))))

(defun rexel--unix-sockets-p ()
  "Return non-nil if this Emacs can connect to a Unix socket.
Emacs on Windows cannot."
  (featurep 'make-network-process '(:family local)))

(defun rexel--endpoints (addresses)
  "Return the endpoints to try for the server ADDRESSES, in order.
Unusable addresses and repeated endpoints are left out, and without
`rexel--unix-sockets-p' socket paths and ssh:// URLs too.  Windows named
pipes remain usable and are not probed with `file-exists-p'."
  (delete-dups
   (mapcan #'rexel--with-default-port
           (seq-filter (lambda (endpoint)
                         (and endpoint (or (rexel--network-endpoint-p endpoint)
                                           (rexel--named-pipe-endpoint-p endpoint)
                                           (rexel--unix-sockets-p))))
                       (mapcar #'rexel--normalize-endpoint addresses)))))

(defun rexel--socket-live-p (path)
  "Return non-nil if something accepts connections on the Unix socket PATH."
  (ignore-errors
    (delete-process (make-network-process :name "rexel-probe" :family 'local
                                          :service path :noquery t))
    t))

(defun rexel--local-endpoint ()
  "Return the endpoint of this machine's server, or nil when it has none.
It is the server's Unix socket when that accepts connections.  On Windows
it prefers the named-pipe listener, then falls back to a TCP listener."
  (let* ((status (rexel--rex-json "server" "status" "--json"))
         (endpoint (alist-get 'endpoint status))
         (socket (cond ((and endpoint (string-prefix-p "unix://" endpoint))
                        (rexel--normalize-endpoint endpoint))
                       ((eq system-type 'darwin)
                        (expand-file-name "~/Library/Application Support/rex/server.sock"))
                       (t "/run/rex/server.sock"))))
    (if (rexel--unix-sockets-p)
        (and (rexel--socket-live-p socket) socket)
      (let ((pipe (seq-find
                   (lambda (listener)
                     (equal (alist-get 'transport listener) "named_pipe"))
                   (alist-get 'listeners status))))
        (if pipe
            (let ((pipe-endpoint (or (alist-get 'endpoint pipe)
                                     (and (rexel--named-pipe-endpoint-p endpoint)
                                          endpoint))))
              (and pipe-endpoint
                   (rexel--normalize-endpoint pipe-endpoint)))
          (when-let* ((tcp (seq-find
                            (lambda (listener)
                              (equal (alist-get 'transport listener) "tcp"))
                            (alist-get 'listeners status)))
                      (address (car (append (alist-get 'addresses tcp) nil))))
            (concat "http://" address)))))))

(defun rexel--hosts ()
  "Return the servers to attach to as (LABEL . ENDPOINTS) pairs.
ENDPOINTS are Unix socket paths and http, https or ssh URLs, in the
order to try them.  This machine's server has label nil and is listed when
`rexel--local-endpoint' finds it.  Hosts without a usable address are left out."
  (let* ((local (rexel--local-endpoint))
         (mine (mapcar (lambda (h)
                         (cons (car h) (rexel--endpoints (ensure-list (cdr h)))))
                       rexel-hosts))
         (hosts (mapcar (lambda (entry)
                          (let ((h (alist-get 'host entry)))
                            (cons (alist-get 'label h)
                                  (rexel--endpoints (alist-get 'endpoints h)))))
                        (alist-get 'hosts (rexel--rex-json "hosts" "list" "--json")))))
    (append (and local (list (list nil local)))
            (seq-filter (lambda (h) (and (stringp (car h)) (cdr h)))
                        (append mine
                                (seq-remove (lambda (h) (assoc-string (car h) mine t))
                                            hosts))))))

(defun rexel--ws-url (endpoint path)
  "Return the WebSocket URL of PATH on the server at ENDPOINT."
  (concat (if (rexel--network-endpoint-p endpoint)
              (concat "ws" (substring endpoint (length "http")))
            "ws://rex")
          path))

(defun rexel--ws-path (url)
  "Return the HTTP request target of the WebSocket URL."
  (url-filename (url-generic-parse-url url)))

(defun rexel--open-network (endpoint)
  "Return a process connecting to the URL ENDPOINT, without waiting for it.
The name lookup can block.  Signal an error if the connection fails at
once."
  (let* ((url (url-generic-parse-url endpoint))
         (proc (open-network-stream
                (format "rexel %s" endpoint) nil
                (string-trim (url-host url) "\\[" "\\]") (url-port url)
                :type (if (equal (url-type url) "https") 'tls 'plain)
                :nowait t :coding 'binary)))
    (when (eq (process-status proc) 'failed)
      (delete-process proc)
      (error "Cannot connect to %s" endpoint))
    proc))

(defun rexel--open-socket (endpoint)
  "Open the raw network process for ENDPOINT, including its SSH forward."
  (if (rexel--network-endpoint-p endpoint)
      (rexel--open-network endpoint)
    (let* ((ssh (rexel--ssh-endpoint-p endpoint))
           (socket (if ssh
                       (or (rexel--ssh-local-socket endpoint)
                           (error "No ssh forward to %s" endpoint))
                     endpoint))
           (process (make-network-process :name (format "rexel %s" endpoint)
                                          :family 'local :service socket :coding 'binary)))
      (when ssh (rexel--ssh-mark process endpoint))
      process)))

(cl-defstruct (rexel--ws (:constructor rexel--make-ws))
  "A generic Ghostel WebSocket connection used by Rexel.
CONN is the opaque Ghostel connection token, PROCESS is the optional
compatibility Emacs process for an `:emacs-stream' endpoint, READY-STATE
is connecting/open/closing/closed, and ON-* are Rexel callbacks."
  conn address on-open on-message on-close ready-state close-status
  process ssh last-write connect-timer)

(defconst rexel--native-missing-message
  "Rexel needs the matching Ghostel native module.  Update Ghostel and run M-x ghostel-module-compile."
  "Actionable error when the generic Ghostel API is absent.")

(defun rexel--ensure-native-module (&optional terminal)
  "Ensure Ghostel's native module has the APIs Rexel needs.
With TERMINAL, also require the terminal profile."
  (condition-case err
      (when (fboundp 'ghostel-ensure-module)
        (ghostel-ensure-module))
    (error
     (user-error "%s  %s" rexel--native-missing-message
                 (error-message-string err))))
  (let ((missing
         (seq-find
          (lambda (name)
            (not (fboundp name)))
          (append
           '(ghostel-open-connection ghostel-connection-send
             ghostel-connection-close)
           (and terminal
                '(ghostel-open-terminal ghostel-terminal-ack
                  ghostel-terminal-close))))))
    (when missing
      (user-error "%s  Missing API: %s" rexel--native-missing-message missing))))

(defun rexel--ws-network-host (endpoint)
  "Return the HTTP Host field for network ENDPOINT."
  (let* ((url (url-generic-parse-url endpoint))
         (host (url-host url))
         (port (url-port url))
         (default (if (equal (url-type url) "https") 443 80)))
    (if (and host (= port default))
        host
      (format "%s:%d" host port))))

(defun rexel--ws-cancel-connect-timer (ws)
  "Cancel WS's native WebSocket connection timer."
  (when-let* ((timer (rexel--ws-connect-timer ws)))
    (cancel-timer timer)
    (setf (rexel--ws-connect-timer ws) nil)))

(defun rexel--ws-call (ws callback phase &rest args)
  "Invoke CALLBACK for WS in PHASE with ARGS and report any error."
  (when callback
    (condition-case err
        (apply callback ws args)
      (error (rexel--ws-error ws phase err)))))

(defun rexel--ws-openp (ws)
  "Return non-nil if WS is open according to its tracked state."
  (and (rexel--ws-p ws)
       (eq (rexel--ws-ready-state ws) 'open)))

(defun rexel--ws-send (ws opcode payload)
  "Send PAYLOAD with OPCODE on WS through Ghostel."
  (unless (rexel--ws-openp ws)
    (error "WebSocket is not open"))
  (let ((conn (rexel--ws-conn ws)))
    (unless conn
      (error "WebSocket has no Ghostel connection token"))
    (ghostel-connection-send conn opcode payload)))

(defun rexel--ws-send-text (ws text)
  "Send TEXT as a native WebSocket text frame on WS."
  (let ((bytes (encode-coding-string text 'utf-8 t)))
    (rexel--ws-send ws 1 bytes)))

(defun rexel--ws-send-binary (ws bytes)
  "Send unibyte BYTES as a native WebSocket binary frame on WS."
  (rexel--ws-send ws 2 bytes))

(defun rexel--ws-note-write (ws time)
  "Record TIME as WS's most recent upload pause."
  (setf (rexel--ws-last-write ws) time))

(defun rexel--ws-ignore-close (ws)
  "Make WS's explicit close suppress and perform no close callback."
  (setf (rexel--ws-on-close ws) #'ignore))

(defun rexel--ws-finish (ws)
  "Mark WS closed and notify its owner once."
  (unless (eq (rexel--ws-ready-state ws) 'closed)
    (setf (rexel--ws-ready-state ws) 'closed)
    (setq rexel--ws-connections (delq ws rexel--ws-connections))
    (rexel--ws-cancel-connect-timer ws)
    (rexel--ws-call ws (rexel--ws-on-close ws) 'on-close)))

(defun rexel--ws-close (ws &optional status reason)
  "Explicitly close WS through Ghostel and perform Rexel cleanup itself.
STATUS and REASON are passed to Ghostel.  An explicit close suppresses
Ghostel's close callback."
  (when (and (rexel--ws-p ws)
             (not (eq (rexel--ws-ready-state ws) 'closed)))
    (setf (rexel--ws-ready-state ws) 'closing
          (rexel--ws-close-status ws) status)
    (let ((conn (rexel--ws-conn ws)))
      (when conn
        (ignore-errors
          (if status
              (ghostel-connection-close conn status reason)
            (ghostel-connection-close conn nil nil)))))
    (rexel--ws-finish ws)))

(defun rexel--ghostel-endpoint (endpoint)
  "Return the approved Ghostel endpoint plist for ENDPOINT.
Plain HTTP is owned by Zig, named pipes use Zig named-pipe transport,
and TLS, SSH and Unix streams stay an Emacs compatibility process."
  (cond
   ((rexel--named-pipe-endpoint-p endpoint)
    (let ((name (rexel--named-pipe-name endpoint)))
      (when name (list :named-pipe name))))
   ((rexel--plain-network-endpoint-p endpoint)
    (pcase-let ((`(,host ,port) (rexel--tcp-host-port endpoint)))
      (when (and host port) (list :tcp host port))))
   (t
    (list :emacs-stream (rexel--open-socket endpoint)))))

(defun rexel--ws-open (endpoint path protocol on-open on-message on-close)
  "Open a generic Ghostel WebSocket to PATH on ENDPOINT for PROTOCOL.
ON-OPEN and ON-CLOSE receive the WebSocket; ON-MESSAGE receives
\(WS OPCODE RAW-PAYLOAD).  ENDPOINT may be Unix, network, named pipe or SSH."
  (rexel--ensure-native-module)
  (let* ((url (rexel--ws-url endpoint path))
         (ghostel-endpoint (rexel--ghostel-endpoint endpoint))
         (process (and (eq (car ghostel-endpoint) :emacs-stream)
                       (cadr ghostel-endpoint)))
         (ws (rexel--make-ws
              :conn nil :address url :process process
              :ssh (and (rexel--ssh-endpoint-p endpoint)
                        (rexel--ssh-get endpoint))
              :on-open on-open :on-message on-message :on-close on-close
              :ready-state 'connecting)))
    (unless ghostel-endpoint
      (error "Cannot map Rex endpoint %s to a Ghostel endpoint" endpoint))
    (push ws rexel--ws-connections)
    (setf (rexel--ws-connect-timer ws)
          (run-at-time
           rexel--connect-timeout nil
           (lambda ()
             (when (and (eq (rexel--ws-ready-state ws) 'connecting)
                        process (process-live-p process))
               (accept-process-output process 0.05 nil 1))
             (unless (processp process)
               (when (eq (rexel--ws-ready-state ws) 'connecting)
                 (accept-process-output nil 0.05)))
             (when (eq (rexel--ws-ready-state ws) 'connecting)
               (rexel--ssh-stale ws)
               (rexel--ws-close ws nil "connection timed out")))))
    (let ((args (append
                 (list :endpoint ghostel-endpoint
                       :path (rexel--ws-path url)
                       :protocol protocol)
                 (when (and (eq (car ghostel-endpoint) :emacs-stream)
                            (rexel--network-endpoint-p endpoint))
                   (list :host (rexel--ws-network-host endpoint)))
                 (list
                  :on-open
                  (lambda (conn)
                    (setf (rexel--ws-conn ws) conn
                          (rexel--ws-ready-state ws) 'open)
                    (rexel--ws-cancel-connect-timer ws)
                    (rexel--ws-call ws on-open 'on-open))
                  :on-message
                  (lambda (_conn opcode payload)
                    (when (and (eq (rexel--ws-ready-state ws) 'open)
                               (memq opcode '(1 2)))
                      (rexel--unwatched
                       (lambda ()
                         (rexel--ws-call ws on-message 'on-message payload)))))
                  :on-close
                  (lambda (_conn status _reason)
                    (setf (rexel--ws-close-status ws) status)
                    (when (eq (rexel--ws-ready-state ws) 'connecting)
                      (rexel--ssh-stale ws))
                    (if (eql status 403)
                        (rexel--ws-error ws 'handshake
                                         '(rexel--ws-http-error 403)))
                    (rexel--ws-finish ws))))))
      (condition-case err
          (let ((conn (apply #'ghostel-open-connection args)))
            (unless (integerp conn)
              (error "Ghostel did not return a connection token"))
            (setf (rexel--ws-conn ws) conn))
        (error
         (rexel--ws-cancel-connect-timer ws)
         (setq rexel--ws-connections (delq ws rexel--ws-connections))
         (setf (rexel--ws-ready-state ws) 'closed)
         (rexel--ssh-stale ws)
         (when (and process (process-live-p process))
           (ignore-errors (delete-process process)))
         (signal (car err) (cdr err)))))
    ws))

(defun rexel--ws-error (ws type err)
  "Report ERR signalled while running the TYPE callback of WS."
  (if (equal err '(rexel--ws-http-error 403))
      (message "rexel: %s: the server does not admit this user or device"
               (rexel--ws-address ws))
    (message "rexel: %s callback on %s: %S"
             (rexel--ws-address ws) type err)))

(defun rexel--send (conn object)
  "Send OBJECT as one JSON text message on CONN.
Signal an error for a message over the server's limit: the server closes
a connection that sends one."
  (let ((ws (rexel--conn-ws conn))
        (text (json-serialize object))
        (max (rexel--conn-max-bytes conn)))
    (when (and max (> (string-bytes text) max))
      (error "A message of %d bytes is over the Rex server limit of %d"
             (string-bytes text) max))
    (let ((accepted
           (rexel--watched-write
            (rexel--ws-conn ws)
            (lambda ()
              (rexel--ws-close ws nil "control write stalled"))
            (lambda () (rexel--ws-send-text ws text))
            (string-bytes text))))
      (unless accepted
        (when (rexel--ws-openp ws)
          (error "Ghostel send queue is full")))
      accepted)))

(defun rexel--error-string (err)
  "Format a server ERR object."
  (format "%s (%s)" (alist-get 'message err) (alist-get 'code err)))

(defun rexel--error-object (code message)
  "Return an error object like a server's, with CODE and MESSAGE."
  `((code . ,code) (message . ,message)))

(defun rexel--request (conn method payload &optional callback)
  "Call METHOD with PAYLOAD on CONN.
CALLBACK receives the result and the error object, one of them nil.
Without CALLBACK an error is shown as a message.  A request that cannot
be sent signals an error and gets no answer."
  (let ((id (number-to-string (cl-incf (rexel--conn-next-id conn))))
        (sent nil))
    (puthash id (or callback
                    (lambda (_result err)
                      (when err
                        (message "rexel: %s: %s" method (rexel--error-string err)))))
             (rexel--conn-pending conn))
    (unwind-protect
        (progn
          (rexel--send conn `((type . "request") (id . ,id) (method . ,method)
                              ,@(when payload `((payload . ,payload)))))
          (setq sent t))
      (unless sent
        (remhash id (rexel--conn-pending conn))))))

(defun rexel--busy-request (conn sid method payload callback)
  "Call METHOD with PAYLOAD on CONN as `rexel--request' does.
Until CALLBACK returns, session SID is not destroyed for being empty."
  (rexel--request
   conn method payload
   (lambda (result err)
     (unwind-protect
         (funcall callback result err)
       (setf (rexel--conn-busy conn)
             (cl-delete sid (rexel--conn-busy conn) :test #'equal :count 1)))))
  (push sid (rexel--conn-busy conn)))

(defun rexel--session-request (conn sid method callback)
  "Call METHOD for session SID on CONN, and CALLBACK with its result.
An error is shown as a message, unless it says that the session is gone."
  (rexel--request
   conn method `((session_id . ,sid))
   (lambda (result err)
     (cond ((null err) (funcall callback result))
           ((equal (alist-get 'code err) "session_not_found"))
           (t (message "rexel: %s: %s" method (rexel--error-string err)))))))

(defun rexel--with-all-sessions (conn function &optional scope)
  "Call FUNCTION once CONN's requests may name any session of its server.
FUNCTION gets nil, or the error of the `session.attach_all' that asks
for it.  From then on the server also sends the events of the sessions
CONN is not attached to, but for those of their blocks unless SCOPE is
\"all\"; SCOPE is \"session\" by default.  CONN keeps the widest scope
asked for until it closes."
  (let ((scope (or scope "session")))
    (if (member (rexel--conn-scope conn) (list scope "all"))
        (funcall function nil)
      (push (cons scope function) (rexel--conn-scope-waiting conn))
      (unless (cdr (rexel--conn-scope-waiting conn))
        (rexel--attach-all conn)))))

(defun rexel--attach-all (conn)
  "Send the `session.attach_all' the functions waiting on CONN need.
The server runs several of them in no order and keeps the scope of the
last, so a wider scope asked for meanwhile is requested after the answer."
  (let* ((scope (if (assoc "all" (rexel--conn-scope-waiting conn)) "all" "session"))
         (answered
          (lambda (_result err)
            (let* ((waiting (rexel--conn-scope-waiting conn))
                   (wider (unless (or err (equal scope "all"))
                            (seq-filter (lambda (entry) (equal (car entry) "all"))
                                        waiting))))
              (unless err
                (setf (rexel--conn-scope conn) scope))
              (setf (rexel--conn-scope-waiting conn) wider)
              (when wider
                (rexel--attach-all conn))
              (dolist (entry (reverse (seq-difference waiting wider #'eq)))
                (funcall (cdr entry) err))))))
    (condition-case err
        (rexel--request conn "session.attach_all" `((event_scope . ,scope))
                        answered)
      (error (funcall answered nil (rexel--error-object
                                    "closed" (error-message-string err)))))))

(defun rexel--list-all-sessions (conn callback &optional scope)
  "Call CALLBACK with the result of `session.list' on CONN, or its error.
The requests of CONN may then name the sessions, and their events come,
see `rexel--with-all-sessions' for SCOPE."
  (rexel--with-all-sessions
   conn
   (lambda (err)
     (if err
         (funcall callback nil err)
       (condition-case failure
           (rexel--request conn "session.list" nil callback)
         (error (funcall callback nil
                         (rexel--error-object
                          "closed" (error-message-string failure)))))))
   scope))

(defun rexel--connect (host callback)
  "Call CALLBACK with a ready connection to HOST, opening one if needed.
HOST is a (LABEL . ENDPOINTS) pair as `rexel--hosts' returns them."
  (let* ((label (car host))
         (endpoints (cdr host))
         (conn (seq-find (lambda (c) (equal (rexel--conn-endpoints c) endpoints))
                         rexel--conns)))
    (cond
     ((and conn (rexel--ws-openp (rexel--conn-ws conn))
           (rexel--conn-client-id conn))
      (funcall callback conn))
     (conn
      (when label
        (message "rexel: connecting to %s..." label))
      (push callback (rexel--conn-on-ready conn))
      ;; Unless opening, or open and not yet welcomed.
      (unless (or (rexel--conn-forwarding conn)
                  (when-let* ((ws (rexel--conn-ws conn)))
                     (memq (rexel--ws-ready-state ws)
                           '(connecting open))))
        (setf (rexel--conn-delay conn) nil)
        (rexel--reconnect conn)))
     (t
      (unless (seq-some (lambda (e) (or (rexel--network-endpoint-p e)
                                        (rexel--ssh-endpoint-p e)
                                         (rexel--named-pipe-endpoint-p e)
                                        (file-exists-p e)))
                        endpoints)
        (user-error "Rex server socket %s does not exist" (car endpoints)))
      (setq conn (rexel--make-conn :endpoints endpoints :host label
                                   :on-ready (list callback)))
      ;; The name lookup in the dial can block.
      (when label
        (message "rexel: connecting to %s..." label))
      (rexel--dial conn)
      (push conn rexel--conns)))))

(defun rexel--dial (conn &optional endpoints)
  "Open CONN's control connection and send the hello.
Try ENDPOINTS in order until a server answers one with a welcome.
By default these are all of CONN's, the one that last answered first.
An ssh:// endpoint is tried once ssh forwards it, see `rexel--dial-ssh'.
Signal the last error if none can be dialled."
  (let* ((last (rexel--conn-endpoint conn))
         (endpoints (or endpoints
                        (append (and last (list last))
                                (remove last (rexel--conn-endpoints conn)))))
         ws forward err)
    (while (and endpoints (not ws) (not forward))
      (let ((endpoint (pop endpoints)))
        (if (and (rexel--ssh-endpoint-p endpoint)
                 (not (rexel--ssh-local-socket endpoint)))
            (setq forward endpoint)
          (condition-case e
              (setq ws (rexel--ws-open
                        endpoint "/api/control" "rex.control.v1"
                        (lambda (_ws)
                          (setf (rexel--conn-endpoint conn) endpoint)
                          (rexel--send-hello conn))
                        (lambda (_ws raw)
                          (rexel--on-control-message
                           conn (decode-coding-string raw 'utf-8 t)))
                        (lambda (ws)
                          (when (eq ws (rexel--conn-ws conn))
                            (rexel--on-dial-close conn)))))
            (error (setq err e))))))
    (setf (rexel--conn-untried conn) endpoints)
    (cond (ws (setf (rexel--conn-ws conn) ws))
          (forward (rexel--dial-ssh conn forward) t)
          (t (signal (car err) (cdr err))))))

(defun rexel--dial-ssh (conn endpoint)
  "Dial the ssh:// ENDPOINT for CONN once ssh forwards it.
Without the forward, dial the endpoints CONN has not tried yet."
  (setf (rexel--conn-forwarding conn) endpoint)
  (rexel--ssh-open
   endpoint
   (lambda (failure)
     (when (equal (rexel--conn-forwarding conn) endpoint)
       (setf (rexel--conn-forwarding conn) nil)
       (if failure
           (progn
             (setf (rexel--conn-failure conn) failure)
             (rexel--on-dial-close conn))
         (condition-case nil
             (rexel--dial conn (cons endpoint (rexel--conn-untried conn)))
           (error (rexel--on-control-close conn))))))))

(defun rexel--send-hello (conn)
  "Send the hello that opens CONN's control connection."
  (rexel--send conn `((type . "hello")
                      (api_revision . ,rexel--api-revision)
                      ,@(when (rexel--conn-token conn)
                          `((reconnect_token . ,(rexel--conn-token conn))))
                      (client . ((kind . "other")
                                 (name . "rexel")
                                 (version . ,(or rexel--version "unknown"))
                                 ,@(when rexel-client-label
                                     `((label . ,rexel-client-label))))))))

(defun rexel--on-dial-close (conn)
  "Handle the close of CONN's control connection.
If it closed before a welcome, dial the endpoints not yet tried."
  (let ((untried (rexel--conn-untried conn)))
    (unless (and untried (ignore-errors (rexel--dial conn untried)))
      (rexel--on-control-close conn))))

(defun rexel--conn-name (conn)
  "Return CONN's host label or endpoint for messages."
  (or (rexel--conn-host conn) (rexel--conn-endpoint conn)
      (car (rexel--conn-endpoints conn))))

(defun rexel--ready-p (conn)
  "Return non-nil when CONN is open and has been welcomed."
  (and conn (rexel--conn-client-id conn)))

(defun rexel--stop-ssh (endpoints)
  "Stop the ssh forwards of ENDPOINTS that no connection uses."
  (dolist (endpoint endpoints)
    (unless (seq-some (lambda (conn)
                        (member endpoint (list (rexel--conn-endpoint conn)
                                               (rexel--conn-forwarding conn))))
                      rexel--conns)
      (rexel--ssh-close endpoint))))

(defun rexel--forget-conn (conn)
  "Forget CONN, and stop the ssh forwards of its endpoints no other uses."
  (setq rexel--conns (delq conn rexel--conns))
  (rexel--stop-ssh (rexel--conn-endpoints conn)))

(defun rexel--reconnect (conn)
  "Dial CONN again after its delay, doubling it up to 30 seconds.
Once no session or callback waits for CONN, it is forgotten instead."
  (let ((delay (or (rexel--conn-delay conn) 1)))
    (when (rexel--conn-timer conn)
      (cancel-timer (rexel--conn-timer conn)))
    (setf (rexel--conn-delay conn) (min 30 (* 2 delay))
          (rexel--conn-timer conn)
          (run-at-time delay nil
                       (lambda ()
                         (setf (rexel--conn-timer conn) nil)
                         (if (or (rexel--conn-sessions conn)
                                 (rexel--conn-on-ready conn))
                             (condition-case nil
                                 (rexel--dial conn)
                               (error
                                (rexel--fail-waiters conn)
                                (rexel--reconnect conn)))
                           (rexel--forget-conn conn)
                           (rexel--run-connection-functions conn 'closed)))))))

(defun rexel--fail-waiters (conn)
  "Drop the callbacks waiting for CONN, saying it cannot be reached, and why.
Return non-nil if there were any."
  (let ((failure (cl-shiftf (rexel--conn-failure conn) nil)))
    (when (rexel--conn-on-ready conn)
      (setf (rexel--conn-on-ready conn) nil)
      (message "rexel: cannot reach %s%s" (rexel--conn-name conn)
               (if failure (concat ": " failure) ""))
      t)))

(defun rexel--on-control-message (conn text)
  "Dispatch the control message TEXT received on CONN."
  (let ((msg (rexel--parse-json text)))
    (pcase (alist-get 'type msg)
      ("welcome"
       (setf (rexel--conn-untried conn) nil)
       (let ((protocol (alist-get 'protocol msg))
             (revision (or (alist-get 'api_revision msg) 0)))
         (if (and (equal protocol "rex.control.v1")
                  (eql revision rexel--api-revision))
             (let ((client (alist-get 'client msg)))
               (setf (rexel--conn-client-id conn) (or (alist-get 'id client) t)
                     (rexel--conn-token conn) (alist-get 'reconnect_token client)
                     (rexel--conn-failure conn) nil
                     (rexel--conn-max-bytes conn)
                     (alist-get 'max_message_bytes (alist-get 'limits msg)))
               ;; Stop the forwards of the endpoints that did not answer,
               ;; unless another connection uses them.
               (rexel--stop-ssh
                (remove (rexel--conn-endpoint conn) (rexel--conn-endpoints conn)))
               (if (not (rexel--conn-delay conn))
                   (when-let* ((host (rexel--conn-host conn)))
                     (message "rexel: connected to %s" host))
                 (setf (rexel--conn-delay conn) nil)
                 (message "rexel: %s to %s"
                          (if (alist-get 'resumed client)
                              "reconnected"
                            "re-attached as a new client")
                          (rexel--conn-name conn))
                 (rexel--reattach conn))
               ;; After `rexel--reattach': typing can run while this write
               ;; waits for room, and must find the sessions being attached.
               (rexel--declare-actions conn)
               ;; That write closes CONN when it is given up.
               (when (rexel--ready-p conn)
                 (rexel--run-connection-functions conn 'connected))
               (let ((callbacks (nreverse (rexel--conn-on-ready conn))))
                 (setf (rexel--conn-on-ready conn) nil)
                 (dolist (callback callbacks) (funcall callback conn))))
           (rexel--ws-close (rexel--conn-ws conn))
           (message "rexel: server speaks %s revision %s, rexel needs %s revision %d; update Rex"
                    protocol revision "rex.control.v1" rexel--api-revision))))
      ("response"
       (let* ((id (alist-get 'id msg))
              (callback (gethash id (rexel--conn-pending conn))))
         (remhash id (rexel--conn-pending conn))
         (when callback
           (funcall callback (alist-get 'payload msg) (alist-get 'error msg)))))
      ("event" (rexel--on-event conn (alist-get 'payload msg))))))

(defun rexel--on-control-close (conn)
  "Redial CONN if sessions are attached to it, else forget it.
Uploads fail either way, and so do downloads still waiting for their
ticket and the requests of `rexel-request'.  Block streams run on their
own connections and stay up while CONN redials; without sessions they
end, and the buffers stay for reading until `rexel-attach' reuses them.
`rexel-connection-functions' get `lost' for the drop alone, not for each
redial that fails."
  (pcase-dolist (`(,_sid . ,timer) (rexel--conn-refresh-timers conn))
    (cancel-timer timer))
  (setf (rexel--conn-refresh-timers conn) nil
        (rexel--conn-client-id conn) nil
        (rexel--conn-closing conn) nil
        (rexel--conn-held conn) nil
        (rexel--conn-busy conn) nil
        (rexel--conn-declaring conn) nil
        (rexel--conn-scope conn) nil
        (rexel--conn-scope-waiting conn) nil)
  ;; The answer of a move went with the connection.  The view of whichever
  ;; session has a block streams its closed buffer again.
  (pcase-dolist (`(,bid . ,target) (cl-shiftf (rexel--conn-moving conn) nil))
    (when-let* ((buf (rexel--stale-block-buffer bid)))
      (setf (buffer-local-value 'rexel--session-id buf) target)))
  (clrhash (rexel--conn-pending conn))
  (rexel--fail-transfers conn)
  (dolist (cell (copy-sequence (rexel--conn-waiting conn)))
    (rexel--answer-request
     conn cell nil
     (rexel--error-object "closed" "The connection to the Rex server closed")))
  (if (rexel--conn-sessions conn)
      (let ((redialling (rexel--conn-delay conn)))
        (setf (rexel--conn-revisions conn) nil)
        (unless (or (rexel--fail-waiters conn) redialling)
          (message "rexel: connection to %s lost, reconnecting"
                   (rexel--conn-name conn)))
        (rexel--reconnect conn)
        (unless redialling
          (rexel--run-connection-functions conn 'lost)))
    (rexel--forget-conn conn)
    (rexel--forwards-close (rexel--session-forwards conn))
    (dolist (buf (buffer-list))
      (when (eq (buffer-local-value 'rexel--conn buf) conn)
        (rexel--end-stream buf "control connection closed")
        (with-current-buffer buf
          (setq rexel--conn nil)
          ;; A password typed now would go nowhere.
          (ghostel-set-password-pid nil))))
    (unless (rexel--fail-waiters conn)
      (message "rexel: control connection to %s closed" (rexel--conn-name conn)))
    (rexel--run-connection-functions conn 'closed)))

(defvar rexel--exit-timeout 1
  "Seconds Emacs waits for a server's answer when it exits or disconnects.")

(defun rexel--send-close (conn)
  "Explicitly close CONN's control connection and return its fallback process.
The server ends this client at once and the close callback is suppressed.
Return the fallback Emacs process for an open or connecting connection."
  (let* ((ws (rexel--conn-ws conn))
         (key (and ws (rexel--ws-conn ws)))
         (process (and ws (rexel--ws-process ws))))
    (when ws
      (setf (rexel--ws-on-close ws) #'ignore
            (rexel--ws-on-message ws) #'ignore))
    (cond
     ((or (null ws) (memq (rexel--ws-ready-state ws) '(closed closing)))
      nil)
     ((eq (rexel--ws-ready-state ws) 'open)
      (if (rexel--write-earliest key)
          (rexel--ws-close ws nil nil)
        (rexel--ws-close ws 1001 ""))
      process)
     ((eq (rexel--ws-ready-state ws) 'connecting)
      (rexel--ws-close ws nil nil)
      process))))

(defun rexel--leave-servers ()
  "Send every control connection a close frame, for `kill-emacs-hook'.
The server then ends this client at once; one whose connection drops stays
attached to its sessions for a minute.  A connection being written to is left
to drop, as the frame would wait behind that write.  The tunnel blocks of the
port forwards are closed first: the server keeps those of a client that left.
The ssh forwards stop once the server has closed their connections, or after
`rexel--exit-timeout' seconds."
  (ignore-errors (rexel--forwards-leave))
  (ignore-errors (rexel--destroy-held-sessions))
  (let ((end (+ (float-time) rexel--exit-timeout))
        processes)
    (dolist (conn rexel--conns)
      (when-let* ((ws (rexel--conn-ws conn))
                  (process (ignore-errors (rexel--send-close conn))))
        (push process processes)))
    ;; Compatibility processes pass the close frames on only while live.
    (if processes
        (while (and (seq-some #'process-live-p processes) (< (float-time) end))
          (accept-process-output nil 0.05))
      (when rexel--conns
        (accept-process-output nil 0.05))))
  (ignore-errors (rexel--ssh-close-all)))

(add-hook 'kill-emacs-hook #'rexel--leave-servers)

(defun rexel--destroy-held-sessions (&optional conns)
  "Destroy the empty sessions kept for `rexel-undo-close' on CONNS.
CONNS are the connections Emacs is about to leave, by default all: the server
lets the blocks go then, and no event would destroy the sessions.  Wait up to
`rexel--exit-timeout' seconds for the server's answers."
  (when rexel-destroy-empty-sessions
    (let ((end (+ (float-time) rexel--exit-timeout))
          (asked nil))
      (dolist (conn (or conns rexel--conns))
        (when-let* (((rexel--ready-p conn))
                    (sids (delete-dups (mapcar #'cdr (rexel--conn-held conn)))))
          (setf (rexel--conn-held conn) nil)
          (dolist (sid sids)
            (rexel--destroy-if-empty conn sid))
          (push conn asked)))
      (while (and (seq-some (lambda (conn)
                              (and (rexel--ready-p conn)
                                   (not (hash-table-empty-p
                                         (rexel--conn-pending conn)))))
                            asked)
                  (< (float-time) end))
        (accept-process-output nil 0.05)))))

(defun rexel--run-functions (hook &rest args)
  "Call the functions of HOOK, a symbol, with ARGS.
An error in one is shown as a message and keeps nothing from the others."
  (run-hook-wrapped
   hook
   (lambda (function)
     (condition-case err
         (apply function args)
       (error (message "rexel: %s: %s" hook (error-message-string err))))
     nil)))

(defun rexel--run-connection-functions (conn state)
  "Call `rexel-connection-functions' for CONN, which is now in STATE."
  (rexel--run-functions 'rexel-connection-functions
                        (rexel--conn-host conn) state))

(defun rexel--run-event-functions (conn event)
  "Call `rexel-event-functions' for EVENT received on CONN.
An event of a session comes inside a `session_event', and is passed
without it."
  (let* ((payload (alist-get 'payload event))
         (session (equal (alist-get 'type event) "session_event"))
         (inner (if session (alist-get 'event payload) event)))
    (rexel--run-functions 'rexel-event-functions
                          (alist-get 'type inner) (alist-get 'payload inner)
                          (and session (alist-get 'session_id payload))
                          (rexel--conn-host conn))))

(defun rexel--on-event (conn event)
  "Handle EVENT received on CONN, after `rexel-event-functions' ran for it.
Handlers must tolerate events that arrive before the `session.attach'
response or repeat a change the view already has."
  (let ((payload (alist-get 'payload event)))
    (rexel--run-event-functions conn event)
    (pcase (alist-get 'type event)
      ("session_event"
       (let* ((sid (alist-get 'session_id payload))
              (inner (alist-get 'event payload))
              (inner-payload (alist-get 'payload inner)))
         (pcase (alist-get 'type inner)
           ("block_closed"
            (setf (rexel--conn-held conn)
                  (assoc-delete-all (alist-get 'block_id inner-payload)
                                    (rexel--conn-held conn)))
            (when-let* ((buf (gethash (alist-get 'block_id inner-payload)
                                      (rexel--conn-blocks conn)))
                        ((equal sid (buffer-local-value 'rexel--session-id buf))))
              (rexel--discard-buffer buf))
            (rexel--forward-block-closed conn (alist-get 'block_id inner-payload))
            (when rexel-destroy-empty-sessions
              (rexel--destroy-if-empty conn sid)))
           ("session_view_changed"
            (when (assoc sid (rexel--conn-sessions conn))
              (rexel--schedule-view-refresh conn sid)))
           ("block_event"
            (rexel--on-block-event conn inner-payload))
           ("session_destroyed" (rexel--forget-session conn sid)))))
      ("session_destroyed"
       (rexel--forget-session conn (alist-get 'session_id payload)))
      ("client_perform_requested" (rexel--on-perform conn payload)))))


;;; Watched writes

(cl-defstruct (rexel--write (:constructor rexel--make-write) (:copier nil))
  "A write that may wait for room in the socket of PROCESS.
ON-STALL gives it up, TIMER watches it, and it has until DEADLINE.  SIZE
is the bytes it writes, nil for a filter, which may write none."
  process on-stall timer deadline size)

(defvar rexel--writes nil
  "The `rexel--write's in progress, innermost first.
`process-send-string' returns only when the socket took everything, and
Emacs reads no keys meanwhile.  Timers and filters run during that wait,
so writes nest in it, and a write can only return after those inside it.
The symbol `handler' stands for a message handler running.")

(defvar rexel--writes-overdue nil
  "Writes past their first deadline that wait for a write to another socket.
Upload chunks hold back while there are any, so that these can return.
Inside a message handler it starts empty: the writes around the handler
cannot return before it does.")

(defvar rexel--handler-began nil
  "When the running message handler began or last had its time counted.")

(defconst rexel--write-rate 16384
  "Bytes per second the slowest working link is expected to take.")

(defun rexel--write-earliest (process)
  "Return the earliest write in progress to the socket of PROCESS, if any.
A filter, which has no SIZE, does not count."
  (cl-find-if (lambda (write)
                (and (rexel--write-p write)
                     (rexel--write-size write)
                     (eq (rexel--write-process write) process)))
              rexel--writes :from-end t))

(defun rexel--watched-write (process on-stall write &optional size)
  "Call WRITE, which writes SIZE bytes to PROCESS, and return its value.
A write not done within `rexel--connect-timeout', plus the time SIZE takes
at `rexel--write-rate', is given up by calling ON-STALL or, without it, by
deleting PROCESS.  A write queued behind an earlier one to the same socket
adds the time of its SIZE to that write's deadline."
  (let* ((seconds (/ (or size 0) (float rexel--write-rate)))
         (earliest (rexel--write-earliest process))
         (entry (rexel--make-write
                 :process process :on-stall on-stall :size size
                 :deadline (+ (float-time) rexel--connect-timeout seconds)))
         (rexel--writes (progn (rexel--count-handler-time)
                               (cons entry rexel--writes))))
    (when earliest
      (cl-incf (rexel--write-deadline earliest) seconds))
    (setf (rexel--write-timer entry)
          (run-at-time (+ rexel--connect-timeout seconds) 1
                       #'rexel--write-stalled entry))
    (unwind-protect
        (funcall write)
      (cancel-timer (rexel--write-timer entry))
      (setq rexel--writes-overdue (delq entry rexel--writes-overdue)))))

(defun rexel--count-handler-time ()
  "Add the time of the innermost message handler to the writes around it.
They cannot return before it does.  The handler's clock then restarts."
  (when (eq (car rexel--writes) 'handler)
    (let ((now (float-time)))
      (dolist (write (seq-take-while #'rexel--write-p (cdr rexel--writes)))
        (cl-incf (rexel--write-deadline write) (- now rexel--handler-began)))
      (setq rexel--handler-began now))))

(defun rexel--unwatched (function)
  "Call FUNCTION, a message handler, marked on `rexel--writes'.
It runs inside the filter's watched write and may take as long as it
likes, as when it prompts: no write counts as stalled while it is
innermost, and its time extends the writes around it."
  (let ((rexel--writes (cons 'handler rexel--writes))
        (rexel--handler-began (float-time))
        (rexel--writes-overdue nil))
    (unwind-protect
        (funcall function)
      (rexel--count-handler-time))))

(defun rexel--write-blocking ()
  "Return the write that everything in progress waits for, if there is one.
That is the innermost write, or the earliest to the same socket, which
it queues behind.  With a message handler innermost it is nil."
  (let ((innermost (car rexel--writes)))
    (when (rexel--write-p innermost)
      (or (rexel--write-earliest (rexel--write-process innermost))
          innermost))))

(defun rexel--write-stalled (write)
  "Give up WRITE if it is what the others wait for and out of time.
Runs every second from its first deadline on.  A write held up by a
write to another socket goes on `rexel--writes-overdue', which holds
upload chunks back so that it can return; one waiting for a message
handler does not, as it cannot return before the handler."
  (let ((blocking (rexel--write-blocking)))
    (cond
     ((and (eq write blocking) (>= (float-time) (rexel--write-deadline write)))
      (if (rexel--write-on-stall write)
          (funcall (rexel--write-on-stall write))
        (let ((sink (rexel--write-process write)))
          (if (processp sink)
              (delete-process sink)
            (when (and (integerp sink) (fboundp 'ghostel-connection-close))
              (ignore-errors (ghostel-connection-close sink nil nil)))))))
     ((and blocking
           (not (eq (rexel--write-process write)
                    (rexel--write-process blocking)))
           (not (memq 'handler (cl-ldiff rexel--writes
                                         (memq write rexel--writes)))))
      (cl-pushnew write rexel--writes-overdue :test #'eq)))))


;;; Session views and block buffers

(defconst rexel--terminal-creator "com.superlogical.terminal"
  "Creator name of Rex terminal blocks.")

(defvar-local rexel--session-id nil
  "ID of the Rex session this block buffer belongs to.")

(defvar-local rexel--block-id nil
  "ID of the Rex block shown in this buffer.")

(defvar-local rexel--block-name nil
  "Name of this buffer's block in its session, nil until a view has it.
See `rexel--view-block-names'.")

(cl-defstruct (rexel--stream (:constructor rexel--make-stream) (:copier nil))
  "One data connection streaming a block's terminal.
MARKER is the prefix of its control messages, including the channel
nonce.  SNAPSHOT holds the complete snapshot chunks
received so far and TAIL the chunks of the incomplete record after them,
both newest first; TAIL is walked again once it holds NEED bytes.
TOKEN is the reconnect token of the latest WELCOME, RECEIVED the number
of stream bytes received over all connections, and RESUME the state to
return to when a RESUME is welcomed.  NATIVE is a Ghostel terminal token,
NATIVE-PROCESS is an optional Emacs compatibility process, NATIVE-TOKEN
distinguishes one native open across reconnects, and NATIVE-WELCOME-TIMER
watches the initial WELCOME."
  native native-process native-token native-welcome-timer marker snapshot tail (need 10)
  token (received 0) resume)

(defvar-local rexel--stream nil
  "This block's current `rexel--stream', or nil.")

(defvar-local rexel--data-state nil
  "Where the data connection is: `welcome', `snapshot', `live' or `closed'.
Nil until the answer to `data.connect'.")

(defvar-local rexel--requested-size nil
  "Last (COLS . ROWS) requested from the server for this block.")

(defvar-local rexel--size-take nil
  "Non-nil when the next size request takes ownership of the block.")

(defvar-local rexel--size-inflight nil
  "The connection a size request is in flight on, or nil.")

(defvar-local rexel--theme-inflight nil
  "The connection a theme request is in flight on, or nil.")

(defvar-local rexel--out-pending nil
  "Typed bytes not yet sent to the server.")

(defvar-local rexel--out-inflight nil
  "The connection a `terminal.write' is in flight on, or nil.")

(defvar-local rexel--shell-pid nil
  "Pid of the block's shell, from the processes Rex reports.")

(defvar-local rexel--shell-program nil
  "Path and argv0 of the block's shell; they change when the shell execs.")

(defvar-local rexel--owner nil
  "ID of the client that owns this block and so sizes it, nil when none does.")

(defvar-local rexel--stale-prompt nil
  "The value of `ghostel-last-prompt' when the shell last execed.
OSC 133 marks count again once a prompt was marked after it.")

(defvar rexel--keep-blocks nil
  "Non-nil while rexel itself kills block buffers, which closes no block.")

(defvar-local rexel--close-on-kill 'unasked
  "Whether killing this buffer closes its block: t, nil or `unasked'.
`rexel--kill-buffer-query' decides.")

(defvar rexel--kill-declined t
  "The sessions with a block the user chose to keep, while bound to a list.
`rexel--kill-buffer-query' adds a session's ID when its answer keeps a
block of it.")

(defconst rexel--same-window
  '(display-buffer-same-window (inhibit-same-window . nil) (category . comint))
  "The `display-buffer' action ghostel's own commands show a terminal with.")

(defun rexel--attach (conn sid callback)
  "Attach CONN to session SID, apply its view and call CALLBACK with it."
  (rexel--request
   conn "session.attach" `((session_id . ,sid))
   (lambda (result err)
     (if err
         (message "rexel: session.attach: %s" (rexel--error-string err))
       (let ((view (alist-get 'view result)))
         (rexel--apply-view conn sid view)
         (rexel--forward-close-leftovers conn sid)
         (funcall callback view))))))

(defun rexel--attach-session (conn sid &optional display)
  "Attach CONN to session SID and show it as DISPLAY says.
DISPLAY is a value of `rexel-attach-display'; nil shows the focused block."
  (rexel--attach conn sid
                 (lambda (view)
                   (rexel--show-attached conn sid view display))))

(defun rexel--with-session (conn sid callback)
  "Call CALLBACK with the view of session SID on CONN, attaching if needed.
The server answers nothing about a session that is being reattached."
  (cond ((member sid (rexel--conn-attaching conn))
         (message "rexel: the session is still being reattached"))
        ((assoc sid (rexel--conn-sessions conn))
         (rexel--with-view conn sid callback))
        (t (rexel--attach conn sid callback))))

(defun rexel--show-attached (conn sid view display)
  "Show session SID's VIEW on CONN as DISPLAY, a `rexel-attach-display' value."
  (let ((tab (rexel--active-tab view))
        (blocks (rexel--view-terminal-blocks view)))
    (cond
     ((null blocks)
      (message "rexel: Rex session %s has no terminal" (alist-get 'label view)))
     ((null (cdr blocks))
      (rexel--show-focused-block conn view))
     ((eq display 'ask)
      (rexel--read-attach-choice
       conn sid view
       (lambda (choice)
         (pcase choice
           (`(block . ,bid)
            (unless (rexel--pop-to-block conn bid)
              (message "rexel: the Rex block is gone")))
           (`(tab . ,tab)
            (rexel--tab-again conn sid (alist-get 'window_id tab)
                              (apply-partially #'rexel--show-tab conn sid)))))))
     ((and (eq display 'layout) (rexel--tab-block tab))
      (rexel--show-tab conn sid view tab))
     (t (rexel--show-focused-block conn view)))))

(defun rexel--prompt-later (function)
  "Call FUNCTION, which prompts, from a timer and ignore a quit out of it.
A message handler that prompts holds up the messages after it in the
same read, and a quit out of it drops them."
  (run-at-time 0 nil
               (lambda ()
                 (rexel--unwatched
                  (lambda () (condition-case nil (funcall function) (quit nil)))))))

(defun rexel--with-view (conn sid callback)
  "Fetch session SID's view on CONN, apply it and call CALLBACK with it.
A session detached meanwhile is left alone."
  (rexel--busy-request
   conn sid "session.view" `((session_id . ,sid))
   (lambda (view err)
     (cond
      (err (message "rexel: session.view: %s" (rexel--error-string err)))
      ((assoc sid (rexel--conn-sessions conn))
       (rexel--apply-view conn sid view)
       (funcall callback view))))))

(defun rexel--tab-again (conn sid tab-id callback)
  "Call CALLBACK with session SID's current view on CONN and tab TAB-ID in it."
  (rexel--with-view
   conn sid
   (lambda (view)
     (if-let* ((tab (seq-find (lambda (w) (equal (alist-get 'window_id w) tab-id))
                              (alist-get 'windows view))))
         (funcall callback view tab)
       (message "rexel: the Rex tab is gone")))))

(defun rexel--pop-to-block (conn bid &optional action)
  "Pop to the buffer of block BID on CONN and return it, if it has one.
ACTION is the `display-buffer' action to show it with."
  (let ((buf (gethash bid (rexel--conn-blocks conn))))
    (when (buffer-live-p buf)
      (pop-to-buffer buf action))))

(defun rexel--show-block (conn sid bid &optional action)
  "Show block BID of session SID on CONN, attaching to the session if needed.
ACTION is the `display-buffer' action to show it with."
  (rexel--with-session
   conn sid
   (lambda (_view)
     (unless (rexel--pop-to-block conn bid action)
       (message "rexel: the Rex block is gone")))))

(defun rexel--tab-layout (tab)
  "Return the layout of TAB's tiled blocks, or nil.
Floating layers hold their blocks above it and are left out."
  (alist-get 'layout (seq-first (alist-get 'layers tab))))

(defun rexel--tab-terminal-blocks (tab)
  "Return TAB's terminal blocks as (BLOCK . LAYER), the tiled layer's first."
  (let (blocks)
    (seq-doseq (layer (alist-get 'layers tab))
      (seq-doseq (block (alist-get 'blocks layer))
        (when (equal (alist-get 'creator_name block) rexel--terminal-creator)
          (push (cons block layer) blocks))))
    (nreverse blocks)))

(defun rexel--layer-minimized-p (layer)
  "Return non-nil when Rex hides LAYER's blocks."
  (equal (alist-get 'state layer) "minimized"))

(defun rexel--layer-note (layer)
  "Return \" (floating)\" or \" (minimized)\" for a LAYER above the layout, else \"\"."
  (cond ((rexel--layer-minimized-p layer) " (minimized)")
        ((equal (alist-get 'kind layer) "tiled") "")
        (t " (floating)")))

(defun rexel--tab-block (tab)
  "Return the ID of TAB's focused terminal block, else of its first one.
A block in a minimized layer comes last.  Nil when TAB has no terminal."
  (let ((blocks (rexel--tab-terminal-blocks tab))
        (focused (alist-get 'focused_block_id tab)))
    (when-let* ((entry (or (seq-find (lambda (b) (equal (alist-get 'block_id (car b))
                                                       focused))
                                     blocks)
                           (seq-find (lambda (b) (not (rexel--layer-minimized-p (cdr b))))
                                     blocks)
                           (car blocks))))
      (alist-get 'block_id (car entry)))))

(defun rexel--block-tab (view bid)
  "Return the tab of VIEW holding block BID in any of its layers, or nil."
  (seq-find (lambda (tab)
              (seq-some (lambda (layer)
                          (seq-some (lambda (b) (equal (alist-get 'block_id b) bid))
                                    (alist-get 'blocks layer)))
                        (alist-get 'layers tab)))
            (alist-get 'windows view)))

(defun rexel--view-block-owner (view bid)
  "Return the ID of the client owning block BID in VIEW, or nil."
  (seq-some (lambda (tab)
              (seq-some (lambda (entry)
                          (and (equal (alist-get 'block_id (car entry)) bid)
                               (alist-get 'owner (car entry))))
                        (rexel--tab-terminal-blocks tab)))
            (alist-get 'windows view)))

(defun rexel--show-tab (conn sid view tab)
  "Show TAB of session SID's VIEW on CONN.
A tab with a split gets the selected frame's windows rebuilt from its layout;
a tab of one block pops to it, and a tab without a layout to its focused block."
  (let ((layout (rexel--tab-layout tab)))
    (if (alist-get 'split layout)
        (rexel--layout-windows conn sid view tab)
      (unless (rexel--pop-to-block conn (or (alist-get 'block_id layout)
                                            (rexel--tab-block tab)))
        (message "rexel: Rex tab %s holds no terminal"
                 (rexel--tab-name (rexel--session-numbers conn sid view) tab))))))

(defun rexel--tab-label (tab)
  "Return the label TAB was given, or nil.
The server labels a tab without one \"Window\" and the end of its ID."
  (let ((label (alist-get 'label tab))
        (id (alist-get 'window_id tab)))
    (unless (or (member label '(nil ""))
                (and (>= (length id) 8)
                     (equal label (concat "Window " (substring id -8)))))
      label)))

(defun rexel--tab-number (numbers tab)
  "Return TAB's number in NUMBERS, those of `rexel--view-numbers'."
  (cdr (assoc (alist-get 'window_id tab) numbers)))

(defun rexel--tab-name (numbers tab)
  "Return TAB's label, or for a tab without one its number in NUMBERS."
  (or (rexel--tab-label tab)
      (format "tab %d" (rexel--tab-number numbers tab))))

(defun rexel--number-ids (ids numbers)
  "Return an (ID . NUMBER) for each of IDS, no two with the same number.
An ID keeps its number in the alist NUMBERS.  The others get the lowest
numbers left, from 1."
  (let ((kept (mapcar (lambda (id) (cdr (assoc id numbers))) ids))
        (n 0))
    (cl-mapcar (lambda (id number)
                 (cons id (or number
                              (progn (while (memq (cl-incf n) kept))
                                     n))))
               ids kept)))

(defun rexel--view-numbers (view numbers)
  "Return the numbers of VIEW's tabs and terminal blocks.
A tab has a (WINDOW-ID . NUMBER) among the tabs, and a block a
\((WINDOW-ID . BLOCK-ID) . NUMBER) among the terminal blocks of its tab.
NUMBERS are those of the session's view before: a tab keeps its number,
and a block its number in its tab, see `rexel--number-ids'."
  (let ((tabs (alist-get 'windows view)))
    (append
     (rexel--number-ids (seq-map (lambda (tab) (alist-get 'window_id tab)) tabs)
                        numbers)
     (seq-mapcat (lambda (tab)
                   (rexel--number-ids
                    (mapcar (lambda (entry)
                              (cons (alist-get 'window_id tab)
                                    (alist-get 'block_id (car entry))))
                            (rexel--tab-terminal-blocks tab))
                    numbers))
                 tabs))))

(defun rexel--session-numbers (conn sid view)
  "Return the numbers of the tabs and blocks of session SID's VIEW on CONN.
See `rexel--view-numbers'."
  (rexel--view-numbers
   view (alist-get sid (rexel--conn-numbers conn) nil nil #'equal)))

(defun rexel--view-block-names (view numbers)
  "Return the (BLOCK-ID . NAME) of every terminal block in VIEW.
NAME is the label of the block's tab, or for a tab without one its
number in NUMBERS, those `rexel--view-numbers' returns for VIEW.  A
block that is not number 1 in its tab gets its number too, as in 2.3."
  (seq-mapcat
   (lambda (tab)
     (let ((name (or (rexel--tab-label tab)
                     (number-to-string (rexel--tab-number numbers tab)))))
       (mapcar (lambda (entry)
                 (let* ((bid (alist-get 'block_id (car entry)))
                        (n (cdr (assoc (cons (alist-get 'window_id tab) bid)
                                       numbers))))
                   (cons bid (if (eql n 1) name (format "%s.%d" name n)))))
               (rexel--tab-terminal-blocks tab))))
   (alist-get 'windows view)))

(defun rexel--home-relative (dir home)
  "Return DIR with a leading HOME directory written as ~."
  (let ((home (and home (file-name-as-directory home))))
    (cond ((null home) dir)
          ((equal (file-name-as-directory dir) home) "~")
          ((string-prefix-p home dir) (concat "~/" (substring dir (length home))))
          (t dir))))

(defun rexel--block-description (block process)
  "Describe BLOCK by the foreground program and directory in PROCESS.
PROCESS is a `terminal.process' report, or nil; without one, or before
the block's shell started, BLOCK's label describes it.  The program is
named by the base name of the first of its script, argv0 and name."
  (let* ((fg (alist-get 'foreground process))
         (program (seq-some (lambda (key) (alist-get key fg)) '(script argv0 name)))
         (cwd (alist-get 'cwd fg)))
    (if (or (null program) (member (alist-get 'name fg) '(nil "login" "rex")))
        (let ((label (alist-get 'label block)))
          (if (member label '(nil "")) "block" label))
      (concat (string-remove-prefix "-" (file-name-nondirectory program))
              (when cwd
                (concat " in " (rexel--home-relative cwd (alist-get 'home process))))))))

(defun rexel--attach-choices (view processes numbers)
  "Return VIEW's terminal blocks and tabs as (NAME . CHOICE).
CHOICE is (block . BLOCK-ID) or (tab . TAB).  PROCESSES maps block IDs
to their `terminal.process' reports, which describe the blocks, and
NUMBERS are the tabs' numbers, those of `rexel--view-numbers'.  The
active tab's focused block comes first, the tabs last.  A block above its
tab's layout is marked floating or minimized.  A name that repeats gets
its block's ID or its tab's number appended."
  (let ((focused (alist-get 'focused_block_id (rexel--active-tab view)))
        blocks tabs)
    ;; Each entry is (NAME SUFFIX . CHOICE) until the names are unique.
    (seq-do
     (lambda (tab)
       (let ((name (rexel--tab-name numbers tab)))
         (pcase-dolist (`(,block . ,layer) (rexel--tab-terminal-blocks tab))
           (let ((bid (alist-get 'block_id block)))
             (push `(,(format "%s: %s%s" name
                              (rexel--block-description
                               block (cdr (assoc bid processes)))
                              (rexel--layer-note layer))
                     ,(substring bid -6) block . ,bid)
                   blocks)))
         (push `(,(format "Layout of %s" name)
                 ,(number-to-string (rexel--tab-number numbers tab))
                 tab . ,tab)
               tabs)))
     (alist-get 'windows view))
    (setq blocks (nreverse blocks))
    (when-let* ((first (seq-find (lambda (e) (equal (cdddr e) focused)) blocks)))
      (setq blocks (cons first (delq first blocks))))
    (let ((entries (append blocks (nreverse tabs))))
      (mapcar (lambda (e)
                (cons (if (cdr (seq-filter (lambda (o) (equal (car o) (car e)))
                                           entries))
                          (format "%s <%s>" (car e) (cadr e))
                        (car e))
                      (cddr e)))
              entries))))

(defvar rexel-read-choice-function #'rexel--read-choice
  "Function that reads one of a session's blocks and tabs.
Its arguments are the prompt, an alist of (NAME . CHOICE) with the
default first, and the session's connection, ID and view.
It returns the CHOICE read: (block . BLOCK-ID) or (tab . TAB).")

(defun rexel--read-choice (prompt choices &rest _)
  "Return the CHOICE read with PROMPT from CHOICES, an alist kept in order."
  (let ((table (lambda (string pred action)
                 (if (eq action 'metadata)
                     '(metadata (display-sort-function . identity)
                                (cycle-sort-function . identity))
                   (complete-with-action action choices string pred)))))
    (cdr (assoc (completing-read prompt table nil t nil nil (caar choices))
                choices))))

(defun rexel--with-processes (conn sid bids callback)
  "Call CALLBACK with the process reports of the blocks BIDS.
The blocks are of session SID on CONN.  The reports are the answers of
`terminal.process' as (BLOCK-ID . REPORT); a block whose report takes
more than 1.5 seconds is left out."
  (let* ((pending (length bids))
         (reports nil)
         (timer nil)
         (finish (lambda ()
                   (when timer
                     (cancel-timer timer)
                     (setq timer nil)
                     (funcall callback reports)))))
    (setq timer (run-at-time 1.5 nil finish))
    (if (null bids)
        (funcall finish)
      (dolist (bid bids)
        (rexel--request
         conn "com.superlogical.terminal.process"
         `((session_id . ,sid) (block_id . ,bid))
         (lambda (result err)
           (unless err
             (push (cons bid result) reports))
           (when (zerop (cl-decf pending))
             (funcall finish))))))))

(defun rexel--read-attach-choice (conn sid view callback)
  "Ask for one of the blocks or tabs of session SID's VIEW on CONN.
Call CALLBACK with the CHOICE of `rexel--attach-choices' read.  The blocks'
process reports, which name them, are fetched first.  A block without one
is named by its label.  Nothing is asked, or done with the answer, once
the session is detached."
  (let ((attached (lambda () (assoc sid (rexel--conn-sessions conn)))))
    (rexel--with-processes
     conn sid (mapcar #'car (rexel--view-terminal-blocks view))
     (lambda (processes)
       (when (funcall attached)
         (rexel--prompt-later
          (lambda ()
            (let ((choice (funcall rexel-read-choice-function
                                   "Rex block or layout: "
                                   (rexel--attach-choices
                                    view processes
                                    (rexel--session-numbers conn sid view))
                                   conn sid view)))
              (when (and choice (funcall attached))
                (funcall callback choice))))))))))

(defun rexel--reattach (conn)
  "Attach CONN again to its sessions and resume their typing and sizing.
A block whose `data.connect' went with the connection is streamed again.
A session detached from meanwhile is attached to as well and then detached
from: the server resumes a client with its sessions, and closes a tunnel
block only for one attached to its session."
  (setf (rexel--conn-left conn)
        (seq-remove (lambda (sid) (assoc sid (rexel--conn-sessions conn)))
                    (rexel--conn-left conn))
        (rexel--conn-attaching conn)
        (append (mapcar #'car (rexel--conn-sessions conn))
                (copy-sequence (rexel--conn-left conn))))
  (dolist (sid (copy-sequence (rexel--conn-attaching conn)))
    (dolist (buf (rexel--session-buffers sid))
      (with-current-buffer buf
        (when (eq rexel--conn conn)
          ;; The server may have run the write whose answer was lost, so
          ;; it is not sent again.
          (when rexel--out-inflight
            (message "rexel: %s: keys typed as the connection dropped may be lost"
                     (buffer-name)))
          (setq rexel--out-inflight nil
                rexel--size-inflight nil
                rexel--theme-inflight nil)
          (unless rexel--data-state
            (setq rexel--data-state 'closed)))))
    (rexel--request
     conn "session.attach" `((session_id . ,sid))
     (lambda (result err)
       (setf (rexel--conn-attaching conn)
             (delete sid (rexel--conn-attaching conn)))
       (cond
        ;; Detached during the drop, or while the request was in flight, when
        ;; the detach may have reached the server first.
        ((not (assoc sid (rexel--conn-sessions conn)))
         (if err
             (cl-callf2 delete sid (rexel--conn-left conn))
           (rexel--forward-close-leftovers
            conn sid
            (lambda ()
              (cl-callf2 delete sid (rexel--conn-left conn))
              ;; It may have been attached to again.
              (unless (assoc sid (rexel--conn-sessions conn))
                (rexel--request conn "session.detach"
                                `((session_id . ,sid))))))))
        ((equal (alist-get 'code err) "session_not_found")
         (rexel--forget-session conn sid))
        (err
         (message "rexel: session.attach: %s" (rexel--error-string err))
         ;; Their tunnel blocks cannot be reached.
         (rexel--forwards-close (rexel--session-forwards conn sid)))
        (t
         (dolist (buf (rexel--session-buffers sid))
           (rexel--flush-out buf))
         (rexel--apply-view conn sid (alist-get 'view result))
         (rexel--forwards-resume conn sid)
         (rexel--forward-close-leftovers conn sid)
         (dolist (buf (rexel--session-buffers sid))
           (with-current-buffer buf
             ;; A status may have been removed unseen meanwhile.
             (rexel--fetch-status 'prune)
             (rexel--sync-theme)
             (rexel--sync-size)
             ;; A port may have opened or closed unseen meanwhile.
             (when (and (eq rexel--conn conn) (rexel--conn-host conn))
               (rexel--ports-fetch))))))))))

(defun rexel--view-focused-block (view)
  "Return the ID of VIEW's focused terminal block, else of its first one."
  (let ((blocks (rexel--view-terminal-blocks view))
        (bid (alist-get 'focused_block_id (rexel--active-tab view))))
    (if (assoc bid blocks) bid (caar blocks))))

(defun rexel--show-focused-block (conn view)
  "Pop to the buffer of VIEW's focused block on CONN.
Without a focused terminal block, pop to VIEW's first terminal block."
  (rexel--pop-to-block conn (rexel--view-focused-block view)))

(defun rexel--active-tab (view)
  "Return VIEW's active tab, or nil."
  (seq-find (lambda (w) (equal (alist-get 'window_id w)
                               (alist-get 'active_window_id view)))
            (alist-get 'windows view)))

(defun rexel--schedule-view-refresh (conn sid)
  "Refresh session SID's view on CONN shortly, coalescing bursts of events."
  (unless (assoc sid (rexel--conn-refresh-timers conn))
    (push (cons sid (run-at-time 0.1 nil #'rexel--refresh-view conn sid))
          (rexel--conn-refresh-timers conn))))

(defun rexel--refresh-view (conn sid)
  "Fetch session SID's view on CONN and reconcile block buffers."
  (setf (alist-get sid (rexel--conn-refresh-timers conn) nil t #'equal) nil)
  (when (rexel--ready-p conn)
    (rexel--request conn "session.view" `((session_id . ,sid))
                    (lambda (view err)
                      (cond
                       ;; Destroyed while the request was in flight; the
                       ;; session_destroyed event cleans up.
                       ((equal (alist-get 'code err) "session_not_found"))
                       (err (message "rexel: session.view: %s"
                                     (rexel--error-string err)))
                       ;; The session may have been detached while the
                       ;; request was in flight.
                       ((assoc sid (rexel--conn-sessions conn))
                        (rexel--apply-view conn sid view)))))))

(defun rexel--forget-session (conn sid)
  "Drop session SID from CONN, kill its block buffers and close its forwards."
  (when-let* ((timer (alist-get sid (rexel--conn-refresh-timers conn)
                                nil nil #'equal)))
    (cancel-timer timer))
  (setf (alist-get sid (rexel--conn-refresh-timers conn) nil t #'equal) nil
        (alist-get sid (rexel--conn-sessions conn) nil t #'equal) nil
        (alist-get sid (rexel--conn-revisions conn) nil t #'equal) nil
        (alist-get sid (rexel--conn-numbers conn) nil t #'equal) nil
        (rexel--conn-attaching conn) (delete sid (rexel--conn-attaching conn))
        (rexel--conn-held conn) (seq-remove (lambda (held) (equal sid (cdr held)))
                                            (rexel--conn-held conn)))
  (mapc #'rexel--discard-buffer (rexel--session-buffers sid))
  (rexel--forwards-close (rexel--session-forwards conn sid)))

(defun rexel--destroy-if-empty (conn sid)
  "Destroy session SID on CONN if it is attached and holds no block.
A session with a block buffer on CONN holds one, and so does one with a
block `rexel-undo-close' can reopen; the server's `session.list_blocks'
also has the blocks outside of every tab.  The forwards that are the
session's own, as that of an ssh agent, are closed first.  A session
with a request of `rexel--busy-request' unanswered stays."
  (cl-flet ((unused-p ()
              (and (assoc sid (rexel--conn-sessions conn))
                   (not (member sid (rexel--conn-attaching conn)))
                   (not (rassoc sid (rexel--conn-held conn)))
                   (not (seq-some
                         (lambda (buf)
                           (eq (buffer-local-value 'rexel--conn buf) conn))
                         (rexel--session-buffers sid))))))
    (when (unused-p)
      (rexel--session-request
       conn sid "session.list_blocks"
       (lambda (result)
         (when (and (unused-p)
                    (not (member sid (rexel--conn-busy conn))))
           ;; The `block_closed' event of a tunnel asks again.
           (rexel--forwards-close (rexel--session-forwards conn sid))
           (when (seq-empty-p (alist-get 'blocks result))
             (rexel--session-request conn sid "session.destroy" #'ignore))))))))

(defun rexel--session-buffers (sid)
  "Return the block buffers of session SID on any connection, streaming or not."
  (and sid
       (seq-filter (lambda (buf)
                     (equal (buffer-local-value 'rexel--session-id buf) sid))
                   (buffer-list))))

(defun rexel--view-terminal-blocks (view)
  "Return the (BLOCK-ID . LABEL) of every terminal block in VIEW."
  (mapcan (lambda (tab)
            (mapcar (lambda (entry)
                      (cons (alist-get 'block_id (car entry))
                            (alist-get 'label (car entry))))
                    (rexel--tab-terminal-blocks tab)))
          (alist-get 'windows view)))

(defun rexel--apply-view (conn sid view)
  "Make CONN's block buffers for session SID match VIEW.
Responses can arrive out of order, so a VIEW older than the one
already applied is ignored.  A block being closed gets no buffer, and
one being moved neither gets nor loses one."
  (let ((revision (alist-get 'revision view))
        (applied (alist-get sid (rexel--conn-revisions conn) nil nil #'equal)))
    (unless (and applied revision (< revision applied))
      (let* ((numbers (rexel--session-numbers conn sid view))
             (names (rexel--view-block-names view numbers)))
        (setf (alist-get sid (rexel--conn-numbers conn) nil nil #'equal)
              numbers)
        (setf (alist-get sid (rexel--conn-revisions conn) nil nil #'equal)
              revision)
        (setf (alist-get sid (rexel--conn-sessions conn) nil nil #'equal)
              (alist-get 'label view))
        (pcase-dolist (`(,bid . ,_) names)
          (unless (or (member bid (rexel--conn-closing conn))
                      (assoc bid (rexel--conn-moving conn)))
            (rexel--ensure-block-buffer conn sid bid)))
        (dolist (buf (rexel--session-buffers sid))
          (with-current-buffer buf
            (cond ((assoc rexel--block-id names)
                   (setq rexel--owner (rexel--view-block-owner
                                       view rexel--block-id))
                   (force-mode-line-update))
                  ((not (assoc rexel--block-id (rexel--conn-moving conn)))
                   (rexel--discard-buffer buf)))))
        ;; Buffers that trade names: the first pass frees the names the
        ;; second one gives.
        (dotimes (_ 2)
          (pcase-dolist (`(,bid . ,name) names)
            (when-let* ((buf (gethash bid (rexel--conn-blocks conn)))
                        ((buffer-live-p buf)))
              (with-current-buffer buf
                (setq rexel--block-name name)
                (ghostel-update-buffer-name)))))))))

(defun rexel--annotation ()
  "Return the state of this block's stream unless it is live.
`ghostel-annotate-buffer' shows it in buffer pickers."
  (pcase rexel--data-state
    ('live nil)
    ('closed "disconnected")
    (_ "connecting")))

(defun rexel--buffer-name (conn sid name)
  "Return the buffer name for the block called NAME in session SID on CONN.
NAME is the block's name in its session, see `rexel--view-block-names',
or the end of its ID."
  (format "*rex:%s%s:%s*"
          (or (alist-get sid (rexel--conn-sessions conn) nil nil #'equal) "?")
          (if (rexel--conn-host conn) (concat "@" (rexel--conn-host conn)) "")
          name))

(defun rexel-buffer-name-by-tab (tab)
  "Return \"*rex:SESSION@HOST:TAB*\" for this block buffer.
SESSION is the label of its session and HOST that of its server, left
out with its @ for the server found on this machine.  TAB is the name
of the block in its session.  A `rexel-buffer-name-function'."
  (rexel--buffer-name rexel--conn rexel--session-id tab))

(defun rexel--name-buffer (_title)
  "Return this block buffer's name by `rexel-buffer-name-function'.
Return nil until a view named the block, without a connection, and for
a result that is no name.  A `ghostel-buffer-name-function'."
  (when (and rexel--block-name rexel--conn)
    ;; An error would end the view being applied or the output being read.
    (let ((name (with-demoted-errors "rexel: rexel-buffer-name-function: %S"
                  (funcall rexel-buffer-name-function rexel--block-name))))
      (and (stringp name) (not (string-empty-p name)) name))))

(defun rexel--stale-block-buffer (bid)
  "Return a block buffer for BID whose stream ended, on any connection."
  (seq-find (lambda (buf)
              (and (equal (buffer-local-value 'rexel--block-id buf) bid)
                   (eq (buffer-local-value 'rexel--data-state buf) 'closed)))
            (buffer-list)))

(defun rexel--ensure-block-buffer (conn sid bid)
  "Return the buffer for block BID of session SID on CONN, creating it.
A buffer whose stream ended earlier is reset and streamed again.  A new
buffer is named after the end of BID until a view names its tab."
  (let ((buf (gethash bid (rexel--conn-blocks conn))))
    (unless (buffer-live-p buf)
      (setq buf (rexel--stale-block-buffer bid)))
    (if (and buf (not (eq (buffer-local-value 'rexel--data-state buf) 'closed)))
        buf
      (rexel--attach-block-buffer
       conn sid bid
       (or buf (rexel--buffer-name conn sid (substring bid -6)))))))

(defun rexel--attach-block-buffer (conn sid bid buffer-or-name)
  "Make a terminal for block BID of session SID on CONN, return its buffer.
BUFFER-OR-NAME is as for `ghostel-make-terminal'."
  (with-current-buffer (ghostel-make-terminal buffer-or-name
                                              :size '(80 . 24)
                                              :send #'rexel--pty-out
                                              :resize #'rexel--resize
                                              :send-files #'rexel--send-files)
    (puthash bid (current-buffer) (rexel--conn-blocks conn))
    ;; A block streamed again on its connection keeps its typed bytes
    ;; and the requests it has in flight.
    (unless (eq rexel--conn conn)
      (rexel--forwards-close (rexel--buffer-forwards (current-buffer)))
      (setq rexel--out-pending nil
            rexel--out-inflight nil
            rexel--size-inflight nil
            rexel--theme-inflight nil
            rexel--ports 'unknown
            rexel--forward-remembered nil))
    (setq rexel--conn conn
          rexel--session-id sid
          rexel--block-id bid
          rexel--shell-pid nil
          rexel--shell-program nil
          rexel--data-state nil
          rexel--requested-size nil
          rexel--size-take nil
          rexel--close-on-kill 'unasked)
    (setq-local ghostel-annotation-function #'rexel--annotation
                ghostel-buffer-name-function #'rexel--name-buffer)
    ;; A directory the shell reports itself is put under the prefix
    ;; `default-directory' has.
    (when-let* ((prefix (rexel--conn-prefix conn))
                ((not (string-prefix-p prefix default-directory))))
      (setq default-directory (concat prefix "/")))
    (add-hook 'window-buffer-change-functions #'rexel--window-shown nil t)
    (add-hook 'window-selection-change-functions #'rexel--window-selected nil t)
    (add-function :after after-focus-change-function #'rexel--focus-changed)
    (add-hook 'kill-buffer-query-functions #'rexel--kill-buffer-query nil t)
    (add-hook 'kill-buffer-hook #'rexel--block-buffer-killed nil t)
    (rexel--open-data-connection conn (current-buffer))
    (unless (rexel--conn-host conn)
      (rexel--fetch-password-pid conn sid bid (current-buffer)))
    (rexel--forward-setup)
    ;; An error in the mode's hook would end the view being applied.
    (with-demoted-errors "rexel: rexel-block-mode-hook: %S"
      (rexel-block-mode 1))
    (current-buffer)))

(defun rexel--fetch-password-pid (conn sid bid buf)
  "Have ghostel detect password prompts in BUF on the tty of block BID.
BID is a block of session SID on CONN.  Its tty is that of the process
the terminal started, which is on this machine when the server sees
Emacs itself at the other end of CONN, not a relay."
  (rexel--request
   conn "server.whoami" nil
   (lambda (result _err)
     (when (eql (alist-get 'pid (alist-get 'principal result)) (emacs-pid))
       (rexel--request
        conn "com.superlogical.terminal.process"
        `((session_id . ,sid) (block_id . ,bid))
        (lambda (result _err)
          (when-let* (((buffer-live-p buf))
                      (pid (alist-get 'pid (alist-get 'child result))))
            (with-current-buffer buf
              (ghostel-set-password-pid pid)))))))))

(defun rexel--discard-buffer (buf)
  "Kill the block buffer BUF, if live, and leave its block to the server."
  (when (buffer-live-p buf)
    (let ((rexel--keep-blocks t))
      (kill-buffer buf))))

(defun rexel--closable-p ()
  "Return non-nil when killing this buffer may close its block.
The server refuses to while the session is being reattached."
  (and (not rexel--keep-blocks) rexel--block-id (rexel--ready-p rexel--conn)
       (not (member rexel--session-id (rexel--conn-attaching rexel--conn)))))

(defun rexel--kill-buffer-query ()
  "Decide whether killing this buffer closes its block.
`rexel-kill-buffer-action' says what is asked.  Return nil to keep the
buffer, as `kill-buffer-query-functions' expects."
  (let* ((closable (rexel--closable-p))
         (action rexel-kill-buffer-action)
         (keep-buffer
          (and closable (eq action 'close) (ghostel-command-running-p)
               (not (yes-or-no-p (format "Rex block %s runs a command; close it? "
                                         (buffer-name)))))))
    (setq rexel--close-on-kill
          (cond ((or keep-buffer (not closable)) 'unasked)
                ((eq action 'ask)
                 (y-or-n-p (format "Close Rex block %s on the server too? "
                                   (buffer-name))))
                (t (eq action 'close))))
    (when (and (listp rexel--kill-declined)
               (or keep-buffer (and (eq action 'ask) (not rexel--close-on-kill))))
      (push rexel--session-id rexel--kill-declined))
    (not keep-buffer)))

(defvar rexel--undo-conn nil
  "The connection of the last close `rexel-undo-close' can undo.")

(defun rexel--close-block (conn sid bid)
  "Close block BID of session SID on CONN, ending its program.
Until the answer no view makes a buffer for the block, and after it none
older than the close does.  With `rexel-undoable-close' the server keeps
the block for `rexel-undo-close'."
  (push bid (rexel--conn-closing conn))
  (when rexel-undoable-close
    (push (cons bid sid) (rexel--conn-held conn))
    (setq rexel--undo-conn conn))
  (cl-flet ((answered (result err)
              (setf (rexel--conn-closing conn)
                    (delete bid (rexel--conn-closing conn)))
              (when err
                (setf (rexel--conn-held conn)
                      (assoc-delete-all bid (rexel--conn-held conn)))
                (message "rexel: block.close: %s" err))
              (when-let* ((revision (alist-get 'revision result))
                          ((assoc sid (rexel--conn-sessions conn))))
                (cl-callf (lambda (applied) (max revision (or applied 0)))
                    (alist-get sid (rexel--conn-revisions conn)
                               nil nil #'equal)))))
    (condition-case err
        (rexel--request
         conn "block.close" `((session_id . ,sid) (block_id . ,bid)
                              ,@(when rexel-undoable-close '((undoable . t))))
         (lambda (result err)
           (answered result (and err (rexel--error-string err)))))
      (error (answered nil (error-message-string err))))))

(defun rexel--block-buffer-killed ()
  "Close the connections of the block buffer being killed.
Close its block too if `rexel--kill-buffer-query' decided so; a kill that
ran no query follows `rexel-kill-buffer-action', `ask' keeping the block."
  (when (if (eq rexel--close-on-kill 'unasked)
            (eq rexel-kill-buffer-action 'close)
          rexel--close-on-kill)
    (cond ((rexel--closable-p)
           (rexel--close-block rexel--conn rexel--session-id rexel--block-id))
          ((and rexel--conn (not rexel--keep-blocks))
           (message "rexel: %s: not connected, its block keeps running"
                    (buffer-name)))))
  (when rexel--conn
    (remhash rexel--block-id (rexel--conn-blocks rexel--conn)))
  (rexel--upload-fail (current-buffer) "buffer killed")
  (rexel--fail-downloads (current-buffer) "buffer killed")
  (rexel--forwards-close (rexel--buffer-forwards (current-buffer)))
  (rexel--close-stream))

(defun rexel--window-selected (window)
  "Focus the block on the server when WINDOW showing it is selected.
This also makes the block's tab the active one in other Rex clients.
With the keyboard focus, or when Emacs cannot tell as on a terminal that
does not report it, take the block and size it too."
  (when (and (eq window (selected-window)) (rexel--ready-p rexel--conn))
    (rexel--request rexel--conn "session.focus_block"
                    `((session_id . ,rexel--session-id)
                      (block_id . ,rexel--block-id))
                    #'ignore)
    (when (ghostel-buffer-focused-p (current-buffer))
      (rexel--sync-size window))))

(defvar rexel--focus-timer nil
  "The timer of `rexel--focus-changed', while it waits to run.")

(defun rexel--focus-changed ()
  "Take the focused frames' selected blocks once the focus has settled.
This runs as `after-focus-change-function', also while Emacs reads a key."
  (unless rexel--focus-timer
    (setq rexel--focus-timer (run-at-time 0 nil #'rexel--take-focused))))

(defun rexel--take-focused ()
  "Take and size the block in the selected window of each frame with focus.
A frame whose focus Emacs cannot tell reports no focus change."
  (setq rexel--focus-timer nil)
  (dolist (frame (frame-list))
    (when (eq (frame-focus-state frame) t)
      (let ((window (frame-selected-window frame)))
        (with-current-buffer (window-buffer window)
          (when rexel--block-id
            (rexel--sync-size window)))))))

(defun rexel--pty-out (data)
  "Type DATA, bytes from ghostel's key encoder, into this block.
The server runs block methods concurrently, so writes are sent one
at a time and bytes typed meanwhile are coalesced into the next."
  (if (null rexel--conn)
      (message "rexel: not connected; use M-x rexel-attach")
    (setq rexel--out-pending (concat rexel--out-pending data))
    (rexel--flush-out (current-buffer))))

(defun rexel--flush-out (buf)
  "Send BUF's pending typed bytes unless a write is in flight."
  (with-current-buffer buf
    (when (and (rexel--ready-p rexel--conn)
               (not (eq rexel--out-inflight rexel--conn))
               (not (member rexel--session-id (rexel--conn-attaching rexel--conn)))
               (not (assoc rexel--block-id (rexel--conn-moving rexel--conn)))
               (> (length rexel--out-pending) 0))
      (let ((data rexel--out-pending)
            (conn rexel--conn))
        (setq rexel--out-pending nil
              rexel--out-inflight conn)
        (condition-case err
            (rexel--request
             conn "com.superlogical.terminal.write"
             `((session_id . ,rexel--session-id)
               (block_id . ,rexel--block-id)
               (args . ((data . ,(decode-coding-string data 'utf-8-unix)))))
             (lambda (_result err)
               (when err
                 (message "rexel: terminal.write: %s" (rexel--error-string err)))
               (when (buffer-live-p buf)
                 (with-current-buffer buf
                   (setq rexel--out-inflight nil)
                   (rexel--flush-out buf)))))
          (error
           (setq rexel--out-inflight nil)
           (message "rexel: dropped %d typed bytes: %s"
                    (length data) (error-message-string err))))))))

(defun rexel--on-block-event (conn payload)
  "Handle the block event PAYLOAD of a session on CONN.
A terminal's `process_changed' event names its foreground process, its
`ports_changed' event lists the ports its programs listen on and its
`program_status_removed' event the status records the server dropped.  A
tunnel's `connection_requested' event names a connection it accepted."
  (let ((bid (alist-get 'block_id payload))
        (name (alist-get 'name payload))
        (event (alist-get 'payload payload)))
    (pcase (alist-get 'creator_name payload)
      ((pred (equal rexel--terminal-creator))
       (when-let* ((buf (gethash bid (rexel--conn-blocks conn)))
                   ((buffer-live-p buf)))
         (with-current-buffer buf
           (pcase name
             ("process_changed" (rexel--on-process-changed conn event))
             ("ports_changed" (rexel--ports-update event))
             ("program_status_removed" (rexel--on-status-removed event))))))
      ((pred (equal rexel--tunnel-creator))
       (when (equal name "connection_requested")
         (rexel--forward-requested conn bid event))))))

(defun rexel--on-process-changed (conn event)
  "Follow EVENT, which names the foreground process of this buffer's block.
The block is one of CONN.  The event stands in for ghostel's PTY probe:
a foreground other than the shell means a command is running, and the
shell's cwd becomes `default-directory': as it is on this machine's
server, and below the TRAMP prefix of another server that has one."
  (let* ((fg (alist-get 'foreground event))
         (shell (rexel--shell-process fg (alist-get 'ancestors event))))
    ;; Rex leaves out the ancestors when there are too many or one
    ;; exited, so FG without them counts as the shell only if none is
    ;; known yet or it has the known shell's pid.
    (when (and shell (or (not (eq shell fg)) (null rexel--shell-pid)
                         (eql (alist-get 'pid fg) rexel--shell-pid)))
      (rexel--note-shell shell))
    ;; The cwd is a path on the server's machine.
    (when-let* ((cwd (alist-get 'cwd shell)))
      (if (null (rexel--conn-host conn))
          (ghostel-set-directory cwd)
        (when-let* ((prefix (rexel--conn-prefix conn)))
          (ghostel-set-directory (concat prefix cwd)))))
    ;; OSC 133 marks from the shell are exact and take over once seen.
    (unless (let ((prompt (ghostel-last-prompt)))
              (and prompt (not (eq prompt rexel--stale-prompt))))
      (ghostel-set-command-running
       (and fg rexel--shell-pid
            (not (eql (alist-get 'pid fg) rexel--shell-pid)))))))

(defun rexel--note-shell (shell)
  "Remember SHELL, this block's shell process as Rex reports it.
A shell that became another program, as after `exec', may send no OSC 133
marks, so those seen so far stop counting.  Rex names a process by its
path and argv0; an `exec' that keeps both goes unnoticed."
  (let ((pid (alist-get 'pid shell))
        (program (list (alist-get 'path shell) (alist-get 'argv0 shell))))
    (when (and (eql pid rexel--shell-pid)
               (not (equal program rexel--shell-program)))
      (setq rexel--stale-prompt (ghostel-last-prompt)))
    (setq rexel--shell-pid pid
          rexel--shell-program program)))

(defun rexel--shell-process (fg ancestors)
  "Return the shell among the foreground process FG and its ANCESTORS.
ANCESTORS run from FG's parent to the terminal's program.  The shell is the
process below the `login' wrapper, or FG when only the wrapper is above it.
Return nil while the wrapper itself is in the foreground; before it execs
`login' the wrapper is still called `rex'."
  (let ((chain (append ancestors nil)))
    (when (equal (alist-get 'name (car (last chain))) "login")
      (setq chain (butlast chain)))
    (cond (chain (car (last chain)))
          ((not (member (alist-get 'name fg) '("login" "rex"))) fg))))


;;; Data connection

(defvar-local rexel--hello-refused nil
  "Non-nil when the server refused a HELLO since the last WELCOME.")

(defun rexel--open-data-connection (conn buf)
  "Stream the terminal of BUF's block from CONN into its ghostel terminal."
  (let ((sid (buffer-local-value 'rexel--session-id buf))
        (bid (buffer-local-value 'rexel--block-id buf)))
    (rexel--request
     conn "data.connect"
     `((session_id . ,sid) (block_id . ,bid)
       (data_ref_id . "terminal") (subprotocol . "rex.data.terminal.v1"))
     (lambda (result err)
       (cond
        (err
         (rexel--data-failed buf (format "data.connect: %s"
                                         (rexel--error-string err))))
        ((buffer-live-p buf)
         (with-current-buffer buf
           (setq rexel--data-state 'welcome
                 rexel--stream (rexel--make-stream))
           (condition-case err
               (rexel--open-stream (rexel--hello (alist-get 'ticket result)))
             (error (rexel--data-failed buf (error-message-string err)))))))))))

(defun rexel--hello (ticket)
  "Return the HELLO message opening a data connection with TICKET."
  (concat "\x01" (base64-decode-string ticket t)))

(defun rexel--open-data-ws (protocol hello on-message on-close &optional conn)
  "Open a data connection speaking PROTOCOL and send HELLO.
It goes to the server of CONN, by default that of this block.
ON-MESSAGE receives (WS RAW-PAYLOAD) and ON-CLOSE receives the WS.
Return the WebSocket."
  (rexel--ws-open (rexel--conn-endpoint (or conn rexel--conn)) "/api/data" protocol
                  (lambda (ws)
                  (cl-labels
                      ((send-hello ()
                         (when (rexel--ws-openp ws)
                           (unless (rexel--ws-send-binary ws hello)
                             (run-at-time 0.01 nil #'send-hello)))))
                    (send-hello)))
                  on-message on-close))

(defun rexel--handshake (bytes)
  "Classify the data handshake answer BYTES.
Return `welcome' for a WELCOME, a REJECT's reason code, or nil."
  (cond ((and (>= (length bytes) 32) (= (aref bytes 0) #x81)) 'welcome)
        ((and (>= (length bytes) 2) (= (aref bytes 0) #x82)) (aref bytes 1))))

(defun rexel--native-cancel-welcome-timer (stream)
  "Cancel STREAM's fed-socket welcome timeout."
  (when-let* ((timer (rexel--stream-native-welcome-timer stream)))
    (cancel-timer timer)
    (setf (rexel--stream-native-welcome-timer stream) nil)))

(defun rexel--native-pre-welcome-failed (buf stream reason)
  "Handle a native STREAM failure in BUF before its WELCOME.
Resume failures restart the block afresh.  A fresh stream gets one ticket
retry; the existing `rexel--hello-refused' guard stops a repeated failure.
REASON is reported when retry is unavailable."
  (when (and stream (buffer-live-p buf)
             (eq stream (buffer-local-value 'rexel--stream buf)))
    (with-current-buffer buf
      (cond
       ((rexel--stream-resume stream)
        (rexel--restart-stream buf reason))
       (rexel--hello-refused
        (rexel--data-failed buf reason))
       (t
        (setq rexel--hello-refused t)
        (rexel--restart-stream buf reason))))))

(defun rexel--native-open-failed (buf stream reason)
  "Report a native-open failure of STREAM in BUF.
If this was a RESUME, request a fresh snapshot instead.  A fresh-stream
failure before WELCOME gets one new ticket."
  (rexel--native-pre-welcome-failed
   buf stream (format "native stream unavailable: %s" reason)))

(defun rexel--native-on-message (bytes)
  "Handle native pre-live BYTES in the current terminal buffer.
Return MARKER or (MARKER . TAIL) for the native terminal parser."
  (pcase rexel--data-state
    ('welcome (rexel--native-on-welcome bytes))
    ('snapshot (rexel--on-snapshot-bytes bytes))
    ('live (rexel--stream-marker rexel--stream))))

(defun rexel--native-on-welcome (bytes)
  "Handle native WELCOME BYTES and return the live marker result."
  (pcase (rexel--handshake bytes)
    ('welcome
     (let ((s rexel--stream))
       (setq rexel--hello-refused nil)
       (setf (rexel--stream-token s) (substring bytes 1 17))
       (rexel--native-cancel-welcome-timer s)
       (if-let* ((state (rexel--stream-resume s)))
           (progn
             (setq rexel--data-state state)
             (if (eq state 'live)
                 (progn
                   (rexel--fetch-status 'prune)
                   (rexel--sync-theme)
                   (rexel--sync-size)
                   (cons (rexel--stream-marker s) (substring bytes 32)))
               (rexel--on-snapshot-bytes (substring bytes 32))))
         (setf (rexel--stream-marker s)
               (format "\e_rex1;%d;"
                       (bindat-unpack (bindat-type uintr 64) bytes 24)))
         (setq rexel--data-state 'snapshot)
         (rexel--on-snapshot-bytes (substring bytes 32)))))
    ((and (pred integerp) reason)
     (let ((message (format "data connection rejected, reason %d" reason)))
       (cond
        ((rexel--stream-resume rexel--stream)
         (rexel--restart-stream (current-buffer) (format "resume refused, reason %d" reason)))
        (rexel--hello-refused (rexel--data-failed (current-buffer) message))
        (t
         (setq rexel--hello-refused t)
         (rexel--restart-stream (current-buffer) message))))
     nil)
    (_
     (rexel--data-failed (current-buffer) "malformed data handshake")
     nil)))

(defun rexel--native-on-close (applied reason)
  "Handle native close of the current buffer's terminal stream.
APPLIED is the verified native byte offset, or nil when none can be
verified.  REASON is nil for normal EOF and a string for other closure."
  (let ((stream rexel--stream)
        (buf (current-buffer)))
    (rexel--native-cancel-welcome-timer stream)
    (setf (rexel--stream-native stream) nil
          (rexel--stream-native-process stream) nil
          (rexel--stream-native-token stream) nil)
    (when (natnump applied)
      (cl-incf (rexel--stream-received stream) applied))
    (cond
     ((memq rexel--data-state '(snapshot live))
      (if (natnump applied)
          (rexel--resume-stream)
        (rexel--restart-stream buf (or reason "native stream offset unavailable"))))
     ((rexel--stream-resume stream)
      (rexel--restart-stream buf (or reason "stream closed during resume")))
     (t (rexel--native-pre-welcome-failed
         buf stream (or reason "stream closed before welcome"))))))

(defun rexel--stream-callback (buffer stream token function &optional ack)
  "Return FUNCTION bound to STREAM under TOKEN in BUFFER.
ACK is `message' or `control' for a caller-acknowledged terminal
callback.  Message callbacks pass a marker and tail after bootstrap
output, or nil for ordinary output; control callbacks always pass nil.
No callback is acknowledged after its stream or token stops being live."
  (lambda (term &rest args)
    (let (result live)
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (when (and (eq stream rexel--stream)
                     (eq token (rexel--stream-native-token stream))
                     (not (eq rexel--data-state 'closed)))
            (setq live t
                  result (apply function args)))))
      (when (and live ack (buffer-live-p buffer))
        (with-current-buffer buffer
          (when (and (eq stream rexel--stream)
                     (eq token (rexel--stream-native-token stream))
                     (not (eq rexel--data-state 'closed)))
            (pcase ack
              ('control
               (ghostel-terminal-ack term nil))
              ('message
               (cond
                ((and (consp result) (stringp (car result)))
                 (ghostel-terminal-ack term (car result) (cdr result)))
                ((stringp result)
                 (ghostel-terminal-ack term result))
                (t
                 (ghostel-terminal-ack term nil))))
              (_ nil))))))))

(defun rexel--open-stream (hello)
  "Connect this buffer's generic Ghostel terminal stream and send HELLO."
  (rexel--ensure-native-module t)
  (let* ((buf (current-buffer))
         (stream rexel--stream)
         (endpoint (rexel--conn-endpoint rexel--conn)))
    (if (and (rexel--ssh-endpoint-p endpoint)
             (not (rexel--ssh-local-socket endpoint)))
        (rexel--ssh-open
         endpoint
         (lambda (failure)
           (when (and (buffer-live-p buf)
                      (eq stream (buffer-local-value 'rexel--stream buf)))
             (with-current-buffer buf
               (if (and failure
                        (or (not rexel--conn)
                            (equal endpoint (rexel--conn-endpoint rexel--conn))))
                   (rexel--native-open-failed buf stream failure)
                 (rexel--open-stream hello))))))
      (let* ((token (cons nil nil))
             (ghostel-endpoint (rexel--ghostel-endpoint endpoint))
             (process (and (eq (car ghostel-endpoint) :emacs-stream)
                           (cadr ghostel-endpoint)))
             (args (append
                    (list :endpoint ghostel-endpoint
                          :path (rexel--ws-path
                                 (rexel--ws-url endpoint "/api/data"))
                          :protocol "rex.data.terminal.v1"
                          :hello hello)
                    (when (and (eq (car ghostel-endpoint) :emacs-stream)
                               (rexel--network-endpoint-p endpoint))
                      (list :host (rexel--ws-network-host endpoint)))
                    (list
                     :on-message
                     (rexel--stream-callback
                      buf stream token #'rexel--native-on-message 'message)
                     :on-control
                     (rexel--stream-callback
                      buf stream token #'rexel--handle-message 'control)
                     :on-close
                     (rexel--stream-callback
                      buf stream token #'rexel--native-on-close nil)))))
        (setf (rexel--stream-native-token stream) token)
        (condition-case err
            (let ((handle (apply #'ghostel-open-terminal args)))
              (cond
               ((not (and (eq stream rexel--stream)
                          (eq token (rexel--stream-native-token stream))))
                (when handle (ghostel-terminal-close handle)))
               ((not (integerp handle))
                (error "Native terminal stream did not open"))
               (t
                (setf (rexel--stream-native stream) handle)
                (setf (rexel--stream-native-process stream) process)
                (when process
                  (setf (rexel--stream-native-welcome-timer stream)
                        (run-at-time rexel--connect-timeout nil
                                     #'rexel--native-welcome-timeout buf stream process))))))
          (error
           (rexel--native-cancel-welcome-timer stream)
           (setf (rexel--stream-native stream) nil
                 (rexel--stream-native-process stream) nil
                 (rexel--stream-native-token stream) nil)
           (rexel--ssh-stale process)
           (when (and process (process-live-p process))
             (ignore-errors (delete-process process)))
           (rexel--native-open-failed buf stream (error-message-string err))))))))

(defun rexel--native-welcome-timeout (buf stream process)
  "Close the pending native STREAM in BUF if PROCESS has not welcomed it."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when (and (eq stream rexel--stream) (eq rexel--data-state 'welcome))
        (if (processp process)
            (when (process-live-p process)
              (accept-process-output process 0.05 nil 1))
          (accept-process-output nil 0.05))
        (when (and (eq stream rexel--stream) (eq rexel--data-state 'welcome))
          (when (processp process)
            (rexel--ssh-stale process))
          (rexel--native-pre-welcome-failed
           buf stream "native stream welcome timed out"))))))

(defun rexel--resume-stream ()
  "Reopen this buffer's dropped data connection and continue its stream.
The server continues from the first byte not yet received."
  (setf (rexel--stream-resume rexel--stream) rexel--data-state)
  (setq rexel--data-state 'welcome)
  (rexel--send-resume))

(defun rexel--send-resume ()
  "Send this buffer's RESUME using the token and committed offset."
  (condition-case err
      (rexel--open-stream
       (concat "\x02" (rexel--stream-token rexel--stream)
               (bindat-pack (bindat-type uintr 64) (rexel--stream-received rexel--stream))))
    (error (rexel--native-open-failed (current-buffer) rexel--stream
                                     (error-message-string err)))))

(defun rexel--close-stream ()
  "Forget and close this buffer's native terminal stream."
  (setq rexel--data-state 'closed)
  (when-let* ((stream rexel--stream))
    (setq rexel--stream nil)
    (rexel--native-cancel-welcome-timer stream)
    (setf (rexel--stream-native-token stream) nil)
    (when-let* ((native (rexel--stream-native stream)))
      (setf (rexel--stream-native stream) nil)
      (ignore-errors (ghostel-terminal-close native)))))

(defun rexel--data-failed (buf reason)
  "Close BUF's stream and report REASON."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (rexel--close-stream)
      (message "rexel: %s: %s" (buffer-name) reason))))

(defun rexel--end-stream (buf reason)
  "End BUF's stream, noting REASON in the terminal."
  (when (and (buffer-live-p buf)
             (not (eq (buffer-local-value 'rexel--data-state buf) 'closed)))
    (with-current-buffer buf
      (rexel--close-stream)
      (ghostel-write-output (format "\r\n[rexel: %s]\r\n" reason)))))

(defun rexel--restart-stream (buf reason)
  "End BUF's stream for REASON and have its block streamed afresh.
While the control connection is up and the block still exists, the next
view refresh streams the block into BUF again."
  (with-current-buffer buf
    (rexel--end-stream buf reason)
    (when (and (rexel--ready-p rexel--conn)
               (eq (gethash rexel--block-id (rexel--conn-blocks rexel--conn)) buf))
      (remhash rexel--block-id (rexel--conn-blocks rexel--conn))
      (rexel--schedule-view-refresh rexel--conn rexel--session-id))))

(defconst rexel--max-record-bytes (ash 1 28)
  "Snapshot records claiming more bytes than this end the stream.")

(defun rexel--snapshot-walk (bytes pos)
  "Walk the snapshot records in BYTES from the record header at POS.
A header is 10 bytes: a u16 tag and a u32 payload length, then a CRC.
Return (t END) when the FINISH record ends at END.
Otherwise return (nil END NEED): END is the start of the first
incomplete record and NEED the bytes from END that complete it,
or its header if that is cut off.
Signal an error on a record longer than `rexel--max-record-bytes'."
  (let ((len (length bytes)))
    (catch 'done
      (while t
        (when (> (+ pos 10) len)
          (throw 'done (list nil pos 10)))
        (let* ((payload-len (logior (aref bytes (+ pos 2))
                                    (ash (aref bytes (+ pos 3)) 8)
                                    (ash (aref bytes (+ pos 4)) 16)
                                    (ash (aref bytes (+ pos 5)) 24)))
               (next (+ pos 10 payload-len)))
          (when (> payload-len rexel--max-record-bytes)
            (error "Snapshot record of %d bytes" payload-len))
          (when (> next len)
            (throw 'done (list nil pos (- next pos))))
          (when (= 6 (logior (aref bytes pos) (ash (aref bytes (1+ pos)) 8)))
            (throw 'done (list t next)))
          (setq pos next))))))

(defun rexel--on-snapshot-bytes (bytes)
  "Collect snapshot BYTES and restore the terminal once complete.
Return (MARKER . REST), where REST is every byte after FINISH."
  (let ((s rexel--stream))
    (cl-incf (rexel--stream-received s) (length bytes))
    (push bytes (rexel--stream-tail s))
    (when (>= (apply #'+ (mapcar #'length (rexel--stream-tail s)))
              (rexel--stream-need s))
      (let* ((data (apply #'concat (nreverse (rexel--stream-tail s))))
             (first (null (rexel--stream-snapshot s)))
             (walk (if (and first (not (string-prefix-p "GHOSTSNP" data)))
                       "stream is not a terminal snapshot"
                     (condition-case err
                         (rexel--snapshot-walk data (if first 10 0))
                       (error (error-message-string err))))))
        (if (stringp walk)
            (rexel--end-stream (current-buffer) walk)
          (let ((finished (nth 0 walk))
                (end (nth 1 walk))
                (need (nth 2 walk)))
            (when (> end 0)
              (push (substring data 0 end) (rexel--stream-snapshot s)))
            (setf (rexel--stream-tail s) (list (substring data end))
                  (rexel--stream-need s) need)
            (when finished
              (let* ((snapshot (apply #'concat
                                      (nreverse (rexel--stream-snapshot s))))
                     (rest (car (rexel--stream-tail s))))
                (cl-decf (rexel--stream-received s) (length rest))
                (setf (rexel--stream-snapshot s) nil
                      (rexel--stream-tail s) nil)
                (condition-case err
                    (ghostel-restore-snapshot snapshot)
                  (error
                   (rexel--end-stream
                    (current-buffer)
                    (format "bad snapshot: %s" (error-message-string err))))
                  (:success
                   (setq rexel--data-state 'live)
                   (rexel--sync-theme)
                   (rexel--sync-size)
                   (rexel--fetch-status)
                   (cons (rexel--stream-marker s) rest)))))))))))

(defun rexel--handle-message (json)
  "Apply the stream control message JSON."
  (let ((msg (rexel--parse-json (decode-coding-string json 'utf-8))))
    (pcase (alist-get 'type msg)
      ("resize"
       (let ((cols (alist-get 'cols msg))
             (rows (alist-get 'rows msg)))
         (when (and (natnump cols) (natnump rows) (> cols 0) (> rows 0))
           (ghostel-set-size (cons cols rows))
           (force-mode-line-update))))
      ("child_exited"
       (message "rexel: %s: program exited with status %s"
                (buffer-name) (alist-get 'exit_code msg))))))


;;; Sizing

(defvar rexel--shown-in-minibuffer nil
  "The (WINDOW . BUFFER) of blocks to take once the minibuffer exits.")

(defun rexel--in-minibuffer-p ()
  "Return non-nil while the selected window is an active minibuffer."
  (and (active-minibuffer-window)
       (eq (selected-window) (active-minibuffer-window))))

(defun rexel--resize (size)
  "Ask the server to give this block SIZE, if that changes anything.
SIZE is (COLS . ROWS), fitting the windows that show the block.  With
`rexel--size-take', also take ownership of the block from other
clients.  A new size takes it too while the block has the focus, as for
`ghostel-buffer-focused-p'.  The terminal resizes when the server
echoes the size."
  (when (and (rexel--ready-p rexel--conn) (eq rexel--data-state 'live)
             (or rexel--size-take (not (equal size rexel--requested-size))))
    (setq rexel--requested-size size
          rexel--size-take (or rexel--size-take
                               (ghostel-buffer-focused-p (current-buffer))))
    (rexel--send-size (current-buffer))))

(defun rexel--sync-size (&optional window)
  "Take this block and size it to the windows showing it, if any.
From a minibuffer a window may only preview the block, so that waits for
the minibuffer to exit and for WINDOW, by default any window showing the
block now, to show it still.  ghostel asks for no size in copy mode, so
there the block is taken and sized when the mode is left."
  (if (rexel--in-minibuffer-p)
      (progn
        (dolist (w (if window (list window) (get-buffer-window-list nil nil t)))
          (cl-pushnew (cons w (current-buffer)) rexel--shown-in-minibuffer
                      :test #'equal))
        (add-hook 'minibuffer-exit-hook #'rexel--minibuffer-exited))
    (when-let* ((shown (get-buffer-window (current-buffer) t)))
      (setq rexel--size-take t)
      (ghostel-fit-window shown))))

(defun rexel--window-shown (window)
  "Take the block and sync its size after WINDOW started showing it."
  (with-current-buffer (window-buffer window)
    (rexel--sync-size window)))

(defun rexel--minibuffer-exited ()
  "Sync the blocks of `rexel--shown-in-minibuffer' once the command is done."
  (remove-hook 'minibuffer-exit-hook #'rexel--minibuffer-exited)
  (run-at-time 0 nil #'rexel--sync-shown))

(defun rexel--sync-shown ()
  "Take and size the blocks of `rexel--shown-in-minibuffer' still shown there."
  (if (rexel--in-minibuffer-p)
      (add-hook 'minibuffer-exit-hook #'rexel--minibuffer-exited)
    (let ((buffers nil))
      (pcase-dolist (`(,window . ,buffer)
                     (prog1 rexel--shown-in-minibuffer
                       (setq rexel--shown-in-minibuffer nil)))
        (when (and (window-live-p window) (eq (window-buffer window) buffer))
          (cl-pushnew buffer buffers)))
      (dolist (buffer buffers)
        (with-current-buffer buffer
          (rexel--sync-size))))))

(defun rexel--send-size (buf)
  "Send BUF's requested size, taking the block first if asked to.
Resizes run concurrently on the server, so one is sent at a time and
the latest requested size follows when it completes.  The size applies
once this client owns the block, when the server reports it in the stream."
  (with-current-buffer buf
    (unless (or (eq rexel--size-inflight rexel--conn)
                (member rexel--session-id (rexel--conn-attaching rexel--conn))
                (assoc rexel--block-id (rexel--conn-moving rexel--conn)))
      (let* ((conn rexel--conn)
             (sid rexel--session-id)
             (bid rexel--block-id)
             (size rexel--requested-size)
             (take rexel--size-take)
             (done (lambda (_result err)
                     (when err
                       (message "rexel: resize: %s" (rexel--error-string err)))
                     (when (buffer-live-p buf)
                       (with-current-buffer buf
                         (setq rexel--size-inflight nil)
                         (when (and rexel--requested-size
                                    (or rexel--size-take
                                        (not (equal size rexel--requested-size))))
                           (rexel--send-size buf))))))
             (resize (lambda ()
                       (when (buffer-live-p buf)
                         (setq size (buffer-local-value 'rexel--requested-size buf)))
                       (if size
                           (rexel--request
                            conn "com.superlogical.terminal.resize"
                            `((session_id . ,sid) (block_id . ,bid)
                              (args . ((columns . ,(car size))
                                       (rows . ,(cdr size)))))
                            done)
                         (funcall done nil nil)))))
        (setq rexel--size-take nil
              rexel--size-inflight conn)
        (condition-case err
            (if (not take)
                (funcall resize)
              (rexel--request
               conn "session.own_block"
               `((session_id . ,sid) (block_ids . ,(vector bid)) (mode . "take"))
               (lambda (result err)
                 (if err
                     (funcall done result err)
                   (funcall resize)))))
          (error
           (setq rexel--size-inflight nil)
           (signal (car err) (cdr err))))))))


;;; Owner

(defun rexel--size-tag-take (event)
  "Take the block whose mode line the mouse EVENT clicked, and size it."
  (interactive "e")
  (rexel--window-shown (posn-window (event-start event))))

(defvar rexel--size-tag-map
  (let ((map (make-sparse-keymap)))
    (define-key map [mode-line mouse-1] #'rexel--size-tag-take)
    map)
  "Keymap of the mode line tag of a block that another client sizes.")

(defun rexel--size-tag ()
  "Return the mode line tag of a block that another client sizes, else nil.
It names the size that client gave the terminal."
  (when-let* (((eq rexel--data-state 'live))
              (rexel--owner)
              (id (rexel--conn-client-id rexel--conn))
              ((stringp id))
              ((not (equal rexel--owner id)))
              (size (ghostel-terminal-size)))
    (concat (propertize (format "[Sized by another client %dx%d]"
                                (car size) (cdr size))
                        'face 'warning
                        'help-echo "mouse-1: Take the block and size it to its windows here"
                        'mouse-face 'mode-line-highlight
                        'local-map rexel--size-tag-map)
            " ")))

(add-to-list 'mode-line-misc-info '(rexel-block-mode (:eval (rexel--size-tag))))


;;; Colors

(defun rexel--theme ()
  "Return the colors of ghostel's faces as arguments for `set_theme'."
  (let-alist (ghostel-theme-colors)
    `((foreground . ,.foreground)
      (background . ,.background)
      (scheme . ,(symbol-name .scheme))
      ,@(when .cursor
          `((cursor . ,.cursor)))
      ,@(when (> (length .palette) 0)
          `((palette
             . ,(vconcat
                 (seq-map-indexed (lambda (color i) (format "%d=%s" i color))
                                  .palette))))))))

(defun rexel--sync-theme ()
  "Send this block's colors to the server.
They apply while this client owns the block, and the server answers the
color queries of the block's programs with them.  One request is sent at
a time; colors that changed meanwhile follow when it completes."
  (when (and (rexel--ready-p rexel--conn)
             (eq rexel--data-state 'live)
             (not (eq rexel--theme-inflight rexel--conn))
             (not (member rexel--session-id (rexel--conn-attaching rexel--conn))))
    (let ((theme (rexel--theme))
          (conn rexel--conn)
          (buf (current-buffer)))
      (setq rexel--theme-inflight conn)
      (condition-case err
          (rexel--request
           conn "com.superlogical.terminal.set_theme"
           `((session_id . ,rexel--session-id) (block_id . ,rexel--block-id)
             (args . ,theme))
           (lambda (_result err)
             (when (buffer-live-p buf)
               (with-current-buffer buf
                 (when (eq rexel--theme-inflight conn)
                   (setq rexel--theme-inflight nil)
                   (cond
                    (err (message "rexel: set_theme: %s"
                                  (rexel--error-string err)))
                    ((not (equal theme (rexel--theme)))
                     (rexel--sync-theme))))))))
        ;; A theme change must not fail for a connection that is going down.
        (error
         (setq rexel--theme-inflight nil)
         (message "rexel: set_theme: %s" (error-message-string err)))))))

(defun rexel--sync-themes (&rest _)
  "Send the colors of every block buffer to its server."
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (rexel--sync-theme))))

(add-hook 'enable-theme-functions #'rexel--sync-themes)
(add-hook 'disable-theme-functions #'rexel--sync-themes)


;;; Program status

;; A snapshot leaves out the records of OSC 7501 reports; the server
;; keeps them, and `terminal.program_status' lists them.

(defun rexel--fetch-status (&optional prune)
  "Replace this block's program status records with the server's.
With PRUNE non-nil, only drop those the server has no more: a `done' one
acknowledged here stays so.  A block or session gone meanwhile, or a
server without the method, is no error."
  (when (and (rexel--ready-p rexel--conn)
             (eq rexel--data-state 'live)
             (not (member rexel--session-id
                          (rexel--conn-attaching rexel--conn))))
    (let ((buf (current-buffer)))
      (condition-case err
          (rexel--request
           rexel--conn "com.superlogical.terminal.program_status"
           `((session_id . ,rexel--session-id) (block_id . ,rexel--block-id))
           (lambda (result err)
             (cond ((member (alist-get 'code err)
                            '("not_found" "method_not_found" "session_not_found")))
                   (err (message "rexel: program_status: %s"
                                 (rexel--error-string err)))
                   ((buffer-live-p buf)
                    (with-current-buffer buf
                      (let ((records (alist-get 'records result)))
                        (if prune
                            (rexel--keep-status
                             (mapcar (lambda (record) (or (alist-get 'id record) ""))
                                     records))
                          (rexel--apply-status records))))))))
        (error
         (message "rexel: program_status: %s" (error-message-string err)))))))

(defun rexel--apply-status (records)
  "Make RECORDS, as `terminal.program_status' lists them, this block's.
They show without notifying."
  (ghostel-set-program-status
   (mapcar #'rexel-status-entry
           ;; Most recently updated first: RFC 3339 times with the server's
           ;; offset sort as strings.
           (seq-sort-by (lambda (record) (alist-get 'updated_at record))
                        #'string> records))
   t))

(defun rexel--keep-status (ids)
  "Drop this block's program status records but those with one of IDS.
Do nothing unless the program reports with OSC 7501: the record can be
ghostel's of OSC 9;4 progress, which the server does not list."
  (when (ghostel-status-reporting-p)
    (let ((kept (seq-filter (lambda (entry) (member (car entry) ids))
                            ghostel-program-status)))
      ;; Setting no records ends the reporting for ghostel.
      (unless (equal kept ghostel-program-status)
        (ghostel-set-program-status kept)))))

(defun rexel--on-status-removed (event)
  "Drop the program status records EVENT names, as when their program ended.
ghostel itself drops those that the terminal's output removes: the event
can come after newer output, which may have reported them again."
  (unless (member (alist-get 'reason event) '("clear" "reset" "prompt"))
    (rexel--keep-status (seq-difference (mapcar #'car ghostel-program-status)
                                        (alist-get 'ids event)))))


;;; Opening URLs and files

;; `rex open' asks the owner of the block it runs in to open its
;; arguments: `client_perform_requested' with the action
;; `client.url.open', for a file with a file:// URL.  The server sends a
;; client one request at a time and gives up on it after the caller's
;; timeout, by default 10 s.

(defvar rexel--open-asking nil
  "Non-nil while a prompt of `rexel--on-perform' is open.")

(defun rexel--perform-reply (conn id &optional code message)
  "Answer request ID of CONN's server: done, or the error CODE with MESSAGE.
An answer after the caller's timeout fails, which is ignored."
  (when (rexel--ready-p conn)
    (condition-case nil
        (rexel--request conn "client.reply"
                        `((call_id . ,id)
                          ,(if code
                               `(error . ((code . ,code) (message . ,message)))
                             '(result . :null)))
                        #'ignore)
      (error nil))))

(defun rexel--open-target (conn url)
  "Return what URL, of a request from CONN's server, names, as (KIND . NAME).
KIND is `url' for an http or https URL, `file' for a file to visit, on
this machine or under the TRAMP prefix of CONN's server, and `copy' for
a file to fetch from the server's machine.  NAME is what gets opened,
and shows in a prompt as it is.  Signal a `user-error' for anything
else: nothing checks the arguments of an action no client declared."
  (let ((url (or (ignore-errors (url-encode-url url)) ""))
        (case-fold-search nil))
    (unless (string-match-p "\\`\\(?:https?://\\|file:///\\)[!-~]+\\'" url)
      (user-error "Rexel opens http and https URLs and files only"))
    (if (not (string-prefix-p "file:" url))
        (cons 'url url)
      (let ((path (decode-coding-string (url-unhex-string (substring url 7) t)
                                        'utf-8))
            (prefix (rexel--conn-prefix conn)))
        ;; A control or a format character hides what a name is.
        (when (seq-some (lambda (char)
                          (memq (get-char-code-property char 'general-category)
                                '(Cc Cf Cn Co Cs Zl Zp)))
                        path)
          (user-error "Rexel opens no file with such a name"))
        (let ((file-name-handler-alist nil))
          (setq path (expand-file-name path "/")))
        (cond (prefix (cons 'file (concat prefix path)))
              ((rexel--conn-host conn) (cons 'copy path))
              ;; A path TRAMP reads as one of another machine.
              ((file-remote-p path)
               (user-error "Not a file of this machine: %s" path))
              (t (cons 'file path)))))))

(defun rexel--open-prompt (conn principal program target)
  "Return the question whether to open TARGET, of `rexel--open-target'.
PRINCIPAL asks on CONN's server, with PROGRAM a program on its machine.
A long name shows without its middle, which keeps who asks in view."
  (let ((host (rexel--conn-host conn))
        (display (alist-get 'display principal))
        (name (cdr target)))
    (format "%s asks to open %s%s; open it? "
            (if program
                (format "A program on %s" (or host "this machine"))
              (format "%s, a Rex client of %s,"
                      (if (stringp display)
                          (truncate-string-to-width
                           (replace-regexp-in-string "[^ -~]" "?" display) 60)
                        "Someone")
                      (if host (format "the server %s" host) "this machine's server")))
            (if (eq (car target) 'copy) "a copy of " "")
            (if (> (length name) 400)
                (format "%s...(%d more characters)...%s" (substring name 0 300)
                        (- (length name) 400) (substring name -100))
              name))))

(defconst rexel--open-action "client.url.open"
  "The action `rex open' asks for.")

(defun rexel--on-perform (conn payload)
  "Answer PAYLOAD, a request from a client of CONN's server to act here.
The action is `client.url.open', see `rexel-open-urls', or one of
`rexel-define-action'."
  (let* ((id (alist-get 'call_id payload))
         (principal (alist-get 'principal (alist-get 'requester payload)))
         ;; A program on the server's machine, as `rex open' in a block is.
         (program (member (alist-get 'kind principal) '("peer" "windows_peer"))))
    (if (not (equal (alist-get 'action payload) rexel--open-action))
        (rexel--perform-action conn payload)
      (condition-case err
          (let* ((target (rexel--open-target
                          conn (ignore-errors
                                 (alist-get 'url (alist-get 'args payload)))))
                 (open (lambda ()
                         (rexel--open conn id target
                                      (alist-get 'block_id payload)))))
            (cond
             ((null rexel-open-urls)
              (user-error "Rexel is set to open nothing (rexel-open-urls)"))
             ((and (eq rexel-open-urls t) program)
              (rexel--prompt-later open))
             (rexel--open-asking
              (user-error "Rexel is still asking about an earlier request"))
             (t
              (setq rexel--open-asking t)
              (rexel--prompt-later
               (lambda ()
                 (pcase (unwind-protect
                            (condition-case err
                                ;; The question comes while the user may be
                                ;; typing: no single key answers it.
                                (let ((use-short-answers nil))
                                  (yes-or-no-p (rexel--open-prompt
                                                conn principal program target)))
                              (quit nil)
                              ;; As with the minibuffer in use.
                              (error err))
                          (setq rexel--open-asking nil))
                   ('t (funcall open))
                   ('nil (rexel--perform-reply conn id "refused"
                                               "Declined in Emacs"))
                   (err (rexel--perform-reply conn id "refused"
                                              (error-message-string err)))))))))
        (error
         (rexel--perform-reply conn id "refused" (error-message-string err)))))))

(defun rexel--open (conn id target bid)
  "Open TARGET, of `rexel--open-target', and answer request ID of CONN's server.
BID is the block the request came from.  A link opens as one in the
block's buffer does, and a copy of a file is fetched through the block."
  (let ((buffer (gethash bid (rexel--conn-blocks conn)))
        (name (cdr target)))
    (condition-case err
        (progn
          (pcase (car target)
            ('file
             ;; A pipe or a device has no end to read up to.
             (unless (file-regular-p name)
               (user-error "Not a file: %s" name))
             (pop-to-buffer (find-file-noselect name)))
            ('copy
             (let ((base (file-name-nondirectory name)))
               (when (string-empty-p base)
                 (user-error "Not a file: %s" name))
               (unless (buffer-live-p buffer)
                 (user-error "Rexel shows no block to fetch %s through" name))
               (with-current-buffer buffer
                 (rexel--download
                  name
                  (concat (file-name-as-directory (make-temp-file "rexel-" t))
                          base)
                  (lambda (file)
                    (rexel--prompt-later
                     (lambda () (pop-to-buffer (find-file-noselect file)))))))))
            ('url
             (cond
              ((buffer-live-p buffer)
               (with-current-buffer buffer (browse-url name)))
              ;; On this machine the link leads to another program.
              ((and (rexel--conn-host conn) rexel-port-forward-links
                    (string-match-p (car rexel--forward-handler) name))
               (user-error "Rexel shows no block to forward the port of %s through"
                           name))
              ;; Another block's buffer would forward a link to localhost.
              (t (with-temp-buffer (browse-url name))))))
          (rexel--perform-reply conn id))
      (quit (rexel--perform-reply conn id "refused" "Quit in Emacs"))
      (user-error
       (rexel--perform-reply conn id "refused" (error-message-string err)))
      (error
       (message "rexel: cannot open %s: %s" name (error-message-string err))
       (rexel--perform-reply conn id "internal" "Emacs could not open it")))))


;;; Client actions

;; A client declares the actions it performs with `client.keymap'.  The
;; server then refuses a `client.perform' of any other action, so the
;; declaration always has that of `rex open'.

(defvar rexel--actions nil
  "The actions of `rexel-define-action', the one defined last first.
An action defined again keeps its place.  Each is (NAME . PROPERTIES),
a plist with :function and what was given of :title, :description and
:args.")

(defun rexel--ready-conns ()
  "Return the connections that are open and welcomed."
  (seq-filter #'rexel--ready-p rexel--conns))

(defun rexel--label-connections ()
  "Give the open connections the label `rexel-client-label'."
  (dolist (conn (rexel--ready-conns))
    (rexel--request conn "client.set_label"
                    `((label . ,(or rexel-client-label ""))))))

(defun rexel--action-object (name properties)
  "Return the `client.keymap' entry of the action NAME with PROPERTIES."
  `((name . ,name) (kind . "client")
    ,@(cl-loop for (key . field) in '((:title . title)
                                      (:description . description)
                                      (:args . args))
               for value = (plist-get properties key)
               when value collect (cons field value))))

(defun rexel--declare-actions (conn)
  "Tell CONN's server the actions this Emacs performs.
The server runs requests in no order, so one declaration is in flight at
a time, and a change made meanwhile is declared after its answer.  One
that cannot be sent is shown as a message."
  (if (rexel--conn-declaring conn)
      (setf (rexel--conn-declaring conn) 'again)
    (setf (rexel--conn-declaring conn) t)
    (condition-case err
        (rexel--request
         conn "client.keymap"
         `((server_actions . "none")
           (actions
            . ,(vconcat
                (list (rexel--action-object
                       rexel--open-action
                       '(:title "Open URL"
                         :args ((type . "object")
                                (properties . ((url . ((type . "string")))))
                                (required . ["url"])))))
                (mapcar (lambda (action)
                          (rexel--action-object (car action) (cdr action)))
                        (reverse rexel--actions)))))
         (lambda (_result err)
           (let ((again (eq (rexel--conn-declaring conn) 'again)))
             (setf (rexel--conn-declaring conn) nil)
             (when err
               (message "rexel: client.keymap: %s" (rexel--error-string err)))
             (when again
               (rexel--declare-actions conn)))))
      (error
       (setf (rexel--conn-declaring conn) nil)
       (message "rexel: client.keymap: %s" (error-message-string err))))))

(defun rexel-define-action (name function &rest properties)
  "Let the clients of the Rex servers call FUNCTION as the action NAME.
Another client calls it with `client.perform', as Rex's command line
does for \"rex -C LABEL do NAME\", LABEL being `rexel-client-label'.  NAME
has a dot in it, as in \"emacs.buffer-name\": rex takes a name without
one for an action of Rex's configuration file.  PROPERTIES is a plist.
:title and :description say what the action does, and :args is the JSON
Schema of its arguments as `json-serialize' takes it, which the server
holds the arguments of a call to.  Defining NAME again replaces the
action.

FUNCTION is called with ARGS and CALL.  ARGS are the arguments as parsed
JSON: an object is an alist with symbol keys, an array a vector, and null
and false are nil.  CALL is an alist about the call, with these keys:

`host'       The label of the server the call came from, as `rexel-host'
             returns it.
`buffer'     The buffer of the block the caller named, if it has one.
`session_id', `block_id'
             The session and the block the caller named, unchecked.
`origin'     What caused the call, such as \"cli\".
`requester'  The calling client, as the server sent it; its `principal'
             is who the server identified it as.

FUNCTION's value is the answer, encoded with `json-serialize', nil as
null.  A `user-error' or a quit refuses the call, with its message, and
another error fails it.  FUNCTION runs from a timer and may prompt; the
caller waits 10 seconds, or as long as it asked for, at most 30.

Every client of a server Emacs is connected to can call the action, so
every program of the server's account on its machine can, with the ARGS
it chooses."
  (when (equal name rexel--open-action)
    (error "The action %s is rexel's own" name))
  ;; A property that is no JSON would fail every later declaration.
  (ignore (json-serialize (rexel--action-object name properties)))
  (setf (alist-get name rexel--actions nil nil #'equal)
        `(:function ,function ,@properties))
  (mapc #'rexel--declare-actions (rexel--ready-conns)))

(defun rexel-remove-action (name)
  "Stop offering the action NAME of `rexel-define-action'."
  (setf (alist-get name rexel--actions nil t #'equal) nil)
  (mapc #'rexel--declare-actions (rexel--ready-conns)))

(defun rexel--perform-action (conn payload)
  "Answer PAYLOAD, a request on CONN for an action of `rexel-define-action'.
Its function runs from a timer, as it may prompt."
  (let* ((id (alist-get 'call_id payload))
         (name (alist-get 'action payload))
         (function (plist-get (cdr (assoc name rexel--actions)) :function))
         (bid (alist-get 'block_id payload)))
    (if (not function)
        (rexel--perform-reply conn id "not_supported"
                              (format "Emacs offers no action %s" name))
      (rexel--prompt-later
       (lambda ()
         (condition-case err
             (let* ((buffer (gethash bid (rexel--conn-blocks conn)))
                    (result
                     (funcall function (alist-get 'args payload)
                              `((host . ,(rexel--conn-host conn))
                                (buffer . ,(and (buffer-live-p buffer) buffer))
                                (session_id . ,(alist-get 'session_id payload))
                                (block_id . ,bid)
                                (origin . ,(alist-get 'origin payload))
                                (requester . ,(alist-get 'requester payload))))))
               (when (rexel--ready-p conn)
                 (rexel--request conn "client.reply"
                                 `((call_id . ,id) (result . ,(or result :null)))
                                 #'ignore)))
           (quit (rexel--perform-reply conn id "refused" "Quit in Emacs"))
           (user-error
            (rexel--perform-reply conn id "refused" (error-message-string err)))
           (error
            (message "rexel: action %s: %s" name (error-message-string err))
            (rexel--perform-reply conn id "internal"
                                  (error-message-string err)))))))))


;;; For other packages

(defun rexel--buffer-value (variable buffer)
  "Return the value of VARIABLE in BUFFER, by default the current buffer.
Return nil for anything but a live buffer."
  (let ((buffer (or buffer (current-buffer))))
    (and (buffer-live-p buffer)
         (buffer-local-value variable buffer))))

(defun rexel-block-id (&optional buffer)
  "Return the ID of the Rex block BUFFER shows, or nil.
BUFFER defaults to the current buffer."
  (rexel--buffer-value 'rexel--block-id buffer))

(defun rexel-block-p (&optional buffer)
  "Return non-nil if BUFFER shows a Rex block.
BUFFER defaults to the current buffer.  A block buffer stays one while
it is disconnected."
  (and (rexel-block-id buffer) t))

(defun rexel-session-id (&optional buffer)
  "Return the ID of the Rex session of BUFFER's block, or nil.
BUFFER defaults to the current buffer."
  (rexel--buffer-value 'rexel--session-id buffer))

(defun rexel-session-label (&optional buffer)
  "Return the label of the Rex session of BUFFER's block.
BUFFER defaults to the current buffer.  Return nil for a buffer without
a server connection."
  (when-let* ((conn (rexel--buffer-value 'rexel--conn buffer)))
    (alist-get (rexel-session-id buffer) (rexel--conn-sessions conn)
               nil nil #'equal)))

(defun rexel-host (&optional buffer)
  "Return the label of the server of BUFFER's block.
BUFFER defaults to the current buffer.  The label is that of `rexel-hosts'
or of Rex's own list of hosts.  Return nil for the server found on this
machine without either, and for a buffer without a server connection."
  (when-let* ((conn (rexel--buffer-value 'rexel--conn buffer)))
    (rexel--conn-host conn)))

(defun rexel-block-live-p (&optional buffer)
  "Return non-nil if BUFFER's terminal has its block's content and output.
BUFFER defaults to the current buffer.  Return nil while the block's
stream is being opened or resumed, and once it has ended.  Typing and
uploads need the server's control connection instead, which is redialled
without ending the stream."
  (eq (rexel--buffer-value 'rexel--data-state buffer) 'live))

(defun rexel-block-buffers ()
  "Return the block buffers, most recently selected first."
  (seq-filter #'rexel-block-p (buffer-list)))

(defun rexel-block-buffer (block-id)
  "Return the buffer of the block with ID BLOCK-ID, or nil.
Of several, as for a server attached to at two addresses, return the
most recently selected."
  (and block-id
       (seq-find (lambda (buffer) (equal (rexel-block-id buffer) block-id))
                 (buffer-list))))

(defun rexel-status-entry (record)
  "Return a server's program status RECORD as ghostel's (ID . PLIST).
RECORD is one that `com.superlogical.terminal.program_status' lists, or
that of a `program_status_changed' event.  The entry is like those of
`ghostel-program-status', for `ghostel-status-label'.  Its app is the one
the server resolved, so the entries of several terminals can be mixed."
  (let-alist record
    (cons (or .id "")
          (list :state (intern-soft .state) :kind (intern-soft .kind)
                :progress .progress :app .effective_app
                :title .title :msg .msg))))

(defun rexel--host-conn (host)
  "Return the connection to the server labelled HOST, or nil.
Of several, a ready one comes first."
  (seq-find (lambda (conn) (equal host (rexel--conn-host conn)))
            (append (rexel--ready-conns) rexel--conns)))

(defun rexel--attached-conn (host sid)
  "Return the connection to the server HOST attached to session SID, or nil."
  (seq-find (lambda (conn)
              (and (equal host (rexel--conn-host conn))
                   (assoc sid (rexel--conn-sessions conn))))
            rexel--conns))

(defun rexel--ready-host-conn (host &optional sid)
  "Return the open connection to the server labelled HOST.
Of several, the one attached to session SID is used.  Signal a
`user-error' when it is not open."
  (let ((conn (or (rexel--attached-conn host sid) (rexel--host-conn host))))
    (unless (rexel--ready-p conn)
      (user-error "No connection to the Rex server %s" (or host "of this machine")))
    conn))

(defun rexel-connected-hosts ()
  "Return the labels of the servers Emacs has an open connection to.
They are as `rexel-host' returns them, nil being this machine's server."
  (mapcar #'rexel--conn-host (rexel--ready-conns)))

(defun rexel-known-hosts ()
  "Return the labels of the servers of `rexel-hosts' and of Rex's own list.
They are as `rexel-host' returns them; nil, this machine's server, is
among them while it runs.  Each call runs `rexel-program' and waits for
it.  A server reached from a TRAMP directory can be connected without
being listed, see `rexel-connected-hosts'."
  (mapcar #'car (rexel--hosts)))

(defun rexel-connect (host &optional callback)
  "Connect to the server HOST without attaching to a session.
HOST is nil, this machine's server, or a label `rexel-known-hosts' or
`rexel-connected-hosts' returns; signal a `user-error' for another one.
Without a connection to HOST this runs `rexel-program' and waits for it.
This machine's server is not started, see `rexel-start-server'; one
reached over ssh is, as `rexel-autostart-server' says.

CALLBACK is called without arguments once the connection is open, before
this function returns if it already is.  Otherwise it runs in the
connection's process filter and must not prompt or wait; an error in it
is shown as a message.  When the server cannot be reached, CALLBACK is
not called and `rexel-connection-functions' get `closed', after this
function returned; a `lost' connection is redialled further instead.
Return nil."
  (let* ((conn (rexel--host-conn host))
         (known (if conn
                    (cons host (rexel--conn-endpoints conn))
                  (assoc host (rexel--hosts)))))
    (unless (or known (null host))
      (user-error "No Rex server %s known; see `rexel-hosts'" host))
    (condition-case err
        (rexel--connect
         (or known (error "No Rex server runs on this machine"))
         (lambda (_conn)
           (when callback
             (condition-case err
                 (funcall callback)
               (error (message "rexel: %s" (error-message-string err)))))))
      (error
       (message "rexel: %s" (error-message-string err))
       (run-at-time 0 nil #'rexel--run-functions
                    'rexel-connection-functions host 'closed)))
    nil))

(defun rexel-disconnect (host)
  "Detach from every session on the server HOST and close the connection to it.
HOST is the server's label as `rexel-host' returns it, nil being this
machine's server.  The sessions keep running; their block buffers are
killed and their port forwards end, as with `rexel-detach-session'.  A
session kept only for `rexel-undo-close' is destroyed, as when Emacs
exits.  A connection being opened or redialled is given up.

`rexel-connection-functions' get `closed' before this function returns.
It waits for the server's answers, for a few seconds at most, so call it
from a timer instead of a function that must not wait.  Do nothing
without a connection.  Return nil."
  (dolist (conn (seq-filter (lambda (conn) (equal host (rexel--conn-host conn)))
                            rexel--conns))
    (rexel--disconnect conn)))

(defun rexel--disconnect (conn)
  "Detach CONN from its sessions, close it and forget it.
Wait up to `rexel--exit-timeout' seconds for each of the server's answers."
  (rexel--forwards-leave conn)
  (rexel--destroy-held-sessions (list conn))
  (dolist (sid (mapcar #'car (rexel--conn-sessions conn)))
    (rexel--forget-session conn sid))
  (let* ((ws (rexel--conn-ws conn))
         (process (ignore-errors (rexel--send-close conn)))
         (end (+ (float-time) rexel--exit-timeout)))
    ;; send-close suppresses callbacks and closes open connections with 1001,
    ;; aborting connecting or actively-written connections instead.  If a
    ;; close frame remains to drain, poll both the compatibility socket and
    ;; Ghostel's wake pipes before forgetting the connection.
    (when (and ws (not (memq (rexel--ws-ready-state ws) '(closed closing))))
      (rexel--ws-ignore-close ws)
      (rexel--ws-close ws nil nil))
    (while (and process (process-live-p process) (< (float-time) end))
      (when (and process (process-live-p process))
        (accept-process-output process 0.05))
      (accept-process-output nil 0.05)))
  (when (rexel--conn-timer conn)
    (cancel-timer (rexel--conn-timer conn)))
  (setf (rexel--conn-forwarding conn) nil
        (rexel--conn-on-ready conn) nil)
  (rexel--on-control-close conn))

(defun rexel-attached-p (host session-id)
  "Return non-nil if Emacs is attached to session SESSION-ID on the server HOST.
HOST is the server's label as `rexel-host' returns it, nil being this
machine's server.  Emacs stays attached while a lost connection is redialled.

`rexel-event-functions' get `client_connected' and `client_disconnected'
when a client attaches to a session or detaches from it, Emacs included.
The first comes before this function returns non-nil, so call it shortly
after the event."
  (and (rexel--attached-conn host session-id) t))

(defun rexel-attach-session (host session-id &optional display)
  "Attach to session SESSION-ID on the server HOST and show it.
HOST is the server's label as `rexel-host' returns it, nil being this
machine's server.  Signal a `user-error' without a connection to it.

DISPLAY is a value of `rexel-attach-display', by default that option's.
A session Emacs is attached to is shown the same way.  This happens once
the server answered, in the frame selected then.  A message says when it
cannot: the session is gone, has no terminal, or is still being attached
again after the connection was lost.  Return nil."
  (let ((conn (rexel--ready-host-conn host session-id))
        (display (or display rexel-attach-display)))
    (ghostel-ensure-module)
    (rexel--with-session
     conn session-id
     (lambda (view) (rexel--show-attached conn session-id view display)))
    nil))

(defun rexel-detach-session (host session-id)
  "Detach from session SESSION-ID on the server HOST and kill its block buffers.
HOST is the server's label as `rexel-host' returns it, nil being this
machine's server.  The session keeps running, and the connection stays
open.  Do nothing when Emacs is not attached to the session, see
`rexel-attached-p'.  Return nil."
  (when-let* ((conn (rexel--attached-conn host session-id)))
    (rexel--detach conn session-id)
    nil))

(defun rexel-show-block (host session-id block-id &optional action)
  "Show block BLOCK-ID of session SESSION-ID on the server HOST.
HOST is the server's label as `rexel-host' returns it, nil being this
machine's server.  Signal a `user-error' without a connection to it.

The `display-buffer' ACTION chooses the window, by default the selected
one.  When the block has no buffer, Emacs attaches to its session unless
it is attached, and shows the block once the server answered.  A message
says when it cannot: the session or the block is gone, or the session is
still being attached again after the connection was lost.  Return nil."
  (let ((conn (rexel--ready-host-conn host session-id))
        (action (or action rexel--same-window)))
    (unless (rexel--pop-to-block conn block-id action)
      (ghostel-ensure-module)
      (rexel--show-block conn session-id block-id action))
    ;; The value of an action that ends with this call must be JSON.
    nil))

(defconst rexel--own-methods
  '("session.attach" "session.bootstrap" "session.detach"
    "client.keymap" "client.set_label")
  "Methods `rexel-request' does not send.
They change what rexel keeps track of: the sessions a connection is
attached to, and the actions and the label it declared.")

(defun rexel--answer-request (conn cell result err)
  "Call the callback in CELL with RESULT and ERR, unless it was called.
CELL is a request of `rexel-request' waiting on CONN.  An error in the
callback is shown as a message."
  (when (memq cell (rexel--conn-waiting conn))
    (setf (rexel--conn-waiting conn) (delq cell (rexel--conn-waiting conn)))
    (condition-case failure
        (funcall (car cell) result err)
      (error (message "rexel: %s" (error-message-string failure))))))

(defun rexel-request (target method &optional payload callback)
  "Call METHOD of Rex's control API with PAYLOAD on the server TARGET.
TARGET is a block buffer, for its server, or a server's label as
`rexel-host' returns it, nil being this machine's server; for a block's
server pass the buffer, as `rexel-host' is nil also for a buffer without
a server.  PAYLOAD is an alist `json-serialize' encodes, or nil.
\"rex api list\" lists the methods and \"rex api describe METHOD\" the
arguments of one.

CALLBACK is called once with RESULT and ERROR, one of them nil.  RESULT
is the answer as parsed JSON: an object is an alist with symbol keys, an
array a vector, and null and false are nil.  ERROR is an alist with a
`code' and a `message'.  rexel answers itself with the code \"closed\"
without a connection to the server, and when the connection is lost
before the answer, which the server may still have acted on.  It
answers with \"bad_request\" for a request it does not send: one over the
server's message limit, with a PAYLOAD that is no JSON, or of a method
rexel calls itself, such as `session.attach'.  Without CALLBACK an error
is shown as a message.  CALLBACK can be called before this function
returns, and else runs in the connection's process filter or sentinel:
it must not prompt or wait.

A request can name a session Emacs is not attached to.  For the first
such request on a connection rexel sends `session.attach_all', and
`rexel-event-functions' then get the events of every session of the
server, but for those of their blocks.  METHOD `session.attach_all' asks
for the events itself and is answered with the sessions, as
`session.list' is.  Its `event_scope' is \"session\" for the same events, or
\"all\" for those of the blocks and of the server's clients too.  A
connection keeps the widest scope asked for on it until it closes; see
`rexel-connection-functions' for when to ask again."
  (let* ((conn (if (bufferp target)
                   (rexel--buffer-value 'rexel--conn target)
                 (rexel--host-conn target)))
         (sid (alist-get 'session_id payload))
         (scope (alist-get 'event_scope payload))
         (cell (list (or callback
                         (lambda (_result err)
                           (when err
                             (message "rexel: %s: %s" method
                                      (rexel--error-string err)))))))
         (answer (lambda (result err)
                   (rexel--answer-request conn cell result err)))
         (send (lambda (err)
                 (if err
                     (funcall answer nil err)
                   (condition-case failure
                       (if (equal method "session.new_window")
                           (rexel--busy-request
                            conn sid method payload
                            (lambda (result err)
                              (funcall answer result err)
                              ;; The session is in use until the new block
                              ;; has a buffer.
                              (when (and result
                                         (assoc sid (rexel--conn-sessions conn)))
                                (rexel--with-view conn sid #'ignore))))
                         (rexel--request conn method payload answer))
                     (error
                      ;; A write given up closed the connection, which
                      ;; answered the request.
                      (funcall answer nil
                               (rexel--error-object
                                (if (rexel--ready-p conn) "bad_request" "closed")
                                (error-message-string failure)))))))))
    (cond
     ((not (rexel--ready-p conn))
      (funcall (car cell) nil
               (rexel--error-object "closed" "No connection to the Rex server")))
     ((member method rexel--own-methods)
      (funcall (car cell) nil
               (rexel--error-object "bad_request"
                                   (format "rexel calls %s itself" method))))
     ((equal method "session.attach_all")
      (if (not (member scope '("session" "all")))
          (funcall (car cell) nil
                   (rexel--error-object
                    "bad_request" "event_scope must be \"session\" or \"all\""))
        (push cell (rexel--conn-waiting conn))
        (rexel--list-all-sessions conn answer scope)))
     (t
      (push cell (rexel--conn-waiting conn))
      ;; A session attached again after a redial is refused until the
      ;; server answered.
      (if (and sid (or (not (assoc sid (rexel--conn-sessions conn)))
                       (member sid (rexel--conn-attaching conn))))
          (rexel--with-all-sessions conn send)
        (funcall send nil))))))

(defun rexel-create-session (host &optional label callback)
  "Create a session with one shell on the server HOST.
HOST is the server's label as `rexel-host' returns it, nil being this
machine's server.  Signal a `user-error' without a connection to it.

LABEL is the session's label, which `rexel-session-label-function' may
change; a nil or empty one is left to the server.  The shell starts in
`default-directory' if that is on the server, else in the home
directory, with the variables of `rexel-environment'.

Emacs neither attaches to the session nor shows it.  CALLBACK is called
with the ID of the session and that of its block once the server made
them; `rexel-show-block' takes both.  It runs in the connection's
process filter and must not prompt or wait.  On an error CALLBACK is not
called and a message says why.  Return nil."
  (let ((conn (rexel--ready-host-conn host)))
    (ghostel-ensure-module)
    (when rexel-session-label-function
      (setq label (funcall rexel-session-label-function (or label ""))))
    (rexel-request
     host "session.create"
     (rexel--new-session-payload label (rexel--shell-directory conn))
     (lambda (result err)
       (cond (err (message "rexel: session.create: %s" (rexel--error-string err)))
             (callback
              (let ((tab (seq-first (alist-get 'initial_windows result))))
                (funcall callback (alist-get 'session_id result)
                         (seq-first (alist-get 'block_ids tab))))))))
    nil))

(defun rexel-create-tab (host session-id &optional label callback)
  "Open a tab with one shell in session SESSION-ID on the server HOST.
Emacs need not be attached to the session.  LABEL is the tab's label; a
nil or empty one is left to the server.  HOST, the shell's directory and
environment, and CALLBACK, called with SESSION-ID and the ID of the new
block, are as for `rexel-create-session'.  Return nil."
  (let ((conn (rexel--ready-host-conn host)))
    (ghostel-ensure-module)
    (rexel-request
     host "session.new_window"
     (rexel--new-tab-payload session-id label (rexel--shell-directory conn))
     (lambda (result err)
       (cond (err (message "rexel: session.new_window: %s"
                           (rexel--error-string err)))
             (callback
              (funcall callback session-id
                       (seq-first (alist-get 'block_ids result)))))))
    nil))


;;; Commands

(defun rexel--pick-session (conn callback)
  "Let the user pick a session on CONN and call CALLBACK with its ID."
  (rexel--request
   conn "session.list" nil
   (lambda (result err)
     (if err
         (message "rexel: session.list: %s" (rexel--error-string err))
       (let ((sessions (mapcar (lambda (s) (cons (alist-get 'label s)
                                                 (alist-get 'session_id s)))
                               (alist-get 'sessions result))))
         (if sessions
             (rexel--prompt-later
              (lambda () (funcall callback (rexel--choose "Rex session: " sessions))))
           (message "rexel: the server has no sessions")))))))

(defun rexel--choose (prompt alist)
  "Return the value of ALIST's only entry, or of one read with PROMPT."
  (if (cdr alist)
      (cdr (assoc (completing-read prompt alist nil t) alist))
    (cdar alist)))

;;;###autoload
(defun rexel-start-server ()
  "Start this machine's Rex server, which keeps running after Emacs exits.
It gets `rexel-server-arguments'.  Without `rexel--unix-sockets-p', signal
an error when the server has no address Emacs can connect to."
  (interactive)
  (let ((rex (or (rexel--program)
                 (user-error "Cannot find %s; see `rexel-program'" rexel-program))))
    (unless (zerop (apply #'call-process rex nil nil nil
                          "server" "start" rexel-server-arguments))
      (user-error "Could not start the Rex server"))
    (unless (or (rexel--unix-sockets-p) (rexel--local-endpoint))
      (user-error
       "Emacs cannot connect to the Rex server; see `rexel-server-arguments'"))
    (message "Rex server running")))

(defun rexel--autostart-server ()
  "Start this machine's Rex server, as `rexel-autostart-server' allows."
  (when (and rexel-autostart-server
             (rexel--program)
             (or (eq rexel-autostart-server t)
                 (y-or-n-p "No Rex server is running.  Start one? ")))
    (rexel-start-server)))

(defun rexel--read-host ()
  "Return the Rex host to use, asking when more than one is known.
With no host known, start this machine's server as
`rexel-autostart-server' allows."
  (let* ((hosts (or (rexel--hosts)
                    (progn (rexel--autostart-server) (rexel--hosts))))
         (names (mapcar (lambda (h) (cons (or (car h) "this machine") h)) hosts)))
    (unless hosts
      (user-error "No Rex server found; see `rexel-hosts'"))
    (rexel--choose "Rex host: " names)))

(defun rexel--prefix-host (prefix)
  "Return the name of the host in the TRAMP PREFIX, without a port."
  (when-let* ((host (file-remote-p prefix 'host)))
    (replace-regexp-in-string "#.*\\'" "" host)))

(defun rexel--prefix-label (prefix)
  "Return the label of the server `rexel-tramp-hosts' gives PREFIX, or nil.
PREFIX is as `file-remote-p' returns it, and the option's prefixes are
compared in that form."
  (car (seq-find (lambda (entry)
                   (equal prefix (or (file-remote-p (cdr entry)) (cdr entry))))
                 rexel-tramp-hosts)))

(defun rexel--tramp-host (prefix hosts)
  "Return the one of HOSTS whose machine the TRAMP PREFIX reaches, or nil.
HOSTS are as `rexel--hosts' returns them.  It is the host that
`rexel-tramp-hosts' gives PREFIX, else one labelled with the host name
in PREFIX, else one with that name in a network address, or with
PREFIX's user, host and port in an ssh:// address."
  (let ((name (rexel--prefix-host prefix))
        (ssh (rexel--ssh-tramp-endpoint prefix))
        (hosts (seq-filter (lambda (host) (stringp (car host))) hosts)))
    (or (when-let* ((label (rexel--prefix-label prefix)))
          (assoc-string label hosts t))
        (and name
             (or (assoc-string name hosts t)
                 (seq-find
                  (lambda (host)
                    (seq-some
                     (lambda (endpoint)
                       (cond ((rexel--ssh-endpoint-p endpoint)
                              (and ssh (string= (downcase ssh)
                                                (downcase (car (rexel--ssh-split
                                                                endpoint))))))
                             ((rexel--network-endpoint-p endpoint)
                              (string= (downcase name)
                                       (downcase (url-host (url-generic-parse-url
                                                            endpoint)))))))
                     (cdr host)))
                  hosts))))))

(defun rexel--conn-prefix (conn)
  "Return the TRAMP prefix of the files on CONN's server, or nil.
It is the one `rexel-tramp-hosts' gives the server,
else that of the TRAMP directory the server was last used for,
else that of the ssh:// address CONN uses."
  (and (rexel--conn-host conn)
       (or (cdr (assoc-string (rexel--conn-host conn) rexel-tramp-hosts t))
           (rexel--conn-tramp conn)
           (when-let* ((endpoint (rexel--conn-endpoint conn)))
             (rexel--ssh-endpoint-prefix endpoint)))))

(defun rexel--connect-directory (callback &optional running)
  "Call CALLBACK with a ready connection to the server of `default-directory'.
That is this machine's server, also for a TRAMP directory on this
machine, and for one elsewhere the server `rexel--tramp-host' finds,
else the one at the directory's ssh:// address.  Without a server,
start this machine's as `rexel-autostart-server' allows and signal an
error for another machine.  With RUNNING, use only a host `rexel--hosts'
lists, start no server, and do nothing without one."
  (let* ((prefix (file-remote-p default-directory))
         (prefix (and prefix
                      (not (ghostel-local-host-p (rexel--prefix-host prefix)))
                      prefix))
         (conn (seq-find (lambda (conn)
                           (and (rexel--ready-p conn)
                                (if prefix
                                    (equal prefix (rexel--conn-tramp conn))
                                  (null (rexel--conn-host conn)))))
                         rexel--conns))
         (host (lambda ()
                 (let ((hosts (rexel--hosts)))
                   (if prefix
                       (or (rexel--tramp-host prefix hosts)
                           (when-let* (((not running))
                                       (endpoint (rexel--ssh-tramp-endpoint
                                                  default-directory)))
                             (list (rexel--prefix-host prefix) endpoint)))
                     (assq nil hosts)))))
         (use (lambda (conn)
                (when prefix
                  (setf (rexel--conn-tramp conn) prefix))
                (funcall callback conn))))
    (cond (conn (funcall use conn))
          (running
           ;; A server that cannot be dialled is one that does not run.
           (when-let* ((host (funcall host)))
             (let ((rexel-autostart-server nil))
               (condition-case nil (rexel--connect host use) (error nil)))))
          (t (rexel--connect
              (or (funcall host)
                  (if prefix
                      (user-error "No Rex server known for %s; see `rexel-tramp-hosts'"
                                  prefix)
                    (rexel--autostart-server)
                    (funcall host))
                  (user-error "No Rex server runs on this machine"))
              use)))))

(defun rexel--find-session (conn label callback)
  "Call CALLBACK with the ID of the session labelled LABEL on CONN, or nil.
An attached session comes first.  Of several others, ask which."
  (if-let* ((attached (rassoc label (rexel--conn-sessions conn))))
      (funcall callback (car attached))
    (rexel--request
     conn "session.list" nil
     (lambda (result err)
       (if err
           (message "rexel: session.list: %s" (rexel--error-string err))
         (let ((ids (delq nil (seq-map
                               (lambda (s)
                                 (and (equal (alist-get 'label s) label)
                                      (alist-get 'session_id s)))
                               (alist-get 'sessions result)))))
           (if (cdr ids)
               (rexel--prompt-later
                (lambda ()
                  (when-let* ((sid (rexel--choose
                                    "Rex session: "
                                    (mapcar (lambda (id)
                                              (cons (format "%s <%s>" label
                                                            (substring id -6))
                                                    id))
                                            ids))))
                    (funcall callback sid))))
             (funcall callback (car ids)))))))))

(defun rexel--new-session-payload (label cwd &optional tab-label)
  "Return the payload that creates a session labelled LABEL.
It has one tab, labelled TAB-LABEL, with a shell in CWD.
A nil or empty label is left out."
  `(,@(unless (member label '(nil "")) `((label . ,label)))
    (initial_windows
     . ,(vector `(,@(unless (member tab-label '(nil ""))
                      `((window_label . ,tab-label)))
                  (layout . ,(rexel--new-shell-layout cwd)))))))

(defun rexel--create-session (conn label cwd callback &optional tab-label)
  "Create a session labelled LABEL on CONN and call CALLBACK with its ID.
The session has one tab, labelled TAB-LABEL, with a shell in CWD.  A nil
or empty label is left to the server."
  (rexel--request
   conn "session.create" (rexel--new-session-payload label cwd tab-label)
   (lambda (result err)
     (if err
         (message "rexel: session.create: %s" (rexel--error-string err))
       (funcall callback (alist-get 'session_id result))))))

(defun rexel--process-running-p (report)
  "Return non-nil if REPORT, a `terminal.process' answer, shows a command.
A block runs one when its foreground process is not its shell."
  (let* ((fg (alist-get 'foreground report))
         (shell (rexel--shell-process fg (alist-get 'ancestors report))))
    (and shell (not (eql (alist-get 'pid fg) (alist-get 'pid shell))))))

(defun rexel--destroy-session (conn sid label &optional confirm)
  "Destroy session SID on CONN, labelled LABEL, ending its programs.
Ask first when blocks of it run a command or do not report their
processes, or with CONFIRM.  The server takes requests about a session
only from a connection attached to it, so CONN attaches for the time."
  (let ((attached (assoc sid (rexel--conn-sessions conn))))
    (cl-labels
        ((request (method callback)
           (rexel--session-request conn sid method callback))
         (finish (destroy)
           (cond (destroy (request "session.destroy" #'ignore))
                 ((not attached) (request "session.detach" #'ignore))))
         (ask (running)
           (let ((yes nil))
             (unwind-protect
                 (setq yes (yes-or-no-p
                            (if (zerop running)
                                (format "Destroy Rex session %s? " label)
                              (format "Rex session %s runs %d command%s; destroy it? "
                                      label running (if (= running 1) "" "s")))))
               (finish yes))))
         (decide (view)
           ;; A block being closed may report nothing any more.
           (let ((bids (seq-difference
                        (mapcar #'car (rexel--view-terminal-blocks view))
                        (rexel--conn-closing conn))))
             (rexel--with-processes
              conn sid bids
              (lambda (reports)
                (let ((running (- (length bids)
                                  (seq-count (lambda (report)
                                               (not (rexel--process-running-p
                                                     (cdr report))))
                                             reports))))
                  (if (or confirm (> running 0))
                      (rexel--prompt-later (lambda () (ask running)))
                    (finish t))))))))
      (cond ((member sid (rexel--conn-attaching conn))
             (message "rexel: the session is still being reattached"))
            (attached (request "session.view" #'decide))
            (t (request "session.attach"
                        (lambda (result) (decide (alist-get 'view result)))))))))

(defun rexel--ensure-block-buffer-context ()
  "Signal an error unless this buffer shows a block on a ready connection."
  (unless (and (rexel--ready-p rexel--conn) rexel--block-id)
    (user-error "Not in a connected Rex block buffer")))

(defconst rexel--shell-flavor "com.superlogical.terminal.shell"
  "Flavor of a new shell block.")

(defun rexel--new-shell-layout (&optional cwd)
  "Return a layout object holding one shell block started in CWD.
Without CWD the shell starts in the home directory.  Its environment has
the variables of `rexel-environment'."
  (let ((options
         `(,@(when cwd `((cwd . ,cwd)))
           ,@(when rexel-environment
               `((env
                  . ,(mapcar
                      (lambda (entry)
                        (let ((end (string-search "=" entry)))
                          (if end
                              (cons (intern (substring entry 0 end))
                                    (substring entry (1+ end)))
                            (cons (intern entry) :null))))
                      rexel-environment)))))))
    `((block . ((flavor . ,rexel--shell-flavor)
                ,@(when options `((options . ,options))))))))

(defun rexel--shell-directory (conn)
  "Return `default-directory' as a directory on CONN's server, or nil.
A local directory is one on this machine's server.  A TRAMP directory is
one on the server `rexel--connect-directory' last used for its prefix,
unless it is relative to a home directory."
  (let ((prefix (file-remote-p default-directory)))
    (cond ((null prefix)
           (and (null (rexel--conn-host conn))
                (directory-file-name (expand-file-name default-directory))))
          ((if (rexel--conn-host conn)
               (equal prefix (rexel--conn-tramp conn))
             (ghostel-local-host-p (rexel--prefix-host prefix)))
           (let ((dir (file-local-name default-directory)))
             (and (file-name-absolute-p dir)
                  (not (string-prefix-p "~" dir))
                  (directory-file-name dir)))))))

(defun rexel--block-directory (callback)
  "Call CALLBACK with the directory for a shell beside the current block.
That is the working directory the server reports for the block's shell,
else `rexel--shell-directory', else nil."
  (when (member rexel--session-id (rexel--conn-attaching rexel--conn))
    (user-error "The session is still being reattached"))
  (let ((fallback (rexel--shell-directory rexel--conn)))
    (rexel--request
     rexel--conn "com.superlogical.terminal.process"
     `((session_id . ,rexel--session-id) (block_id . ,rexel--block-id))
     (lambda (result err)
       (when (and err (not (equal (alist-get 'code err) "conflict")))
         (message "rexel: terminal.process: %s" (rexel--error-string err)))
       (funcall callback
                (or (alist-get 'cwd (rexel--shell-process
                                     (alist-get 'foreground result)
                                     (alist-get 'ancestors result)))
                    fallback))))))

;;;###autoload
(defun rexel-attach (&optional ask)
  "Attach to a Rex session and show its terminals as ghostel buffers.
`rexel-attach-display' says what is shown; with prefix argument ASK,
ask for a block or a tab to show."
  (interactive "P")
  (ghostel-ensure-module)
  (rexel--connect
   (rexel--read-host)
   (lambda (conn)
     (rexel--pick-session
      conn (lambda (sid)
             (rexel--attach-session conn sid (if ask 'ask rexel-attach-display)))))))

;;;###autoload
(defun rexel-new-session (&optional label)
  "Create a Rex session with one shell, labelled LABEL, and attach to it.
`rexel-session-label-function' may change LABEL; a nil or empty label lets the
server choose one.  Interactively, ask for LABEL only with a prefix argument."
  (interactive
   (list (and current-prefix-arg (read-string "Session label: "))))
  (ghostel-ensure-module)
  (when rexel-session-label-function
    (setq label (funcall rexel-session-label-function (or label ""))))
  (let ((dir default-directory))
    (rexel--connect
     (rexel--read-host)
     (lambda (conn)
       (let ((default-directory dir))
         (rexel--create-session
          conn label (rexel--shell-directory conn)
          (lambda (sid) (rexel--attach-session conn sid))))))))

(defun rexel--recent-block (conn sid)
  "Return the ID of the block of session SID on CONN that was selected last.
Nil when no window has shown a block of the session."
  (seq-some (lambda (buf)
              (and (eq (buffer-local-value 'rexel--conn buf) conn)
                   (equal (buffer-local-value 'rexel--session-id buf) sid)
                   (buffer-local-value 'buffer-display-time buf)
                   (buffer-local-value 'rexel--block-id buf)))
            (buffer-list)))

(defun rexel--show-session (conn sid arg cwd &optional tab-label)
  "Show session SID on CONN as ARG, the prefix argument of `rexel', says.
Without ARG show the block selected last, else the focused one; a number
shows the block of that tab.  Any other ARG, or the lack of such a block,
opens a tab labelled TAB-LABEL with a shell in CWD."
  (rexel--with-session
   conn sid
   (lambda (view)
     (let* ((tabs (alist-get 'windows view))
            (numbers (rexel--session-numbers conn sid view))
            (bid (cond ((integerp arg)
                        (when-let* ((tab (seq-find
                                          (lambda (tab)
                                            (eql arg (rexel--tab-number
                                                      numbers tab)))
                                          tabs)))
                          (rexel--tab-block tab)))
                       (arg nil)
                       ((rexel--recent-block conn sid))
                       (t (rexel--view-focused-block view)))))
       (unless (and bid (rexel--pop-to-block conn bid rexel--same-window))
         (rexel--open-tab conn sid cwd tab-label rexel--same-window))))))

(defun rexel--open-session (label &optional arg tab-label)
  "Show the session labelled LABEL, creating it.
It is on the server of `default-directory', see
`rexel--connect-directory'.  ARG is the prefix argument of `rexel'.  A
new shell starts in `default-directory', and a new tab is labelled
TAB-LABEL."
  (ghostel-ensure-module)
  (let ((dir default-directory))
    (rexel--connect-directory
     (lambda (conn)
       (let ((cwd (let ((default-directory dir))
                    (rexel--shell-directory conn))))
         (rexel--find-session
          conn label
          (lambda (sid)
            (if sid
                (rexel--show-session conn sid arg cwd tab-label)
              (rexel--create-session
               conn label cwd
               (lambda (sid) (rexel--show-session conn sid nil cwd))
               tab-label)))))))))

(defun rexel--default-session (&optional arg)
  "Return the label of the session `rexel' shows with prefix argument ARG."
  (or (and (not (equal arg '(16)))
           rexel-default-session-function
           (funcall rexel-default-session-function))
      rexel-default-session))

;;;###autoload
(defun rexel (&optional arg)
  "Show the Rex session labelled `rexel-default-session', creating it.
`rexel-default-session-function' can name another session for the
current buffer.  The session is on this machine's server, or in a TRAMP
directory on the server of its machine, see `rexel-tramp-hosts'.  Show
the block of it that was selected last, or after attaching to it the
focused one.
With a non-numeric prefix ARG, open a new tab with a shell in
`default-directory'; with two \\[universal-argument], in the session
labelled `rexel-default-session' whatever the function names.  With a
numeric prefix ARG, show the tab of that number, or open a new tab when
there is none.
A session without a terminal gets a new tab."
  (interactive "P")
  (rexel--open-session (rexel--default-session arg) arg))

(defun rexel-rename-session (label)
  "Label the current block's session LABEL.
A nil or empty LABEL restores the label the server chose."
  (interactive
   (progn
     (rexel--ensure-block-buffer-context)
     (list (read-string "Session label: "
                        (alist-get rexel--session-id
                                   (rexel--conn-sessions rexel--conn)
                                   nil nil #'equal)))))
  (rexel--ensure-block-buffer-context)
  (rexel--request rexel--conn "session.set_label"
                  `((session_id . ,rexel--session-id) (label . ,(or label "")))))

(defun rexel-detach ()
  "Detach from the current buffer's session and kill its block buffers."
  (interactive)
  (unless rexel--conn
    (user-error "Not in a Rex block buffer"))
  (rexel--detach rexel--conn rexel--session-id))

(defun rexel--detach (conn sid)
  "Detach CONN from session SID, kill its block buffers and close its forwards.
While CONN is lost, the server is told after the redial.  Without another
session CONN is not redialled, and the server drops this client by itself."
  (unless (rexel--ready-p conn)
    (cl-pushnew sid (rexel--conn-left conn) :test #'equal))
  (let (answered)
    ;; The server closes a tunnel block only for a client attached to its
    ;; session, and a detach can overtake a request sent before it.
    (cl-flet ((detach ()
                (when (and answered (rexel--ready-p conn)
                           (not (assoc sid (rexel--conn-sessions conn))))
                  (rexel--request conn "session.detach" `((session_id . ,sid))))))
      (rexel--forwards-close (rexel--session-forwards conn sid)
                             (lambda () (setq answered t) (detach)))
      (rexel--forget-session conn sid)
      (detach))))

(defun rexel--show-new-blocks (conn sid result err method &optional action)
  "Show the first block METHOD created on CONN in session SID.
RESULT and ERR are the response, and ACTION the `display-buffer' action
to show the block with."
  (if err
      (message "rexel: %s: %s" method (rexel--error-string err))
    (when-let* ((bid (seq-first (alist-get 'block_ids result))))
      (pop-to-buffer (rexel--ensure-block-buffer conn sid bid) action))))

(defun rexel--new-tab-payload (sid label cwd)
  "Return the payload that opens a tab with a shell in CWD in session SID.
A nil or empty LABEL is left out."
  `((session_id . ,sid) (layout . ,(rexel--new-shell-layout cwd))
    ,@(unless (member label '(nil "")) `((window_label . ,label)))))

(defun rexel--open-tab (conn sid cwd &optional label action)
  "Open a tab with one shell in CWD in session SID on CONN and show it.
LABEL labels the tab unless nil or empty.  ACTION is the `display-buffer'
action to show the shell with."
  (rexel--busy-request
   conn sid "session.new_window" (rexel--new-tab-payload sid label cwd)
   (lambda (result err)
     (rexel--show-new-blocks conn sid result err "session.new_window"
                             action))))

(defun rexel-split (&optional direction)
  "Split the current block with a new shell on side DIRECTION.
DIRECTION is `right', `below', `left' or `above'.  Without it, split
below if `window-splittable-p' allows, else right, and let
`pop-to-buffer' place the new block."
  (interactive)
  (rexel--ensure-block-buffer-context)
  (let* ((conn rexel--conn)
         (sid rexel--session-id)
         (bid rexel--block-id)
         (window (selected-window))
         (side (or direction
                   (if (window-splittable-p window) 'below 'right))))
    (rexel--block-directory
     (lambda (dir)
       (rexel--request
        conn "session.new_split"
        `((session_id . ,sid) (anchor_id . ,bid)
          (direction . ,(if (memq side '(right left)) "horizontal" "vertical"))
          (side . ,(if (memq side '(right below)) "after" "before"))
          (layout . ,(rexel--new-shell-layout dir)) (focus . t))
        (lambda (result err)
          (rexel--show-new-blocks
           conn sid result err "session.new_split"
           (when direction
             ;; A nil `window-height' keeps the half split instead of
             ;; fitting the still empty buffer.
             `(display-buffer-in-direction (window-height . nil)
                                           (direction . ,direction)
                                           (window . ,window))))))))))

(defun rexel-split-right ()
  "Split the current block with a new shell to its right."
  (interactive)
  (rexel-split 'right))

(defun rexel-split-below ()
  "Split the current block with a new shell below it."
  (interactive)
  (rexel-split 'below))

(defun rexel-split-left ()
  "Split the current block with a new shell to its left."
  (interactive)
  (rexel-split 'left))

(defun rexel-split-above ()
  "Split the current block with a new shell above it."
  (interactive)
  (rexel-split 'above))

(defun rexel-new-tab (label)
  "Open a tab labelled LABEL with one shell in the current session.
A tab is what the Rex API calls a window."
  (interactive "sTab label: ")
  (rexel--ensure-block-buffer-context)
  (let ((conn rexel--conn)
        (sid rexel--session-id))
    (rexel--block-directory
     (lambda (dir) (rexel--open-tab conn sid dir label)))))

(defun rexel--session-choices (sessions)
  "Return (NAME . ID) for SESSIONS, entries of a `session.list' answer.
NAME is a session's label, followed by the end of its ID when another
session has the same label."
  (let ((labels (mapcar (lambda (s) (alist-get 'label s)) sessions)))
    (mapcar (lambda (s)
              (let ((label (alist-get 'label s))
                    (id (alist-get 'session_id s)))
                (cons (if (< 1 (seq-count (lambda (l) (equal l label)) labels))
                          (format "%s <%s>" label (substring id -6))
                        label)
                      id)))
            sessions)))

(defun rexel-move-tab (&optional target)
  "Move the current block's tab to another session on its server.
Its programs keep running, and its buffers stay and are named after the session,
which is attached if it was not.  A name that is no session's label creates
a session with that label, which `rexel-session-label-function' may change.
From Lisp, TARGET is the ID of the session, and nothing is asked."
  (interactive)
  (rexel--ensure-block-buffer-context)
  (let ((conn rexel--conn)
        (sid rexel--session-id)
        (bid rexel--block-id))
    (if target
        (rexel--move-tab conn sid bid target)
      (rexel--request
       conn "session.list" nil
       (lambda (result err)
         (if err
             (message "rexel: session.list: %s" (rexel--error-string err))
           (let* ((all (alist-get 'sessions result))
                  (choices (rexel--session-choices
                            (seq-remove (lambda (s) (equal (alist-get 'session_id s) sid))
                                        all))))
             (rexel--prompt-later
              (lambda ()
                (let* ((name (completing-read "Move tab to Rex session: " choices))
                       (target (cdr (assoc name choices)))
                       (same (seq-filter (lambda (s) (equal (alist-get 'label s) name))
                                         all)))
                  (cond
                   (target (rexel--move-tab conn sid bid target))
                   ((string-empty-p name) (message "rexel: no session given"))
                   (same (message (if (cdr same)
                                      "rexel: several Rex sessions are labelled %s"
                                    "rexel: the tab is in Rex session %s")
                                  name))
                   (t (rexel--create-empty-session
                       conn (if rexel-session-label-function
                                (funcall rexel-session-label-function name)
                              name)
                       (lambda (target)
                         (rexel--move-tab conn sid bid target t)))))))))))))))

(defun rexel--create-empty-session (conn label callback)
  "Create a session without tabs labelled LABEL on CONN.
Call CALLBACK with its ID.  An empty LABEL is left to the server."
  (rexel--request
   conn "session.create"
   (unless (member label '(nil "")) `((label . ,label)))
   (lambda (result err)
     (if err
         (message "rexel: session.create: %s" (rexel--error-string err))
       (funcall callback (alist-get 'session_id result))))))

(defun rexel--move-tab (conn sid bid target &optional created)
  "Move the tab of block BID in session SID on CONN to session TARGET.
CONN attaches to TARGET first, so that the blocks come over owned by it.
The buffers of the tab's blocks stop streaming until the answer, and
then stream again from TARGET.  TARGET is destroyed if the move fails
and CREATED says it was made for the move."
  (rexel--with-session
   conn target
   (lambda (_view)
     (rexel--with-view
      conn sid
      (lambda (view)
        (if-let* ((tab (rexel--block-tab view bid)))
            (let* ((bids (mapcar (lambda (entry) (alist-get 'block_id (car entry)))
                                 (rexel--tab-terminal-blocks tab)))
                   (bufs (seq-filter #'buffer-live-p
                                     (mapcar (lambda (b)
                                               (gethash b (rexel--conn-blocks conn)))
                                             bids))))
              (setf (rexel--conn-moving conn)
                    (append (mapcar (lambda (b) (cons b target)) bids)
                            (rexel--conn-moving conn)))
              ;; The server ends the streams.  Out of the table, a block's
              ;; `block_closed' in SID leaves its buffer, and the next view
              ;; that lists the block streams the closed buffer again.
              (dolist (buf bufs)
                (with-current-buffer buf
                  (remhash rexel--block-id (rexel--conn-blocks conn))
                  (rexel--close-stream)))
              (rexel--busy-request
               conn target "session.transfer_window"
               `((session_id . ,sid) (window_id . ,(alist-get 'window_id tab))
                 (to_session_id . ,target) (focus . t))
               (lambda (result err)
                 (setf (rexel--conn-moving conn)
                       (seq-remove (lambda (m) (member (car m) bids))
                                   (rexel--conn-moving conn)))
                 (if err
                     (progn
                       (message "rexel: session.transfer_window: %s"
                                (rexel--error-string err))
                       (when created
                         (rexel--session-request conn target "session.destroy" #'ignore))
                       (rexel--schedule-view-refresh conn sid))
                   ;; Views older than the move are not applied.
                   (pcase-dolist (`(,s . ,revision)
                                  `((,sid . ,(alist-get 'revision result))
                                    (,target . ,(alist-get 'to_revision result))))
                     (when (and revision (assoc s (rexel--conn-sessions conn)))
                       (cl-callf (lambda (applied) (max revision (or applied 0)))
                           (alist-get s (rexel--conn-revisions conn) nil nil #'equal))))
                   (dolist (buf bufs)
                     (when (buffer-live-p buf)
                       (with-current-buffer buf
                         (setq rexel--session-id target))))
                   (rexel--forwards-move (mapcan #'rexel--buffer-forwards bufs) target)
                   (rexel--schedule-view-refresh conn target)
                   (when rexel-destroy-empty-sessions
                     (rexel--destroy-if-empty conn sid)))
                 (mapc #'rexel--flush-out (seq-filter #'buffer-live-p bufs)))))
          (message "rexel: the Rex block is in no tab")
          (when created
            (rexel--session-request conn target "session.destroy" #'ignore))))))))

(defun rexel--read-session ()
  "Return (CONN . SID) of the current block, else of a chosen attached session."
  (if (and (rexel--ready-p rexel--conn) rexel--session-id)
      (cons rexel--conn rexel--session-id)
    (let (sessions)
      (dolist (conn rexel--conns)
        (when (rexel--ready-p conn)
          (pcase-dolist (`(,sid . ,label) (rexel--conn-sessions conn))
            (push (cons (if (rexel--conn-host conn)
                            (format "%s@%s" label (rexel--conn-host conn))
                          label)
                        (cons conn sid))
                  sessions))))
      (unless sessions
        (user-error "No attached Rex session"))
      (rexel--choose "Rex session: " sessions))))

(defun rexel--read-tab (conn sid view)
  "Let the user pick one of the tabs of session SID's VIEW on CONN; return it."
  (let ((numbers (rexel--session-numbers conn sid view)))
    (cdr (funcall rexel-read-choice-function "Rex tab: "
                  (seq-map
                   (lambda (tab)
                     (cons (format "%d: %s" (rexel--tab-number numbers tab)
                                   (alist-get 'label tab))
                           (cons 'tab tab)))
                   (alist-get 'windows view))
                  conn sid view))))

(defun rexel--show-layout (conn sid layout blocks window)
  "Show LAYOUT's blocks of session SID on CONN in WINDOW, splitting it.
BLOCKS are the terminal blocks of the view; a block not among them leaves
its window as it is.  A split that does not fit shows its before side."
  (let ((split (alist-get 'split layout)))
    (if (null split)
        (when-let* ((bid (alist-get 'block_id layout))
                    ((assoc bid blocks)))
          (set-window-buffer window (rexel--ensure-block-buffer conn sid bid)))
      (let* ((horizontal (equal (alist-get 'direction split) "horizontal"))
             (total (if horizontal
                        (window-total-width window)
                      (window-total-height window)))
             (new (ignore-errors
                    (split-window window
                                  (round (* (alist-get 'ratio split) total))
                                  (if horizontal 'right 'below)))))
        (rexel--show-layout conn sid (alist-get 'before split) blocks window)
        (when new
          (rexel--show-layout conn sid (alist-get 'after split) blocks new))))))

;;;###autoload
(defun rexel-sync-layout (&optional choose)
  "Rebuild the selected frame's windows from a Rex tab's layout.
The tab is the one holding the current block or, outside a block buffer,
the active tab of a chosen attached session.  With prefix argument
CHOOSE, pick the tab from a list.
Every block shown becomes Emacs-owned and sized to its window.  Blocks
floating above the layout are left out; a tab without a layout shows
its focused block alone."
  (interactive "P")
  (pcase-let ((`(,conn . ,sid) (rexel--read-session))
              (bid rexel--block-id))
    (rexel--with-view
     conn sid
     (lambda (view)
       (if choose
           (rexel--prompt-later
            (lambda ()
              (rexel--tab-again
               conn sid (alist-get 'window_id (rexel--read-tab conn sid view))
               (apply-partially #'rexel--layout-windows conn sid))))
         (rexel--layout-windows
          conn sid view
          (or (rexel--block-tab view bid) (rexel--active-tab view))))))))

(defun rexel--tab-windows (tab)
  "Return the layout to show for TAB: its own, else its focused block alone.
Nil when TAB holds no terminal."
  (or (rexel--tab-layout tab)
      (when-let* ((bid (rexel--tab-block tab)))
        `((block_id . ,bid)))))

(defun rexel--layout-windows (conn sid view tab)
  "Rebuild the selected frame's windows from TAB of session SID's VIEW on CONN.
Select the window of the tab's focused block.  A tab whose layout is
empty shows its focused block alone."
  (let ((layout (rexel--tab-windows tab))
        (window (seq-find (lambda (w) (not (window-parameter w 'window-side)))
                          (window-list nil 'no-mini))))
    (cond
     ((null tab)
      (message "rexel: Rex session %s has no terminal" (alist-get 'label view)))
     ((null layout)
      (message "rexel: Rex tab %s holds no terminal"
               (rexel--tab-name (rexel--session-numbers conn sid view) tab)))
     (t
      (delete-other-windows window)
      (set-window-dedicated-p window nil)
      (rexel--show-layout conn sid layout (rexel--view-terminal-blocks view) window)
      (when-let* ((buf (gethash (alist-get 'focused_block_id tab)
                                (rexel--conn-blocks conn)))
                  (w (get-buffer-window buf)))
        (select-window w))))))

(defun rexel-close-block ()
  "Close the current block on the server, ending its program."
  (interactive)
  (rexel--ensure-block-buffer-context)
  (when (yes-or-no-p (format "Close Rex block %s? " (buffer-name)))
    (rexel--close-block rexel--conn rexel--session-id rexel--block-id)))

(defun rexel-undo-close ()
  "Reopen the block closed last from Emacs and show it.
The server keeps a closed block for about a minute, see `rexel-undoable-close'.
The block is taken from the server of the last close, else from the current
block's, and each call reopens the one closed before on that server."
  (interactive)
  (let ((conn (seq-find #'rexel--ready-p (list rexel--undo-conn rexel--conn))))
    (unless conn
      (user-error "No Rex block to reopen"))
    (rexel--request
     conn "client.undo_close" nil
     (lambda (result err)
       (cond
        ((equal (alist-get 'code err) "not_found")
         (message "rexel: no closed block to reopen"))
        (err (message "rexel: client.undo_close: %s" (rexel--error-string err)))
        (t
         (let ((bid (alist-get 'block_id result)))
           (setf (rexel--conn-held conn)
                 (assoc-delete-all bid (rexel--conn-held conn)))
           (rexel--show-block conn (alist-get 'session_id result) bid))))))))


;;; Block mode

(defvar rexel-prefix-map
  (let ((map (make-sparse-keymap)))
    (pcase-dolist (`(,key . ,command)
                   '(("3" . rexel-split-right)
                     ("2" . rexel-split-below)
                     ("<right>" . rexel-split-right)
                     ("<down>" . rexel-split-below)
                     ("<left>" . rexel-split-left)
                     ("<up>" . rexel-split-above)
                     ("c" . rexel-new-tab)
                     ("m" . rexel-move-tab)
                     ("a" . rexel-attach)
                     ("n" . rexel-new-session)
                     ("=" . rexel-sync-layout)
                     ("$" . rexel-rename-session)
                     ("u" . rexel-upload-file)
                     ("f" . rexel-port-forward)
                     ("x" . rexel-close-block)
                     ("/" . rexel-undo-close)
                     ("d" . rexel-detach)))
      (define-key map (kbd key) command)
      (define-key map (kbd (concat "C-" key)) command))
    (define-key map (kbd "RET") #'rexel-split)
    (define-key map [C-return] #'rexel-split)
    ;; "C-F" names C-f.
    (define-key map (kbd "F") #'rexel-port-forward-reverse)
    (define-key map (kbd "C-S-f") #'rexel-port-forward-reverse)
    map)
  "Commands available behind `rexel-prefix-key' in block buffers.
Each key is also bound with Control.")

(defvar rexel-block-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (rexel--key rexel-prefix-key) rexel-prefix-map)
    map)
  "Keymap of `rexel-block-mode'; binds `rexel-prefix-key'.")

(easy-menu-define rexel-menu rexel-block-mode-map
  "Menu for `rexel-block-mode'."
  '("Rex"
    ("Split"
     ["Where It Fits" rexel-split]
     ["Right" rexel-split-right]
     ["Below" rexel-split-below]
     ["Left" rexel-split-left]
     ["Above" rexel-split-above])
    ["New Tab" rexel-new-tab]
    ["Move Tab to Session..." rexel-move-tab
     :help "Move the tab, its programs running, to another session"]
    ["Sync Layout" rexel-sync-layout
     :help "Lay out the tab's blocks in windows as Rex shows them"]
    ["Close Block" rexel-close-block :help "End the block's program"]
    ["Undo Close" rexel-undo-close :help "Reopen the block closed last"]
    "--"
    ["Attach to Session..." rexel-attach]
    ["New Session..." rexel-new-session]
    ["Rename Session..." rexel-rename-session]
    ["Detach" rexel-detach :help "Kill the buffers, keep the session running"]
    "--"
    ["Upload File..." rexel-upload-file]
    ["Cancel Upload" rexel-cancel-upload
     :active (or rexel--uploads rexel--upload-queue)]
    ["Download File..." rexel-download-file]
    ["Cancel Download" rexel-cancel-download :active rexel--downloads]
    "--"
    ["Forward Port..." rexel-port-forward
     :help "Forward a port of the block's machine to this one"]
    ["Forward Port of This Machine..." rexel-port-forward-reverse]
    ["Forward ssh Agent" rexel-forward-ssh-agent
     :help "Let ssh in the session's terminals use this machine's agent"]
    ["Close Forward..." rexel-port-forward-close :active rexel--forwards]
    "--"
    ["Customize" (customize-group 'rexel)]))

(define-minor-mode rexel-block-mode
  "Minor mode of ghostel buffers showing a Rex block."
  :lighter " Rex"
  :keymap rexel-block-mode-map)

(provide 'rexel)
;;; rexel.el ends here
