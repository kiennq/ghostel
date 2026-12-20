;;; rexel-ssh.el --- Rex servers reached over ssh for rexel -*- lexical-binding: t; -*-

;; Author: Daniel Kraus <daniel@kraus.my>
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A server at an ssh:// address, ssh://[USER@]HOST[:PORT][/SOCKET], is
;; reached through ssh, which forwards the server's Unix socket SOCKET
;; to one on this machine; every connection to the server dials that
;; one.  Without SOCKET, rex on the host tells the socket of the user's
;; server, and starts the server as `rexel-autostart-server' allows.
;; A TRAMP directory of a method that runs ssh names such an address
;; too.  rexel.el loads this file.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url-parse)

(defvar rexel-autostart-server)
(defvar rexel--connect-timeout)
(defvar rexel--ws-connections)

(declare-function rexel--parse-json "rexel" (string))
(declare-function rexel--normalize-endpoint "rexel" (address))
(declare-function rexel--unix-sockets-p "rexel" ())
(declare-function rexel--prompt-later "rexel" (function))
(declare-function rexel--write-earliest "rexel" (process))
(declare-function rexel--ws-p "rexel" (cl-x) t)
(declare-function rexel--ws-ssh "rexel" (cl-x) t)
(declare-function rexel--ws-ready-state "rexel" (cl-x) t)
(declare-function rexel--ws-conn "rexel" (cl-x) t)
(declare-function rexel--ws-process "rexel" (cl-x) t)

(cl-defstruct (rexel--ssh (:constructor rexel--make-ssh))
  "The ssh forward of the server at the ssh:// ENDPOINT.
SOCKET is the Unix socket on this machine that ssh forwards to the
server's.  PROCESS is the ssh process: first the one finding the server,
if the endpoint names no socket, then the forward.  READY is non-nil once
ssh has made SOCKET.  WAITERS are the functions to call then with nil,
or with a message saying why it will not.  ERROR is the last line ssh wrote
to its standard error.  TIMER is the timer of the process's deadline."
  endpoint socket process ready waiters error timer)

(defvar rexel--ssh-forwards nil
  "Alist from an ssh:// endpoint to its `rexel--ssh'.")

(defvar rexel--ssh-directory nil
  "Directory of this Emacs's forwarded sockets, once made.")

(defvar rexel--ssh-timeout 30
  "Seconds each ssh run has, to find a server or to forward its socket.")

(defconst rexel--ssh-options
  '("-T" "-o" "BatchMode=yes" "-o" "ControlMaster=no" "-o" "ControlPath=none"
    "-o" "ServerAliveInterval=15" "-o" "ServerAliveCountMax=3")
  "Options of every ssh run: it asks nothing and has a connection of its own.")

