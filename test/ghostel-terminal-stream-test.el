;;; ghostel-terminal-stream-test.el --- Native bridged stream tests -*- lexical-binding: t; -*-

;;; Commentary:
;; A loopback peer exercises direct and Emacs-owned sockets.

;;; Code:

(require 'ghostel-test-helpers)

(defun ghostel-test--terminal-stream-count (needle text)
  "Count NEEDLE occurrences in TEXT."
  (let ((start 0) (count 0))
    (while (string-match (regexp-quote needle) text start)
      (setq count (1+ count)
            start (match-end 0)))
    count))

(defun ghostel-test--terminal-stream-orders-resize-and-resume (fed reload)
  "Exercise ordered ingress on a FED or native socket.
With RELOAD, swap the renderer before processing the resize."
  (let* (sent
         (server-buffer (generate-new-buffer " *ghostel-stream-server*"))
         (terminal (ghostel-make-terminal " *ghostel-stream-test*"
                                          :size '(80 . 24)
                                          :send (lambda (bytes) (push bytes sent))))
         server received observed final (closed 0)
         original-term stream-pipe stream-socket
         stream-handle first-reload-term
         original-size original-window-start original-window-point
         original-pty-out original-resize original-send-files
         (vt-calls 0) (output-calls 0))
    (unwind-protect
        (progn
          (setq server (make-process
                        :name "ghostel-test-stream-server" :buffer server-buffer
                        :noquery t :sentinel #'ignore :connection-type 'pipe
                        :command
                        (append
                         (list (ghostel-test--python) "-u"
                               (expand-file-name "terminal_stream.py"
                                                 (ghostel-test--fixture-directory)))
                         (and reload '("--reload")))))
          (ghostel-test--wait-until
           (lambda ()
             (with-current-buffer server-buffer
               (goto-char (point-min))
               (looking-at "[0-9]+\r?\n")))
           server 5)
          (let* ((port (with-current-buffer server-buffer
                         (goto-char (point-min))
                         (string-to-number (buffer-substring (point) (line-end-position)))))
                 (socket (and fed (make-network-process
                                   :name "ghostel-test-fed-stream" :host "127.0.0.1"
                                   :service port :family 'ipv4 :nowait t :noquery t)))
                 (args
                  (list :framing '(:websocket :path "/api/data"
                                   :protocol "rex.data.terminal.v1" :no-reply t)
                        :hello (unibyte-string 1 255 0 2)
                        :control (when fed '(:delimited :terminator "\e\\"))
                        :on-message
                        (lambda (token payload)
                          (if (equal payload "welcome")
                              (progn
                                (push payload received)
                                (ghostel-connection-ack token nil))
                            (push (substring payload 0 9) received)
                            (set-buffer server-buffer)
                            (ghostel-connection-ack
                             token "\e_rex1;test;" (substring payload 9))))
                        :on-control
                        (lambda (token control)
                          (setq observed (list control (ghostel-test--terminal-text)))
                          (let ((handle (process-get (ghostel--connection-pipe token)
                                                     'ghostel--connection-handle)))
                            (should-not (ghostel--handoff-prepare handle))
                            (should-not (ghostel--handoff-cancel handle)))
                          (ghostel--events-filter ghostel--terminal-stream-process "!")
                          (should-not final)
                          (ghostel-set-size '(19 . 5))
                          (setq observed (append observed
                                                 (list ghostel--term-cols ghostel--term-rows)))
                          (ghostel-connection-ack token nil))
                        :on-close
                        (lambda (token applied reason)
                          (ignore token)
                          (cl-incf closed)
                          (setq final (cons applied reason))))))
            (with-current-buffer terminal
              (let ((endpoint (if fed
                                  (list :emacs-stream socket)
                                (list :tcp "127.0.0.1" port))))
                (apply #'ghostel-open-connection
                       :terminal terminal
                       :endpoint endpoint
                       args))
              (setq stream-socket socket
                    stream-pipe ghostel--terminal-stream-process)
              (setq stream-handle
                    (process-get stream-pipe 'ghostel--connection-handle))
              (setq original-pty-out ghostel--pty-out-function
                    original-resize ghostel--resize-function
                    original-send-files ghostel--send-files-function)))
          (when reload
            (with-current-buffer terminal
              (setq original-term ghostel--term
                    original-size (ghostel-terminal-size))
              (ghostel-test--wait-until
               (lambda ()
                   (unless (process-live-p server)
                     (ert-fail (with-current-buffer server-buffer
                                 (buffer-string))))
                   (string-match-p "before" (ghostel-test--terminal-text)))
               nil 5)
              (ghostel-test--wait-until
               (lambda () (ghostel-test--redraw original-term t))
               stream-pipe 5)
              (let ((window (get-buffer-window terminal t)))
                  (setq original-window-start
                        (and window (window-start window))
                        original-window-point
                        (and window (window-point window))))
              (should (= 1 (ghostel-reload-module)))
              (should-not (eq original-term ghostel--term))
              (should (eq stream-pipe ghostel--terminal-stream-process))
              (should (eq original-term
                            (process-get stream-pipe 'ghostel--event-term)))
              (should (eq ghostel--term
                            (process-get stream-pipe
                                         'ghostel--stream-renderer-term)))
              (should (eq stream-handle
                          (process-get stream-pipe 'ghostel--connection-handle)))
              (should-not ghostel--process)
              (should-not ghostel--native-transport-term)
              (should (eq original-pty-out ghostel--pty-out-function))
              (should (eq original-resize ghostel--resize-function))
              (should (eq original-send-files ghostel--send-files-function))
              (should (equal original-size (ghostel-terminal-size)))
              (ghostel-send-string "input-after-reload")
              (should (equal sent '("input-after-reload")))
              (let ((window (get-buffer-window terminal t)))
                  (when window
                    (should (equal original-window-start (window-start window)))
                    (should (equal original-window-point (window-point window)))))
              (when fed
                  (should (eq stream-socket
                              (process-get stream-pipe 'ghostel--connection-socket)))
                  (should (eq stream-pipe
                              (process-get stream-socket 'ghostel--connection-pipe)))))
            (with-current-buffer terminal
              (setq first-reload-term ghostel--term)
              (should (= 1 (ghostel-reload-module)))
              (should-not (eq first-reload-term ghostel--term))
              (should (eq stream-handle
                            (process-get stream-pipe
                                         'ghostel--connection-handle)))
              (should (eq ghostel--term
                            (process-get stream-pipe
                                         'ghostel--stream-renderer-term)))))
          (cl-letf (((symbol-function 'ghostel--write-vt)
                       (lambda (&rest _)
                         (setq vt-calls (1+ vt-calls))))
                      ((symbol-function 'ghostel-write-output)
                       (lambda (&rest _)
                         (setq output-calls (1+ output-calls)))))
            (when reload (process-send-string server "go\n"))
            (ghostel-test--wait-until (lambda () final) nil 10))
          (ert-info ((format "Stream exited with %S. Peer output: %S"
                             final (with-current-buffer server-buffer (buffer-string))))
            (should-not (cdr final))
            (should (equal received '("bootstrap" "welcome"))))
          (should (= vt-calls 0))
          (should (= output-calls 0))
          (should (equal sent (when reload '("input-after-reload"))))
          (should (equal (car observed) "{\"type\":\"resize\",\"cols\":19,\"rows\":5}"))
          (should (string-match-p "before" (cadr observed)))
          (should-not (string-match-p "after" (cadr observed)))
          (should (equal (cddr observed) '(19 5)))
          (should (equal (car final)
                         (length (concat "\e]2;Before resize\abefore\r\n\e[6n"
                                         "\e_rex1;test;" (car observed) "\e\\after\r\n"))))
          (with-current-buffer terminal
            (should-not ghostel--terminal-stream-process)
            (should (equal (ghostel-terminal-size) '(19 . 5)))
            (should (equal (ghostel--get-title ghostel--term) "Before resize"))
            (let ((text (ghostel-test--terminal-text)))
              (should (= 1 (ghostel-test--terminal-stream-count "before" text)))
              (should (= 1 (ghostel-test--terminal-stream-count "after" text)))
              (should (< (string-match "before" text)
                         (string-match "after" text))))
            (should-not ghostel--native-transport-term)
            (should (eq original-pty-out ghostel--pty-out-function))
            (should (eq original-resize ghostel--resize-function))
            (should (eq original-send-files ghostel--send-files-function))
            (should-not
             (process-get stream-pipe 'ghostel--event-term))
            (should-not
             (process-get stream-pipe 'ghostel--stream-renderer-term)))
          (ghostel-test--wait-until (lambda () (not (process-live-p server))) nil 5)
          (should (zerop (process-exit-status server)))
          (should (= closed 1)))
      (when (process-live-p server) (delete-process server))
      (kill-buffer server-buffer)
      (when (buffer-live-p terminal) (kill-buffer terminal)))))

(ert-deftest ghostel-test-terminal-stream-reload-session-info-and-close ()
  "Stream reload plans keep event workers separate from renderer handles."
  (let ((buffer (generate-new-buffer " *ghostel-stream-reload-info*"))
        pipe
        (send (lambda (_bytes) nil))
        (resize (lambda (_size) nil))
        (send-files (lambda (_files) nil)))
    (unwind-protect
        (progn
          (setq pipe (make-pipe-process
                      :name "ghostel-stream-reload-info"
                      :buffer buffer
                      :noquery t
                      :sentinel #'ignore))
          (process-put pipe 'ghostel--event-term 'source-worker)
          (process-put pipe 'ghostel--stream-renderer-term 'source-worker)
          (process-put pipe 'ghostel--connection-handle 'stream-handle)
          (process-put pipe 'ghostel-connection-close #'ignore)
          (with-current-buffer buffer
            (ghostel-mode)
            (setq-local ghostel--process nil
                        ghostel--term 'source-worker
                        ghostel--native-transport-term nil
                        ghostel--terminal-stream-process pipe
                        ghostel--pty-out-function send
                        ghostel--resize-function resize
                        ghostel--send-files-function send-files))
          (cl-letf (((symbol-function 'ghostel--native-handoff-version-p)
                     (lambda (_term) t))
                    ((symbol-function 'user-ptrp)
                     (lambda (value) (eq value 'stream-handle)))
                    ((symbol-function 'ghostel--renderer-reload-handoff-pair-p)
                     (lambda (&rest _) t))
                    ((symbol-function 'ghostel--renderer-reload-settings)
                     (lambda () nil)))
            (let ((info (ghostel--renderer-reload-session-info buffer)))
              (should (eq (plist-get info :kind) :stream))
              (should (eq (plist-get info :worker) 'source-worker))
              (should (eq (plist-get info :transport) 'stream-handle))
              (should (plist-get info :capture))
              (should (eq (plist-get info :pty-out) send))
              (should (eq (plist-get info :resize-function) resize))
              (should (eq (plist-get info :send-files-function) send-files))
              (should (ghostel--renderer-reload-session-guard-p info)))
            (with-current-buffer buffer
              (setq-local ghostel--term 'candidate-worker)
              (process-put pipe 'ghostel--stream-renderer-term
                           'candidate-worker)
              (let ((info (ghostel--renderer-reload-session-info buffer)))
                (should (eq (plist-get info :kind) :stream))
                (should (eq (plist-get info :worker) 'source-worker))
                (should (eq (plist-get info :transport) 'stream-handle))
                (should-not (plist-get info :capture))
                (should (ghostel--renderer-reload-session-guard-p info))
                (process-put pipe 'ghostel--connection-handle 'different-handle)
                (should-not (ghostel--renderer-reload-session-guard-p info)))))
          (cl-letf (((symbol-function 'ghostel--connection-close) #'ignore))
            (ghostel--connection-close-pipe pipe nil nil))
          (should-not (process-get pipe 'ghostel--event-term))
          (should-not (process-get pipe 'ghostel--stream-renderer-term))
          (should-not (process-get pipe 'ghostel--connection-handle)))
      (when (and pipe (process-live-p pipe))
        (delete-process pipe))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(ert-deftest ghostel-test-terminal-stream-reload-commit-preserves-stream-routing ()
  "Stream commit swaps the renderer without changing bridged callbacks or pipe."
  (let ((buffer (generate-new-buffer " *ghostel-stream-reload-commit*"))
        pipe
        (send (lambda (_bytes) nil))
        (resize (lambda (_size) nil))
        (send-files (lambda (_files) nil))
        (commit-term nil)
        (commit-box nil)
        (plan nil))
    (unwind-protect
        (progn
          (setq pipe (make-pipe-process
                      :name "ghostel-stream-reload-commit"
                      :buffer buffer
                      :noquery t
                      :sentinel #'ignore))
          (process-put pipe 'ghostel--connection-handle 'stream-handle)
          (process-put pipe 'ghostel--event-term 'source-worker)
          (process-put pipe 'ghostel--stream-renderer-term 'source-worker)
          (with-current-buffer buffer
            (setq-local ghostel--process nil
                        ghostel--term 'source-worker
                        ghostel--native-transport-term nil
                        ghostel--terminal-stream-process pipe
                        ghostel--pty-out-function send
                        ghostel--resize-function resize
                        ghostel--send-files-function send-files))
          (setq plan
                (list :kind :stream
                      :snapshot '("bytes" 24 80 8 16 1 dark)
                      :settings (list :max-scrollback 100
                                      :kitty-storage-limit 0
                                      :kitty-mediums nil
                                      :bold-color nil
                                      :xtversion nil)
                      :buffer buffer
                      :pipe pipe
                      :pid nil
                      :term 'source-worker
                      :old-transport nil
                      :transport 'stream-handle
                      :capture t
                      :pty-out send
                      :resize-function resize
                      :send-files-function send-files
                      :cancel-function #'ignore
                      :captured t
                      :committed nil))
          (cl-letf (((symbol-function 'ghostel--new)
                     (lambda (&rest _) 'candidate-worker))
                    ((symbol-function 'ghostel--native-handoff-version-p)
                     (lambda (_term) t))
                    ((symbol-function 'ghostel--handoff-restore)
                     (lambda (&rest _) t))
                    ((symbol-function 'ghostel--handoff-target)
                     (lambda (_term) 'target-box))
                    ((symbol-function 'ghostel--handoff-commit)
                     (lambda (term box)
                       (setq commit-term term
                             commit-box box)
                       t))
                    ((symbol-function 'ghostel--renderer-reload-session-guard-p)
                     (lambda (_plan) t))
                    ((symbol-function 'ghostel--renderer-reload-local-state)
                     (lambda (_scratch) '(nil nil nil 24 80 '(80 . 24))))
                    ((symbol-function 'ghostel--renderer-reload-after-swap)
                     #'ignore))
            (should-not (ghostel--renderer-reload-one plan))
            (should (eq commit-term 'stream-handle))
            (should (eq commit-box 'target-box))
            (with-current-buffer buffer
              (should (eq ghostel--term 'candidate-worker))
              (should-not ghostel--native-transport-term)
              (should (eq ghostel--pty-out-function send))
              (should (eq ghostel--resize-function resize))
              (should (eq ghostel--send-files-function send-files))
              (should (eq ghostel--terminal-stream-process pipe))
              (should (eq (process-get pipe 'ghostel--event-term)
                          'source-worker))
              (should (eq (process-get pipe 'ghostel--stream-renderer-term)
                          'candidate-worker)))))
      (when (and pipe (process-live-p pipe))
        (delete-process pipe))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(ert-deftest ghostel-test-native-terminal-stream-orders-resize-and-resume ()
  "Native ingress applies the snapshot suffix and ordered controls before EOF."
  :tags '(native)
  (ghostel-test--terminal-stream-orders-resize-and-resume nil nil))

(ert-deftest ghostel-test-fed-terminal-stream-orders-resize-and-resume ()
  "Emacs-owned sockets apply queued native input before reporting a safe offset."
  :tags '(native)
  (ghostel-test--terminal-stream-orders-resize-and-resume t nil))

(ert-deftest ghostel-test-native-terminal-stream-reload-direct ()
  "Reload preserves direct native stream ingress and renderer continuity."
  :tags '(native)
  (ghostel-test--terminal-stream-orders-resize-and-resume nil t))

(ert-deftest ghostel-test-native-terminal-stream-reload-fed ()
  "Reload preserves fed socket stream ingress and renderer continuity."
  :tags '(native)
  (ghostel-test--terminal-stream-orders-resize-and-resume t t))

(provide 'ghostel-terminal-stream-test)
;;; ghostel-terminal-stream-test.el ends here
