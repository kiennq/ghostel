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
(require 'rexel-hub)

(defun ghostel-rexel-test--make-block (name host session-id label)
  "Create a live-style Rex block buffer named NAME.
HOST, SESSION-ID and LABEL identify its fake session."
  (let ((buf (generate-new-buffer name))
        (conn (rexel--make-conn :host host)))
    (setf (rexel--conn-sessions conn)
          (list (cons session-id label)))
    (with-current-buffer buf
      (setq rexel--conn conn
            rexel--session-id session-id
            rexel--block-id "test-block"
            rexel--block-name nil
            rexel--data-state 'live
            ghostel-program-status nil
            ghostel-status--osc7501-seen nil
            ghostel-title nil
            default-directory temporary-file-directory))
    buf))

(ert-deftest ghostel-rexel-hub-status-urgency ()
  "Hub status derivation orders every terminal state."
  (let ((buf (generate-new-buffer " *rexel-hub-status*")))
    (unwind-protect
        (with-current-buffer buf
          (setq rexel--conn (rexel--make-conn :host nil)
                rexel--block-id "status-block"
                rexel--session-id "status-session"
                rexel--data-state 'live)
          (let (ranks)
            (dolist (case '((blocked "blocked")
                            (error "error")
                            (done "done")
                            (working "working")))
              (pcase-let ((`(,state ,text) case))
                (setq ghostel-program-status
                      (list (cons "x" (list :state state))))
                (cl-letf (((symbol-function 'ghostel-status-label)
                           (lambda (_records) text))
                          ((symbol-function 'ghostel-status-reporting-p)
                           #'ignore)
                          ((symbol-function 'ghostel-command-running-p)
                           #'ignore))
                  (let ((status (rexel-hub--status buf)))
                    (setq ranks
                          (append ranks
                                  (list (get-text-property
                                         0 'rexel-hub-rank
                                         status))))))))
            (setq ghostel-program-status nil)
            (cl-letf (((symbol-function 'ghostel-status-label)
                       (lambda (_records) nil))
                      ((symbol-function 'ghostel-status-reporting-p)
                       #'ignore)
                      ((symbol-function 'ghostel-command-running-p)
                       (lambda () t)))
              (let ((status (rexel-hub--status buf)))
                (should (equal "running" status))
                (setq ranks
                      (append ranks
                              (list (get-text-property
                                     0 'rexel-hub-rank
                                     status))))))
            (setq ghostel-status--osc7501-seen t
                  ghostel-program-status
                  '(("" :state idle)))
            (cl-letf (((symbol-function 'ghostel-status-label)
                       (lambda (_records) nil))
                      ((symbol-function 'ghostel-status-reporting-p)
                       (lambda () t))
                      ((symbol-function 'ghostel-command-running-p)
                       (lambda () t)))
              (let ((status (rexel-hub--status buf)))
                (should (equal "idle" status))
                (setq ranks
                      (append ranks
                              (list (get-text-property
                                     0 'rexel-hub-rank
                                     status))))))
            (setq ghostel-status--osc7501-seen nil
                  ghostel-program-status
                  '(("" :state idle)))
            (cl-letf (((symbol-function 'ghostel-status-label)
                       (lambda (_records) nil))
                      ((symbol-function 'ghostel-status-reporting-p)
                       #'ignore)
                      ((symbol-function 'ghostel-command-running-p)
                       #'ignore))
              (let ((status (rexel-hub--status buf)))
                (should (equal "idle" status))
                (setq ranks
                      (append ranks
                              (list (get-text-property
                                     0 'rexel-hub-rank
                                     status))))))
            (setq rexel--data-state 'snapshot)
            (let ((status (rexel-hub--status buf)))
              (should (equal "connecting" status))
              (setq ranks
                    (append ranks
                            (list (get-text-property
                                   0 'rexel-hub-rank
                                   status)))))
            (setq rexel--data-state 'closed)
            (let ((status (rexel-hub--status buf)))
              (should (equal "disconnected" status))
              (setq ranks
                    (append ranks
                            (list (get-text-property
                                   0 'rexel-hub-rank
                                   status)))))
            (should (equal ranks '(0 1 2 3 4 5 5 6 7)))
            (dotimes (index (1- (length ranks)))
              (should (<= (nth index ranks) (nth (1+ index) ranks))))))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(ert-deftest ghostel-rexel-hub-status-properties ()
  "A status label keeps its face and help-echo text properties."
  (let ((buf (generate-new-buffer " *rexel-hub-status-properties*")))
    (unwind-protect
        (with-current-buffer buf
          (setq rexel--conn (rexel--make-conn :host nil)
                rexel--block-id "status-block"
                rexel--session-id "status-session"
                rexel--data-state 'live
                ghostel-program-status
                '(("build" :state blocked :msg "Approve")))
          (let ((label (propertize " [blocked]"
                                   'face 'warning
                                   'help-echo "Approve")))
            (cl-letf (((symbol-function 'ghostel-status-label)
                       (lambda (_records) label)))
              (let ((status (rexel-hub--status buf)))
                (should (eq 'warning (get-text-property 1 'face status)))
                (should (equal "Approve"
                               (get-text-property 1 'help-echo status)))
                (should (= 0 (get-text-property
                              0 'rexel-hub-rank status)))))))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(ert-deftest ghostel-rexel-hub-status-sort-killed-buffer-tie ()
  "A status sort tie is safe when both entry buffers have been killed."
  (let ((a (generate-new-buffer " *rexel-sort-killed-a*"))
        (b (generate-new-buffer " *rexel-sort-killed-b*")))
    (unwind-protect
        (progn
          (kill-buffer a)
          (kill-buffer b)
          (let ((a-entry
                 (list a
                       (vector "Terminal" "Session"
                               (propertize "idle" 'rexel-hub-rank 5)
                               "" "")))
                (b-entry
                 (list b
                       (vector "Terminal" "Session"
                               (propertize "idle" 'rexel-hub-rank 5)
                               "" ""))))
            (rexel-hub--status-sort a-entry b-entry)))
      (dolist (buf (list a b))
        (when (buffer-live-p buf)
          (kill-buffer buf))))))

(ert-deftest ghostel-rexel-hub-unchanged-refresh-sort-independent ()
  "An unchanged refresh skips printing after the active sort reorders entries."
  (let* ((rexel-hub-refresh-interval nil)
         (rexel-hub-buffer-name " *Rexel Hub Refresh*")
         (block-a (ghostel-rexel-test--make-block
                   "*rex:Alpha@devbox:a*" "devbox" "session-a" "Alpha"))
         (block-b (ghostel-rexel-test--make-block
                   "*rex:Bravo@devbox:b*" "devbox" "session-b" "Bravo"))
         (hub (get-buffer-create rexel-hub-buffer-name))
         (print-original (symbol-function 'tabulated-list-print))
         (print-count 0))
    (unwind-protect
        (with-current-buffer hub
          (rexel-hub-mode)
          (setq rexel-hub--scope nil)
          (cl-letf (((symbol-function 'rexel-block-buffers)
                     (lambda () (list block-a block-b)))
                    ((symbol-function 'rexel-hub--status)
                     (lambda (buf)
                       (if (eq buf block-a)
                           (propertize "idle" 'rexel-hub-rank 5)
                         (propertize "working" 'rexel-hub-rank 3))))
                    ((symbol-function 'tabulated-list-print)
                     (lambda (&rest args)
                       (setq print-count (1+ print-count))
                       (apply print-original args))))
            (rexel-hub--refresh t)
            (should (= print-count 1))
            (should (equal (mapcar #'car rexel-hub--last-entries)
                           (list block-a block-b)))
            (should (equal (mapcar #'car tabulated-list-entries)
                           (list block-b block-a)))
            (setq print-count 0)
            (rexel-hub--refresh nil)
            (should (= print-count 0))))
      (dolist (buf (list hub block-a block-b))
        (when (buffer-live-p buf)
          (kill-buffer buf))))))

(ert-deftest ghostel-rexel-hub-sanitizes-detail-and-directory ()
  "Hub details and local-looking paths contain no control whitespace."
  (let ((buf (generate-new-buffer "*rex:Hub:terminal*")))
    (unwind-protect
        (with-current-buffer buf
          (setq rexel--conn (rexel--make-conn :host "devbox")
                rexel--session-id "session-1"
                rexel--block-id "block-1"
                rexel--block-name "Terminal\nOne\tTab"
                rexel--data-state 'live
                ghostel-status--osc7501-seen nil
                ghostel-program-status
                '(("" :state working :app "Claude"
                    :msg "Working\nnow\tready" :title "Title"))
                ghostel-title "Terminal\nTitle\tText"
                default-directory "/ssh:user@devbox:/tmp/work/")
          (setf (rexel--conn-sessions rexel--conn)
                '(("session-1" . "Test Session")))
          (let* ((entry (seq-find
                         (lambda (row) (eq (car row) buf))
                         (cl-letf (((symbol-function 'ghostel-status-label)
                                    (lambda (_records) nil))
                                   ((symbol-function
                                     'ghostel-status-reporting-p)
                                    #'ignore)
                                   ((symbol-function
                                     'ghostel-command-running-p)
                                    #'ignore)
                                   ((symbol-function 'file-remote-p)
                                    (lambda (_dir) t))
                                   ((symbol-function 'abbreviate-file-name)
                                    (lambda (_dir)
                                      (ert-fail "abbreviate-file-name called for TRAMP"))))
                           (rexel-hub--build-entries))))
                 (cols (and entry (cadr entry)))
                 (terminal (and cols (car (aref cols 0))))
                 (session (and cols (aref cols 1)))
                 (detail (and cols (aref cols 3)))
                 (directory (and cols (aref cols 4))))
            (should entry)
            (should (equal "Terminal One Tab" terminal))
            (should-not (string-match-p "[\r\n\t]" terminal))
            (should (equal "Test Session@devbox" session))
            (should (equal "Claude: Working now ready - Terminal Title Text"
                           detail))
            (should-not (string-match-p "[\r\n\t]" detail))
            (should (equal "/ssh:user@devbox:/tmp/work/" directory))
            (should-not (string-match-p "[\r\n\t]" directory)))
          (setq ghostel-program-status
                '(("" :state working :app "Claude" :title "Shared Title"))
                ghostel-title "Shared Title")
          (should (equal "Claude: Shared Title"
                         (rexel-hub--detail buf)))
          (setq ghostel-program-status nil
                ghostel-title "Fallback\nTitle\tText")
          (let* ((entry (seq-find
                         (lambda (row) (eq (car row) buf))
                         (cl-letf (((symbol-function 'ghostel-status-label)
                                    (lambda (_records) nil))
                                   ((symbol-function
                                     'ghostel-status-reporting-p)
                                    #'ignore)
                                   ((symbol-function
                                     'ghostel-command-running-p)
                                    #'ignore))
                           (rexel-hub--build-entries))))
                 (detail (and entry (aref (cadr entry) 3))))
            (should (equal "Fallback Title Text" detail))
            (should-not (string-match-p "[\r\n\t]" detail))))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(ert-deftest ghostel-rexel-hub-session-scoping ()
  "Hub opening and toggling scope the list to one Rex session."
  (let* ((rexel-hub-buffer-name " *Rexel Hub Test*")
         (block1 (ghostel-rexel-test--make-block
                  "*rex:Alpha@devbox:one*"
                  "devbox" "session-1" "Alpha"))
         (block2 (ghostel-rexel-test--make-block
                  "*rex:Beta@devbox:two*"
                  "devbox" "session-2" "Beta"))
         (hub nil))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
            (with-current-buffer block1
              (rexel-hub nil)))
          (setq hub (get-buffer rexel-hub-buffer-name))
          (should hub)
          (with-current-buffer hub
            (should (equal rexel-hub--scope
                           '("devbox" . "session-1")))
            (should (equal rexel-hub--last-scope
                           '("devbox" . "session-1")))
            (should (equal mode-name
                           "Rexel-Hub[Alpha@devbox]"))
            (should (equal (mapcar #'car tabulated-list-entries)
                           (list block1))))
          (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
            (with-current-buffer block1
              (rexel-hub '(4))))
          (with-current-buffer hub
            (should-not rexel-hub--scope)
            (should (equal rexel-hub--last-scope
                           '("devbox" . "session-1")))
            (should (equal mode-name "Rexel-Hub[all]"))
            (should (= 2 (length tabulated-list-entries)))
            (rexel-hub-toggle-scope)
            (should (equal rexel-hub--scope
                           '("devbox" . "session-1")))
            (should (equal mode-name
                           "Rexel-Hub[Alpha@devbox]"))
            (rexel-hub-toggle-scope)
            (should-not rexel-hub--scope)
            (setq rexel-hub--last-scope nil)
            (rexel-hub--refresh t)
            (goto-char (point-min))
            (let (found)
              (while (and (not (eobp)) (not found))
                (when (eq (tabulated-list-get-id) block2)
                  (setq found t))
                (unless found
                  (forward-line 1)))
              (should found)
              (rexel-hub-toggle-scope)
              (should (equal rexel-hub--scope
                             '("devbox" . "session-2")))
              (should (equal mode-name
                             "Rexel-Hub[Beta@devbox]"))
              (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
                (rexel-hub nil))
              (should (equal rexel-hub--scope
                             '("devbox" . "session-2")))
              (should (equal mode-name
                             "Rexel-Hub[Beta@devbox]"))
              (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
                (rexel-hub '(4)))
              (should-not rexel-hub--scope)
              (should (equal mode-name "Rexel-Hub[all]")))))
      (dolist (buf (list hub block1 block2))
        (when (and (bufferp buf) (buffer-live-p buf))
          (kill-buffer buf))))))

(ert-deftest ghostel-rexel-hub-row-actions ()
  "Hub row selection and acknowledgement act on the live block."
  (let* ((rexel-hub-buffer-name " *Rexel Hub Actions*")
         (block (ghostel-rexel-test--make-block
                 "*rex:Build@devbox:build*"
                 "devbox" "session-build" "Build"))
         (hub nil)
         selected)
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
            (with-current-buffer block
              (rexel-hub nil)))
          (setq hub (get-buffer rexel-hub-buffer-name))
          (with-current-buffer hub
            (goto-char (point-min))
            (let (found)
              (while (and (not (eobp)) (not found))
                (when (eq (tabulated-list-get-id) block)
                  (setq found t))
                (unless found
                  (forward-line 1)))
              (should found)
              (cl-letf (((symbol-function 'pop-to-buffer-same-window)
                         (lambda (buf) (setq selected buf))))
                (rexel-hub-select))
              (should (eq selected block))
              (with-current-buffer block
                (setq ghostel-status--osc7501-seen t
                      ghostel-program-status
                      '(("" :state done))))
              (cl-letf (((symbol-function 'ghostel-command-running-p)
                         (lambda () t)))
                (rexel-hub-acknowledge))
              (with-current-buffer block
                (should (equal 'idle
                               (plist-get
                                (cdr (assoc "" ghostel-program-status))
                                :state))))
              (let ((entry (seq-find
                            (lambda (row) (eq (car row) block))
                            tabulated-list-entries)))
                (should entry)
                (let* ((status (aref (cadr entry) 2))
                       (rank (get-text-property
                              0 'rexel-hub-rank status)))
                  (should (equal "idle" status))
                  (should (= 5 rank)))))
            (let ((dead (generate-new-buffer " *dead-rexel-block*")))
              (with-current-buffer dead
                (setq rexel--block-id "dead-block"
                      rexel--session-id "dead-session"
                      rexel--data-state 'closed))
              (kill-buffer dead)
              (setq tabulated-list-entries
                    (list (list dead
                                (vector "" "" "disconnected" "" ""))))
              (tabulated-list-print t)
              (goto-char (point-min))
              (let (found)
                (while (and (not (eobp)) (not found))
                  (when (eq (tabulated-list-get-id) dead)
                    (setq found t))
                  (unless found
                    (forward-line 1)))
                (should found)
                (should-error (rexel-hub-select)
                              :type 'user-error)))))
      (dolist (buf (list hub block))
        (when (and (bufferp buf) (buffer-live-p buf))
          (kill-buffer buf))))))

(ert-deftest ghostel-rexel-hub-hook-and-timer-cleanup ()
  "Killing the last hub removes hooks and cancels timers."
  (let* ((rexel-hub-buffer-name " *Rexel Hub Cleanup*")
         (buf (get-buffer-create " *Rexel Hub Cleanup*"))
         (periodic nil))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (rexel-hub-mode)
            (should header-line-format)
            (rexel-hub--schedule-refresh)
            (should rexel-hub--coalesce-timer)
            (rexel-hub--schedule-periodic)
            (should rexel-hub--periodic-timer)
            (setq periodic rexel-hub--periodic-timer))
          (kill-buffer buf)
          (should-not (memq periodic timer-list))
          (should-not
           (memq #'rexel-hub--block-kill-hook kill-buffer-hook))
          (should-not rexel-hub--coalesce-timer)
          (should-not
           (memq #'rexel-hub--status-hook
                 ghostel-program-status-functions))
          (should-not
           (memq #'rexel-hub--command-start-hook
                 ghostel-command-start-functions))
          (should-not
           (memq #'rexel-hub--command-finish-hook
                 ghostel-command-finish-functions))
          (should-not
           (memq #'rexel-hub--event-hook
                 rexel-event-functions))
          (should-not
           (memq #'rexel-hub--connection-hook
                 rexel-connection-functions))
          (should-not
           (memq #'rexel-hub--block-mode-hook
                 rexel-block-mode-hook)))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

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

(ert-deftest ghostel-rexel-test-pty-out-pipelines-ordered-client-action ()
  "Typed bytes pipeline via ordered `client.action' without stop-and-wait."
  (with-temp-buffer
    (let* ((conn (rexel--make-conn :client-id "client-1"))
           (rexel--out-max-inflight 2)
           sent)
      (setq rexel--conn conn
          rexel--session-id "session-1"
          rexel--block-id "block-1")
      (cl-letf (((symbol-function 'rexel--request)
               (lambda (_conn method payload cb)
                 (push (list method payload cb) sent))))
        ;; First two writes pipeline immediately without waiting for replies.
        (rexel--pty-out "a")
        (rexel--pty-out "b")
        (should (= (length sent) 2))
        (should (= rexel--out-inflight 2))
        ;; Third and fourth writes coalesce while at the in-flight cap.
        (rexel--pty-out "c")
        (rexel--pty-out "d")
        (should (= (length sent) 2))
        (should (equal rexel--out-pending "cd"))
        ;; One reply drains the coalesced chunk as a third ordered action.
        (funcall (nth 2 (nth 1 sent)) nil nil)
        (should (= (length sent) 3))
        (should (= rexel--out-inflight 2))
        (should-not rexel--out-pending)
        (let ((ordered (nreverse sent)))
          (should (equal (mapcar #'car ordered)
                       '("client.action" "client.action" "client.action")))
          (should (equal (mapcar (lambda (req)
                                 (alist-get 'action (cadr req)))
                               ordered)
                       '("com.superlogical.terminal.write"
                         "com.superlogical.terminal.write"
                         "com.superlogical.terminal.write")))
          (should (equal (mapcar (lambda (req)
                                 (alist-get 'data (alist-get 'args (cadr req))))
                               ordered)
                       '("a" "b" "cd")))
          ;; Remaining replies return the counter to zero.
          (funcall (nth 2 (nth 1 ordered)) nil nil)
          (funcall (nth 2 (nth 2 ordered)) nil nil)
          (should (= rexel--out-inflight 0)))))))

(provide 'ghostel-rexel-test)
;;; ghostel-rexel-test.el ends here