(defconst rexel--ssh-find-script
  (concat "r=$(command -v rex) || r=$HOME/.local/bin/rex; "
          "[ -x \"$r\" ] || r=\"/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex\"; "
          "[ -x \"$r\" ] || exit 127; "
          "s() { j=$(\"$r\" --autostart=false server status --json 2>/dev/null) "
          "&& printf \"\\nrexel-status\\n%s\\n\" \"$j\"; }; "
          "s && exit; "
          "case \"${REX_AUTOSTART-}\" in \"\"|1|t|T|true|TRUE|True) ;; *) exit 4;; esac; "
          "[ \"$1\" = start ] || exit 3; "
          "\"$r\" server start >&2 && s")
  "Shell script printing the status of the user's Rex server as JSON.
The JSON follows a line rexel-status, as the shell's startup files can
print before it.  With the argument start the script starts the server
when none runs.  It exits with 127 when it finds no rex, with 3 when no
server runs and with 4 when REX_AUTOSTART is off as well.")

(defconst rexel--ssh-tramp-methods '("ssh" "sshx" "scp" "scpx" "rsync")
  "TRAMP methods whose files are reached over ssh.")


;;; Addresses

(defun rexel--ssh-endpoint-p (endpoint)
  "Return non-nil if ENDPOINT is an ssh:// URL."
  (string-prefix-p "ssh://" endpoint))

(defun rexel--ssh-split (endpoint)
  "Return (DESTINATION . SOCKET) of the ssh:// ENDPOINT.
DESTINATION is the URL without the socket path, SOCKET the path or nil."
  (string-match "\\`\\(ssh://[^/]*\\)\\(/.*\\)?\\'" endpoint)
  (cons (match-string 1 endpoint)
        (when-let* ((path (match-string 2 endpoint)))
          (url-unhex-string path))))

(defun rexel--ssh-name (destination)
  "Return the ssh DESTINATION as it is named in messages."
  (string-remove-prefix "ssh://" destination))

(defun rexel--ssh-tramp-endpoint (file)
  "Return the ssh:// endpoint of the machine the TRAMP FILE is on, or nil.
It is nil unless FILE has a method of `rexel--ssh-tramp-methods' and no hops,
and Emacs can use the socket ssh forwards, see `rexel--unix-sockets-p'."
  (let ((host (file-remote-p file 'host)))
    (when (and (rexel--unix-sockets-p)
               (member (file-remote-p file 'method) rexel--ssh-tramp-methods)
               ;; Emacs 29 leaves the hops out of the prefix.
               (not (string-search "|" (concat (file-remote-p file)
                                               (file-remote-p file 'hop))))
               host (not (string-empty-p host)))
      (let ((user (file-remote-p file 'user))
            (port (and (string-match "#\\(.+\\)\\'" host) (match-string 1 host)))
            (name (replace-regexp-in-string "#.*\\'" "" host)))
        (concat "ssh://" (and user (concat user "@"))
                (if (string-search ":" name) (format "[%s]" name) name)
                (and port (concat ":" port)))))))

(defun rexel--ssh-endpoint-prefix (endpoint)
  "Return the /ssh: TRAMP prefix of the machine at ENDPOINT, or nil.
It is nil unless ENDPOINT is an ssh:// URL."
  (when (rexel--ssh-endpoint-p endpoint)
    (let ((url (url-generic-parse-url endpoint)))
      (format "/ssh:%s%s%s:"
              (if-let* ((user (url-user url))) (concat user "@") "")
              (url-host url)
              (if-let* ((port (url-portspec url))) (format "#%d" port) "")))))


;;; Forwards

(defun rexel--ssh-socket-file (endpoint)
  "Return the path of the socket ssh forwards for ENDPOINT on this machine.
The sockets are in a directory of this Emacs's own."
  (unless (and rexel--ssh-directory (file-directory-p rexel--ssh-directory))
    (setq rexel--ssh-directory
          (with-file-modes #o700 (make-temp-file "rexel-ssh-" t))))
  (expand-file-name (concat (substring (md5 endpoint) 0 16) ".sock")
                    rexel--ssh-directory))

(defun rexel--ssh-get (endpoint)
  "Return the forward of ENDPOINT, or nil."
  (alist-get endpoint rexel--ssh-forwards nil nil #'equal))

(defun rexel--ssh-current-p (ssh)
  "Return non-nil if SSH is the forward of its endpoint."
  (eq ssh (rexel--ssh-get (rexel--ssh-endpoint ssh))))

(defun rexel--ssh-local-socket (endpoint)
  "Return the socket ssh forwards for ENDPOINT once it takes connections, or nil.
A forward whose ssh ended or whose socket is gone is forgotten."
  (when-let* ((ssh (rexel--ssh-get endpoint))
              ((rexel--ssh-ready ssh)))
    (if (and (process-live-p (rexel--ssh-process ssh))
             (file-exists-p (rexel--ssh-socket ssh)))
        (rexel--ssh-socket ssh)
      (rexel--ssh-finish ssh "the ssh forward ended")
      nil)))

(defun rexel--ssh-open (endpoint callback)
  "Call CALLBACK once ssh forwards the socket of the server at ENDPOINT.
ssh is started unless it runs.  CALLBACK runs from a timer, with nil, or
with a message saying why ssh does not forward it."
  (let ((ssh (rexel--ssh-get endpoint)))
    (cond
     ((null ssh)
      (setq ssh (rexel--make-ssh :endpoint endpoint :waiters (list callback)
                                 :socket (rexel--ssh-socket-file endpoint)))
      (push (cons endpoint ssh) rexel--ssh-forwards)
      (pcase-let ((`(,destination . ,path) (rexel--ssh-split endpoint)))
        (if path
            (rexel--ssh-forward ssh destination path)
          (rexel--ssh-find ssh destination rexel-autostart-server))))
     ((rexel--ssh-ready ssh) (run-at-time 0 nil callback nil))
     (t (push callback (rexel--ssh-waiters ssh))))))

(defun rexel--ssh-run (ssh destination args on-exit)
  "Run ssh with ARGS as the process of the forward SSH.
Call ON-EXIT with its exit status and output.  Each line ssh writes to its
standard error becomes SSH's ERROR in turn.  The process has
`rexel--ssh-timeout' seconds to reach DESTINATION and do its part, and
a process that cannot start fails the forward."
  (setf (rexel--ssh-error ssh) nil
        (rexel--ssh-timer ssh)
        (run-at-time rexel--ssh-timeout nil
                     (lambda ()
                       (rexel--ssh-finish
                        ssh (format "ssh to %s timed out%s" (rexel--ssh-name destination)
                                    (if-let* ((line (rexel--ssh-error ssh)))
                                        (concat ": " line)
                                      ""))))))
  (let ((args (append rexel--ssh-options
                      (list "-o" (format "ConnectTimeout=%d" rexel--connect-timeout))
                      args))
        (out nil) (partial "") (done nil) proc err)
    (let ((finish
           (lambda (&rest _)
             ;; ssh can exit before or after its standard error ends.
             (when (and proc (not done)
                        (not (process-live-p proc)) (not (process-live-p err)))
               (setq done t)
               (cancel-timer (rexel--ssh-timer ssh))
               (unless (string-empty-p (string-trim partial))
                 (setf (rexel--ssh-error ssh) (string-trim partial)))
               (delete-process err)
               (when (rexel--ssh-current-p ssh)
                 (funcall on-exit (process-exit-status proc)
                          (apply #'concat (nreverse out))))))))
      (condition-case e
          (setq err (make-pipe-process
                     :name "rexel ssh stderr" :buffer nil :noquery t :coding 'utf-8
                     :filter (lambda (_ text)
                               (let ((lines (split-string (concat partial text) "\r?\n")))
                                 (setq partial (car (last lines)))
                                 (dolist (line (butlast lines))
                                   (unless (string-empty-p (string-trim line))
                                     (setf (rexel--ssh-error ssh) (string-trim line))
                                     ;; ssh cannot make the socket.
                                     (when (and (not (rexel--ssh-ready ssh))
                                                (string-search (rexel--ssh-socket ssh) line))
                                       (rexel--ssh-finish ssh (string-trim line)))))))
                     :sentinel finish)
                proc (make-process
                      :name "rexel ssh" :command (cons "ssh" args)
                      :connection-type 'pipe :noquery t :coding 'utf-8 :stderr err
                      :filter (lambda (_ text) (push text out))
                      :sentinel finish))
        (error (when err (delete-process err))
               (rexel--ssh-finish ssh (error-message-string e))))
      (setf (rexel--ssh-process ssh) proc))))

(defun rexel--ssh-failure (ssh status destination)
  "Return why SSH's process to DESTINATION exited with STATUS."
  (or (rexel--ssh-error ssh)
      (format "ssh to %s exited with status %d" (rexel--ssh-name destination) status)))

(defun rexel--ssh-find (ssh destination start)
  "Find the socket of the user's server on DESTINATION, then forward it.
SSH is the forward.  START, a value of `rexel-autostart-server',
says whether to start the server if none runs."
  (when (rexel--ssh-current-p ssh)
    (let ((name (rexel--ssh-name destination)))
      (rexel--ssh-run
       ssh destination
       (list "-o" "ClearAllForwardings=yes" "-o" "ForwardAgent=no"
             "-o" "RemoteCommand=none" "--" destination
             (format "sh -c '%s' sh%s" rexel--ssh-find-script
                     (if (eq start t) " start" "")))
       (lambda (status output)
         (let ((socket
                (and (eql status 0)
                     (string-match "^rexel-status\n" output)
                     (ignore-errors
                       (rexel--normalize-endpoint
                        (alist-get 'endpoint
                                   (rexel--parse-json
                                    (substring output (match-end 0)))))))))
           (cond
            ((and socket (file-name-absolute-p socket))
             (rexel--ssh-forward ssh destination socket))
            ((and (eql status 3) (eq start 'ask))
             (rexel--prompt-later
              (lambda ()
                (let (yes)
                  (unwind-protect
                      (setq yes (y-or-n-p
                                 (format "No Rex server runs on %s.  Start one? "
                                         name)))
                    (if yes
                        (rexel--ssh-find ssh destination t)
                      (rexel--ssh-finish
                       ssh (format "no Rex server runs on %s" name))))))))
            (t (rexel--ssh-finish
                ssh (pcase status
                      (0 (format "the Rex server on %s has no Unix socket" name))
                      (3 (format "no Rex server runs on %s" name))
                      (4 (format "no Rex server runs on %s, and REX_AUTOSTART is off there"
                                 name))
                      (127 (format "rex is not installed on %s" name))
                      (_ (rexel--ssh-failure ssh status destination))))))))))))

(defun rexel--ssh-forward (ssh destination path)
  "Have ssh forward SSH's socket to the socket PATH on DESTINATION.
The forward SSH is ready once ssh has logged in and made the socket."
  (let ((socket (rexel--ssh-socket ssh))
        timer)
    (ignore-errors (delete-file socket))
    (rexel--ssh-run
     ssh destination
     ;; The forwards of the user's ssh configuration may fail.
     (list "-N" "-o" "ExitOnForwardFailure=no" "-o" "StreamLocalBindUnlink=yes"
           "-o" "StreamLocalBindMask=0177" "-L" (concat socket ":" path)
           "--" destination)
     (lambda (status _output)
       (rexel--ssh-finish ssh (rexel--ssh-failure ssh status destination))))
    ;; ssh -N closes its standard output once it has logged in, and before
    ;; Emacs 31 a pipe at end of file keeps Emacs busy (Bug#79436).
    (when-let* ((process (rexel--ssh-process ssh)))
      (set-process-filter process t))
    (setq timer (run-at-time 0.05 0.05
                             (lambda ()
                               (cond ((not (rexel--ssh-current-p ssh))
                                      (cancel-timer timer))
                                     ((file-exists-p socket)
                                      (cancel-timer timer)
                                      (rexel--ssh-finish ssh nil))))))))

(defun rexel--ssh-finish (ssh failure)
  "Tell the waiters of the forward SSH that it is ready, or FAILURE.
With FAILURE, a message, the forward is forgotten and its ssh stopped.
Do nothing unless SSH is still its endpoint's forward."
  (when (rexel--ssh-current-p ssh)
    (when-let* ((timer (rexel--ssh-timer ssh)))
      (cancel-timer timer))
    (if (not failure)
        (setf (rexel--ssh-ready ssh) t)
      (setq rexel--ssh-forwards (cl-remove ssh rexel--ssh-forwards :key #'cdr))
      (when-let* ((process (rexel--ssh-process ssh)))
        (delete-process process))
      (ignore-errors (delete-file (rexel--ssh-socket ssh))))
    (dolist (waiter (nreverse (cl-shiftf (rexel--ssh-waiters ssh) nil)))
      (run-at-time 0 nil waiter failure))))

(defun rexel--ssh-close (endpoint)
  "Stop ssh forwarding the socket of the server at ENDPOINT, if it does."
  (when-let* ((ssh (rexel--ssh-get endpoint)))
    (rexel--ssh-finish ssh "the ssh forward was stopped")))

(defun rexel--ssh-mark (process endpoint)
  "Note on the connection PROCESS that it goes through ENDPOINT's forward."
  (process-put process :ssh (rexel--ssh-get endpoint)))

(defun rexel--ssh-stale (connection)
  "Stop the ssh forward CONNECTION went through if no tracked write uses it.
CONNECTION is a Rexel WebSocket or, for compatibility, an Emacs process."
  (let* ((ws (and (fboundp 'rexel--ws-p)
                  (rexel--ws-p connection)
                  connection))
         (process (cond
                   (ws (rexel--ws-process ws))
                   ((processp connection) connection)))
         (ssh (cond
                (ws
                 (or (rexel--ws-ssh ws)
                     (and (processp process)
                          (process-get process :ssh))))
                ((processp connection)
                 (process-get connection :ssh))))
         (busy
          (or (and (processp process)
                   (rexel--write-earliest process))
              (and ws (integerp (rexel--ws-conn ws))
                   (rexel--write-earliest (rexel--ws-conn ws)))
              (cl-some
               (lambda (other)
                 (let* ((other-process (rexel--ws-process other))
                        (other-ssh
                         (or (rexel--ws-ssh other)
                             (and (processp other-process)
                                  (process-get other-process :ssh))))
                        (key (or other-process (rexel--ws-conn other))))
                   (and (eq ssh other-ssh)
                        (memq (rexel--ws-ready-state other)
                              '(connecting open))
                        (rexel--write-earliest key))))
               rexel--ws-connections))))
    (when (and ssh (rexel--ssh-current-p ssh) (not busy))
      (rexel--ssh-finish ssh "the ssh forward was stopped"))))

(defun rexel--ssh-close-all ()
  "Stop every ssh forward and remove their sockets, for an exiting Emacs."
  (mapc #'rexel--ssh-close (mapcar #'car rexel--ssh-forwards))
  (when rexel--ssh-directory
    (ignore-errors (delete-directory rexel--ssh-directory t))))

(provide 'rexel-ssh)
;;; rexel-ssh.el ends here
