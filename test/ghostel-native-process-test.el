;;; ghostel-native-process-test.el --- Tests for ghostel: native process -*- lexical-binding: t; -*-

;;; Commentary:

;; Native PTY lifetimes, wakeups, and event batch delivery.

;;; Code:

(require 'ghostel-test-helpers)

(defvar ghostel-test-native-process--events nil
  "Events recorded by native process unit-test callbacks.")

(defvar ghostel-test-native-process--evil nil
  "Non-nil if a native process quoting test evaluates injected Lisp.")

(defun ghostel-test-native-process--record (&rest args)
  "Record ARGS for native process event-filter tests."
  (push args ghostel-test-native-process--events))

(defun ghostel-test-native-process--with-events-filter (fn)
  "Call FN with a pipe whose process buffer differs from the current buffer.
FN receives the pipe, its process buffer, and a thunk returning the redraw
invalidation count."
  (let ((buffer (generate-new-buffer " *ghostel-test-events-filter*"))
        (caller (generate-new-buffer " *ghostel-test-events-caller*"))
        pipe)
    (unwind-protect
        (progn
          (setq pipe (make-pipe-process
                      :name "ghostel-test-events"
                      :buffer buffer
                      :noquery t))
          (process-put pipe 'ghostel--connection-handle 'test-handle)
          (process-put pipe 'ghostel--connection-kind :pty)
          (let ((ghostel-test-native-process--events nil)
                (invalidations 0))
            (cl-letf (((symbol-function 'ghostel--invalidate)
                       (lambda () (cl-incf invalidations))))
              (with-current-buffer caller
                (funcall fn pipe buffer
                         (lambda () invalidations))))))
      (when (and pipe (process-live-p pipe))
        (delete-process pipe))
      (when (buffer-live-p caller)
        (kill-buffer caller))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(defun ghostel-test-native-process--command-output (command &optional spawn-wrapper)
  "Spawn COMMAND through the native primitive and return its output.
COMMAND is an argv list.  SPAWN-WRAPPER, when non-nil, is called with
and should call the zero-argument spawn function under any dynamic
bindings needed by the test.  A held COMMAND (one that prints
`ghostel-test--held-marker' and then reads a line) is released with a
newline once the marker is on screen."
  (ghostel-test--with-terminal-buffer (buf _term 200 32767 2000000)
    (let* ((exit-status nil)
           (pipe (make-pipe-process
                  :name "ghostel-native-command-test"
                  :buffer (current-buffer)
                  ;; The event filter records the reaper status
                  ;; before deleting the pipe.
                  :filter (lambda (pipe output)
                            (ghostel--events-filter pipe output)
                            (setq exit-status
                                  (process-get pipe 'ghostel--exit-status)))
                  :noquery t :sentinel #'ghostel--native-event-sentinel)))
      (unwind-protect
          (progn
            (let ((spawn (lambda ()
                           (let ((handle (ghostel--open-connection
                                          ghostel--term pipe (list :pty command) :raw nil)))
                             (process-put pipe 'ghostel--connection-kind :pty)
                             (process-put pipe 'ghostel--connection-handle handle)
                             (process-put pipe 'ghostel--native-pid
                                          (ghostel--native-child-pid handle))))))
              (if spawn-wrapper
                  (funcall spawn-wrapper spawn)
                (funcall spawn)))
            (ghostel-test--wait-until
             (lambda ()
               (or (not (process-live-p pipe))
                   (string-match-p ghostel-test--held-marker
                                   (ghostel-test--terminal-text buf))))
             pipe 5)
            (when (process-live-p pipe)
              (ghostel--write-pty ghostel--term "\n"))
            (ghostel-test--wait-until
             (lambda () (not (process-live-p pipe))) pipe 5)
            (should (eq (current-buffer) buf))
            (let ((text (ghostel-test--terminal-text)))
              (when (string-empty-p text)
                (ert-fail (format "%s produced no output (exit status %s)"
                                  command exit-status)))
              text))
        (when-let* ((handle (process-get pipe 'ghostel--connection-handle)))
          (ghostel--terminate-native-child handle))
        (when (process-live-p pipe)
          (delete-process pipe))))))

(ert-deftest ghostel-test-native-process-exits-with-background-job ()
  "Shell exit runs the sentinel without waiting for a background job's PTY."
  :tags '(native posix)
  (skip-unless (ghostel-test--posix-p))
  (skip-unless (executable-find "bash"))
  (let* ((bash (executable-find "bash"))
         (ghostel-use-native-pty t)
         (ghostel-kill-buffer-on-exit nil)
         (directory (make-temp-file "ghostel-native-job-" t))
         (pid-file (expand-file-name "pid" directory))
         (buffer (generate-new-buffer " *ghostel-native-job*"))
         process background-pid exit-event final-output)
    (unwind-protect
        (with-current-buffer buffer
          (setq process
                (ghostel-exec
                 buffer bash
                 (list "--noprofile" "--norc" "-c"
                       (concat "set -m; sleep 300 & "
                               "printf '%s\\n' \"$!\" > \"$1\"; "
                               "printf 'GHOSTEL_READY\\n'; read x; "
                               "printf 'GHOSTEL_FINAL_OUT\\n'; "
                               "printf 'GHOSTEL_FINAL_ERR\\n' >&2; exit 23")
                       "ghostel-test" pid-file)))
          (add-hook 'ghostel-exit-functions
                    (lambda (_buffer event)
                      (setq exit-event event
                            final-output (buffer-string)))
                    nil t)
          (ghostel-test--wait-for-text "GHOSTEL_READY" process 5)
          (setq background-pid
                (with-temp-buffer
                  (insert-file-contents pid-file)
                  (string-to-number (buffer-string))))
          (should (> background-pid 0))
          (ghostel--write-pty ghostel--term "\n")
          (ghostel-test--wait-until (lambda () exit-event) process 5)
          (should (equal exit-event "exited abnormally with code 23\n"))
          (should (= (process-get process 'ghostel--exit-status) 23))
          (should (zerop (signal-process background-pid 0)))
          (should (string-match-p "GHOSTEL_FINAL_OUT" final-output))
          (should (string-match-p "GHOSTEL_FINAL_ERR" final-output)))
      (when (file-exists-p pid-file)
        (unless background-pid
          (setq background-pid
                (with-temp-buffer
                  (insert-file-contents pid-file)
                  (string-to-number (buffer-string)))))
        (when (> background-pid 0)
          (ignore-errors (signal-process background-pid 'KILL))))
      (ghostel-test--cleanup-exec-buffer buffer)
      (delete-directory directory t))))

(ert-deftest ghostel-test-native-process-waits-for-exit-after-pty-closes ()
  "PTY closure does not report an exit status before the child actually exits."
  :tags '(native posix)
  (skip-unless (ghostel-test--posix-p))
  (let* ((ghostel-use-native-pty t)
         (ghostel-kill-buffer-on-exit nil)
         (directory (make-temp-file "ghostel-native-closed-" t))
         (closed (expand-file-name "closed" directory))
         (release (expand-file-name "release" directory))
         (script
          (string-join
           '("import os, pathlib, resource, signal, sys, time"
             "closed, release = map(pathlib.Path, sys.argv[1:])"
             "signal.signal(signal.SIGHUP, signal.SIG_IGN)"
             "print('GHOSTEL_READY', flush=True)"
             "sys.stdin.readline()"
             ;; Close inherited PTY descriptors too, not just stdin/out/err.
             "os.closerange(0, resource.getrlimit(resource.RLIMIT_NOFILE)[0])"
             "closed.touch()"
             "while not release.exists():"
             "    time.sleep(0.01)"
             "os._exit(37)")
           "\n")))
    (unwind-protect
        (ghostel-test--with-exec-buffer
         (buffer process (ghostel-test--python)
                 (list "-u" "-c" script closed release))
         (ghostel-test--wait-for-text "GHOSTEL_READY" process 5)
         (ghostel--write-pty ghostel--term "\n")
         (ghostel-test--wait-until (lambda () (file-exists-p closed)) process 5)
         (accept-process-output process 0.2)
         (should (process-live-p process))
         (should-not (process-get process 'ghostel--exit-status))
         (write-region "" nil release nil 'silent)
         (ghostel-test--wait-until
          (lambda () (not (process-live-p process))) process 5)
         (should (= (process-get process 'ghostel--exit-status) 37)))
      (delete-directory directory t))))

(ert-deftest ghostel-test-native-process-exit-hook-kills-children ()
  "Emacs exit terminates native children through their handles."
  (let (terminated)
    (cl-letf (((symbol-function 'process-list)
               (lambda () '(pipe-a unrelated pipe-b)))
              ((symbol-function 'process-get)
               (lambda (process property)
                 (pcase property
                   ('ghostel--connection-kind (unless (eq process 'unrelated) :pty))
                   ('ghostel--connection-handle
                    (pcase process
                      ('pipe-a 'child-a)
                      ('pipe-b 'child-b))))))
              ((symbol-function 'ghostel--terminate-native-child)
               (lambda (child) (push child terminated))))
      (ghostel--kill-native-processes-on-exit)
      (should (equal (nreverse terminated) '(child-a child-b))))))

(ert-deftest ghostel-test-native-process-sentinel ()
  "Report exit status and release the child even if termination fails."
  (pcase-dolist (`(,status ,expected)
                 '((nil "closed\n")
                   (0 "finished\n")
                   (23 "exited abnormally with code 23\n")))
    (dolist (fail '(nil t))
      (let ((pipe (make-pipe-process :name "ghostel-sentinel" :noquery t))
            terminated exit-event)
        (unwind-protect
            (cl-letf (((symbol-function 'ghostel--terminate-native-child)
                       (lambda (child)
                         (push child terminated)
                         (when fail (error "Termination denied"))))
                      ((symbol-function 'ghostel--sentinel)
                       (lambda (_process event) (setq exit-event event))))
              (process-put pipe 'ghostel--connection-kind :pty)
              (process-put pipe 'ghostel--connection-handle 'child)
              (process-put pipe 'ghostel--native-pid 23)
              (if status
                  (ghostel--native-event pipe :pty-exit 23 status)
                (ghostel--connection-finish pipe nil "closed\n"))
              (should (equal terminated '(child)))
              (should-not (process-get pipe 'ghostel--connection-handle))
              (should (equal exit-event expected)))
          (delete-process pipe))))))

(ert-deftest ghostel-test-native-process-spawn-failure-closes-pipe ()
  "A native spawn error propagates after closing the event pipe."
  (with-temp-buffer
    (ghostel-mode)
    (let ((ghostel--term 'test-term) pipe)
      (unwind-protect
          (cl-letf (((symbol-function 'ghostel--open-connection)
                     (lambda (_term process _endpoint _framing _control)
                       (setq pipe process)
                       (error "Native spawn failed"))))
            (should-error (ghostel--spawn-via-native '("test")))
            (should (processp pipe))
            (should-not (process-live-p pipe)))
        (when (and pipe (process-live-p pipe)) (delete-process pipe))))))

(ert-deftest ghostel-test-native-process-child-handle-survives-buffer-kill ()
  "A retained handle can terminate an HUP-ignoring child after buffer cleanup."
  :tags '(native posix)
  (skip-unless (ghostel-test--posix-p))
  (let ((ghostel-use-native-pty t))
    (ghostel-test--with-exec-buffer
        (buffer process "/bin/sh"
                '("-c" "trap '' HUP; printf GHOSTEL_READY; while :; do sleep 1; done"))
      (ghostel-test--wait-for-text "GHOSTEL_READY" process 5)
      (let ((child (process-get process 'ghostel--connection-handle)))
        (should child)
        (unwind-protect
            (progn
              (kill-buffer buffer)
              (garbage-collect)
              (should (process-live-p process))
              (should (eq child (process-get process 'ghostel--connection-handle)))
              (ghostel--terminate-native-child child)
              (ghostel-test--wait-until
               (lambda () (not (process-live-p process))) process 5)
              (should (= (process-get process 'ghostel--exit-status) 137))
              ;; Retaining the handle longer than the backend is also safe.
              (ghostel--terminate-native-child child))
          (ghostel--terminate-native-child child))))))

(ert-deftest ghostel-test-native-process-terminate-through-child-handle ()
  "A retained child handle terminates a live process and tolerates later calls."
  :tags '(native)
  (let ((ghostel-use-native-pty t))
    (ghostel-test--with-raw-echo-buffer (buffer process)
      (let* ((child (process-get process 'ghostel--connection-handle))
	     (pid (ghostel--native-child-pid child)))
	(should (> pid 0))
	(ghostel--terminate-native-child child)
	(ghostel-test--wait-until
	 (lambda () (not (process-live-p process))) process 5)
	(should (= (process-get process 'ghostel--exit-status)
		   (if (ghostel-test--windows-p) 9 137)))
	(should-not (process-get process 'ghostel--connection-handle))
	(garbage-collect)
        (should (= pid (ghostel--native-child-pid child)))
	(ghostel--terminate-native-child child)))))

(ert-deftest ghostel-test-native-kill-buffer-hook-stops-the-connection ()
  "Native `kill-buffer' detaches the wake pipe and closes its own handle."
  (let ((buffer (generate-new-buffer " *ghostel-test-native-cleanup*"))
        pipe cleaned)
    (unwind-protect
        (with-current-buffer buffer
          (setq pipe (ghostel-test--dummy-process "ghostel-live-pipe" buffer))
          (let ((ghostel--process pipe))
            (process-put pipe 'ghostel--connection-kind :pty)
            (process-put pipe 'ghostel--connection-handle 'handle)
            (cl-letf (((symbol-function 'ghostel--connection-close)
                       (lambda (handle _status _reason) (setq cleaned handle))))
              (ghostel--kill-native-process-hook))
            (should (eq cleaned 'handle))
            (should-not (process-buffer pipe))
            (should (process-live-p pipe))))
      (when (processp pipe) (delete-process pipe))
      (kill-buffer buffer))))

(ert-deftest ghostel-test-native-kill-buffer-hook-ignores-closed-connection ()
  "A lingering `kill-buffer-hook' does not close an already reaped PTY."
  (let ((buffer (generate-new-buffer " *ghostel-test-native-nil-term*"))
        called)
    (unwind-protect
        (with-current-buffer buffer
          (cl-letf (((symbol-function 'ghostel--connection-close)
                     (lambda (&rest _) (setq called t))))
            (ghostel--kill-native-process-hook))
          (should-not called))
      (kill-buffer buffer))))

(ert-deftest ghostel-test-native-event-pipe-is-wake-only ()
  "Bytes on a native event pipe do not contain callbacks."
  (ghostel-test-native-process--with-events-filter
   (lambda (pipe _buffer _invalidations)
     (process-put pipe 'ghostel--connection-handle nil)
     (ghostel--events-filter pipe "(ghostel-test-native-process--record \"old\")")
     (should-not ghostel-test-native-process--events))))

(ert-deftest ghostel-test-native-event-batch-delivers-multiple-events ()
  "A native PTY batch delivers multiple events and invalidates once."
  (ghostel-test-native-process--with-events-filter
   (lambda (proc _buffer invalidations)
     (ghostel--native-event
      proc :batch
      "(ghostel-test-native-process--record \"one\")(ghostel-test-native-process--record \"two\" 2)")
     (should (equal '(("two" 2) ("one")) ghostel-test-native-process--events))
     (should (= 1 (funcall invalidations))))))

(ert-deftest ghostel-test-native-event-batch-keeps-later-events-on-error ()
  "A signalling event is logged but does not abort the rest of the batch."
  (ghostel-test-native-process--with-events-filter
   (lambda (proc _buffer invalidations)
     (ghostel--native-event proc :batch
      (concat "(ghostel-test-native-process--record \"before\")"
              "(error \"boom\")"
              "(ghostel-test-native-process--record \"after\")"))
     (should (equal '(("after") ("before")) ghostel-test-native-process--events))
     (should (= 1 (funcall invalidations))))))

(ert-deftest ghostel-test-native-process-decodes-windows-unibyte-inputs ()
  "Native spawn decodes Windows unibyte process inputs with the ANSI code page."
  :tags '(native windows)
  (skip-unless (ghostel-test--windows-p))
  (let* ((python (ghostel-test--python))
         (acp-coding-system
          (or (coding-system-from-name (format "cp%d" w32-ansi-code-page))
              (ert-fail (format "No coding system for Windows code page %d"
                                w32-ansi-code-page))))
         (unicode-value
          (or (cl-find-if
               (lambda (candidate)
                 (let ((bytes (encode-coding-string candidate acp-coding-system)))
                   (and (not (multibyte-string-p bytes))
                        (seq-some (lambda (char) (> char 127)) bytes)
                        (equal candidate
                               (decode-coding-string bytes acp-coding-system)))))
               '("â" "Ž" "Ж" "Ω" "İ" "א" "ا" "ก" "あ" "中" "한" "€"))
              (ert-fail (format "No non-ASCII fixture for Windows code page %d"
                                w32-ansi-code-page))))
         (unibyte-value
          (encode-coding-string unicode-value acp-coding-system))
         (unicode-directory
          (file-name-as-directory
           (make-temp-file
            (expand-file-name (format "ghostel-%s-" unicode-value)
                              temporary-file-directory)
            t)))
         (unibyte-directory
          (encode-coding-string unicode-directory acp-coding-system))
         (environment-entry (concat "GHOSTEL_ACP_TEST=" unibyte-value))
         (script
          (concat
           "import os, sys\n"
           "ok = (sys.argv[1] == sys.argv[2] and "
           "os.environ.get('GHOSTEL_ACP_TEST') == sys.argv[2] and "
           "os.path.normcase(os.getcwd()) == os.path.normcase(sys.argv[3]))\n"
           "print('GHOSTEL_ACP_OK' if ok else 'GHOSTEL_ACP_BAD')\n")))
    (unwind-protect
        (progn
          (let* ((process-environment
                  (cons environment-entry
                        (ghostel-test--base-process-environment)))
                 (default-directory (ghostel-test--temp-directory))
                 (text
                  (ghostel-test-native-process--command-output
                   (list python "-c" script unibyte-value unicode-value
                         (directory-file-name unicode-directory))
                   (lambda (spawn)
                     (cl-letf (((symbol-function 'expand-file-name)
                                (lambda (&rest _) unibyte-directory)))
                       (funcall spawn))))))
            (should (ghostel-test--terminal-text-line-p "GHOSTEL_ACP_OK" text))))
      (delete-directory unicode-directory t))))

(ert-deftest ghostel-test-native-process-adds-display-for-graphical-frame ()
  "Native env builder mirrors Emacs' DISPLAY fallback for graphical frames."
  :tags '(native)
  (let ((env-command (ghostel-test--env-command)))
    (let* ((process-environment (append '("DISPLAY_FOO=1")
                                        (ghostel-test--base-process-environment)))
           (default-directory (ghostel-test--temp-directory))
           (text (ghostel-test-native-process--command-output
                  env-command
                  (lambda (spawn)
                    (cl-letf (((symbol-function 'display-graphic-p)
                               (lambda (&optional _display) t))
                              ((symbol-function 'getenv)
                               (lambda (variable &optional _frame)
                                 (and (string= variable "DISPLAY") ":99"))))
                      (funcall spawn))))))
      (should (ghostel-test--terminal-text-line-p "DISPLAY=:99" text))
      (should (ghostel-test--terminal-text-line-p "DISPLAY_FOO=1" text)))))

(ert-deftest ghostel-test-native-process-does-not-add-display-for-terminal-frame ()
  "Native env builder does not synthesize DISPLAY for non-graphical frames."
  :tags '(native)
  (let ((env-command (ghostel-test--env-command)))
    (let* ((process-environment (ghostel-test--base-process-environment))
           (default-directory (ghostel-test--temp-directory))
           (text (ghostel-test-native-process--command-output
                  env-command
                  (lambda (spawn)
                    (cl-letf (((symbol-function 'display-graphic-p)
                               (lambda (&optional _display) nil))
                              ((symbol-function 'getenv)
                               (lambda (variable &optional _frame)
                                 (and (string= variable "DISPLAY") ":99"))))
                      (funcall spawn))))))
      (should-not (ghostel-test--terminal-text-line-prefix-p "DISPLAY=" text)))))

(ert-deftest ghostel-test-native-process-env-first-entry-wins ()
  "Native env builder follows `process-environment' first-entry semantics."
  :tags '(native)
  (let ((env-command (ghostel-test--env-command)))
    (let* ((process-environment (append '("GHOSTEL_ENV_TEST_UNSET"
                                          "GHOSTEL_ENV_TEST_UNSET=later"
                                          "GHOSTEL_ENV_TEST_DUP=first"
                                          "GHOSTEL_ENV_TEST_DUP=later")
                                        (ghostel-test--base-process-environment)))
           (default-directory (ghostel-test--temp-directory))
           (text (ghostel-test-native-process--command-output env-command)))
      (should-not (ghostel-test--terminal-text-line-prefix-p
                   "GHOSTEL_ENV_TEST_UNSET=" text))
      (should (ghostel-test--terminal-text-line-p
               "GHOSTEL_ENV_TEST_DUP=first" text))
      (should-not (ghostel-test--terminal-text-line-p
                   "GHOSTEL_ENV_TEST_DUP=later" text)))))

(ert-deftest ghostel-test-native-process-display-unset-suppresses-fallback ()
  "A bare DISPLAY entry suppresses graphical DISPLAY fallback."
  :tags '(native)
  (let ((env-command (ghostel-test--env-command)))
    (let* ((process-environment (cons "DISPLAY"
                                      (ghostel-test--base-process-environment)))
           (default-directory (ghostel-test--temp-directory))
           (text (ghostel-test-native-process--command-output
                  env-command
                  (lambda (spawn)
                    (cl-letf (((symbol-function 'display-graphic-p)
                               (lambda (&optional _display) t))
                              ((symbol-function 'getenv)
                               (lambda (variable &optional _frame)
                                 (and (string= variable "DISPLAY") ":99"))))
                      (funcall spawn))))))
      (should-not (ghostel-test--terminal-text-line-prefix-p "DISPLAY=" text)))))

(ert-deftest ghostel-test-native-process-lisp-string-quoting ()
  "Native process event strings do not escape Lisp quoting."
  :tags '(native)
  (let ((ghostel-use-native-pty t)
        (ghostel-test-native-process--evil nil)
        (titles nil)
        (payloads '("plain title"
                    "quoted \") (setq ghostel-test-native-process--evil 'quote) (\" title"
                    "backslash \\\") (setq ghostel-test-native-process--evil 'backslash) (\" title"
                    "newline\n\")\n(setq ghostel-test-native-process--evil 'newline)\n(\" title")))
    (ghostel-test--with-raw-echo-buffer (buf proc)
      (should ghostel--process)
      (cl-letf (((symbol-function 'ghostel--set-title)
                 (lambda (title) (push title titles))))
        (dolist (payload payloads)
          (ghostel--write-pty ghostel--term (concat "\e]2;" payload "\e\\")))
        (ghostel-test--wait-until
         (lambda () (>= (length titles) (length payloads)))
         proc 5)
        (should-not ghostel-test-native-process--evil)
        (should (equal (mapcar (lambda (title)
                                 (replace-regexp-in-string "\n" "" title))
                               payloads)
                       (reverse titles)))))))

(defun ghostel-test-native-process--event-backpressure ()
  "Check terminal access and teardown before Emacs drains a large event batch."
  (ghostel-test--with-terminal-buffer (buf term 24 80 1000)
    (let* ((directory (make-temp-file "ghostel-native-events-" t))
           (ready (expand-file-name "ready" directory))
           (script (string-join
                    '("import pathlib, sys"
                      "sys.path.insert(0, sys.argv[1])"
                      "from pty_setup import set_raw_stdio, write_all"
                      "set_raw_stdio()"
                      "write_all(b'\\x1b]52;c;' + b'm' * (512 * 1024) + b'\\x1b\\\\')"
                      "pathlib.Path(sys.argv[2]).touch()")
                    "\n"))
           wakes batches
           (pipe (make-pipe-process
                  :name "ghostel-native-events" :buffer buf :noquery t
                  :sentinel #'ghostel--native-event-sentinel
                  :filter (lambda (process output)
                            (push output wakes)
                            (ghostel--events-filter process output)))))
      (unwind-protect
          (progn
            (let ((handle
                   (ghostel--open-connection
                    term pipe (list :pty (list (ghostel-test--python) "-u" "-c" script
                                              (ghostel-test--fixture-directory) ready))
                    :raw nil)))
              (process-put pipe 'ghostel--connection-kind :pty)
              (process-put pipe 'ghostel--connection-handle handle)
              (process-put pipe 'ghostel--native-pid
                           (ghostel--native-child-pid handle)))
            ;; Busy-wait: sleeping or accepting output would drain the pipe.
            (let ((deadline (+ (float-time) (* 5 ghostel-test--timeout-scale))))
              (while (and (not (file-exists-p ready)) (< (float-time) deadline))))
            (should (file-exists-p ready))
            (let ((deadline (+ (float-time) 0.5)))
              (while (< (float-time) deadline)))

            ;; Both operations must return before Emacs reads any events.
            (ghostel--focus-event term t)
            (setq-local ghostel--process pipe ghostel-query-before-killing nil)
            (add-hook 'kill-buffer-hook #'ghostel--kill-native-process-hook nil t)
            (kill-buffer buf)
            (should-not (buffer-live-p buf))
            (should-not (process-buffer pipe))
            (should (process-live-p pipe))

            ;; Resume draining: the complete OSC event must precede the status.
            (let ((dispatch (symbol-function 'ghostel--native-event)))
              (cl-letf (((symbol-function 'ghostel--native-event)
                         (lambda (process kind &optional first second)
                           (when (and (eq process pipe) (eq kind :batch))
                             (push first batches))
                           (funcall dispatch process kind first second))))
                (ghostel-test--wait-until
                 (lambda () (not (process-live-p pipe))) pipe 5)))
            (should (integerp (process-get pipe 'ghostel--exit-status)))
            (should (cl-every (lambda (wake) (string-match-p "\\`!+\\'" wake)) wakes))
            (should (string-search
                     (concat "(ghostel--osc52-handle \"c\" \""
                             (make-string (* 512 1024) ?m) "\")")
                     (apply #'concat (nreverse batches)))))
        (when-let* ((child (process-get pipe 'ghostel--connection-handle)))
          (ghostel--terminate-native-child child))
        (when (process-live-p pipe) (delete-process pipe))
        (ghostel--kill-native-process term)
        (delete-directory directory t)))))

(ert-deftest ghostel-test-native-process-event-pipe-backpressure ()
  "A pending native event batch cannot deadlock teardown or lose exit status."
  :tags '(native)
  ;; An Emacs timer cannot interrupt a native mutex wait. Keep the timeout
  ;; in a separate Emacs so a regression fails instead of hanging the suite.
  (let* ((output (generate-new-buffer " *ghostel-native-events-output*"))
         (process
          (make-process
           :name "ghostel-native-events-emacs" :buffer output
           :connection-type 'pipe :noquery t :sentinel #'ignore
           :command
           (list (expand-file-name invocation-name invocation-directory)
                 "--batch" "-Q"
                 "--eval" (prin1-to-string
                           `(setq load-path ',load-path
                                  load-prefer-newer t
                                  ghostel-module-directory
                                  ,(ghostel--effective-module-dir)))
                 "-l" (locate-library "ghostel-native-process-test")
                 "-f" "ghostel-test-native-process--event-backpressure"))))
    (unwind-protect
        (progn
          (ghostel-test--wait-until
           (lambda () (not (process-live-p process))) process 20)
          (ert-info ((with-current-buffer output (buffer-string)))
            (should (= (process-exit-status process) 0))))
      (when (process-live-p process) (delete-process process))
      (kill-buffer output))))


(ert-deftest ghostel-test-spawn-process-suppresses-built-in-process-resize ()
  "`ghostel--spawn-process' leaves resizing to `ghostel--adjust-size'."
  (let ((pipe nil))
    (unwind-protect
        (ghostel-test--without-subr-trampolines
          (cl-letf (((symbol-function 'ghostel--resolve-local-executable)
                     #'identity)
                    ((symbol-function 'ghostel--spawn-via-native)
                     (lambda (&rest _)
                       (setq pipe (make-pipe-process
                                   :name "ghostel-native-process"
                                   :buffer (current-buffer)
                                   :noquery t))))
                    ((symbol-function 'signal-process)
                     #'ignore)
                    ((symbol-function 'ghostel--kill-native-process)
                     #'ignore))
            (with-temp-buffer
              (let ((ghostel-use-native-pty t)
                    (system-type 'gnu/linux))
                (let ((process (ghostel--spawn-process
                                "sh" nil nil)))
                  (should (eq pipe process)))
                (should (process-live-p pipe))
                (should (eq (process-get pipe 'adjust-window-size-function)
                            #'ignore))))))
      (when (and pipe (process-live-p pipe))
        (set-process-sentinel pipe #'ignore)
        (delete-process pipe)))))

(ert-deftest ghostel-test-spawn-via-native-marks-event-pipe ()
  "`ghostel--spawn-via-native' marks its event pipe as native PTY transport."
  (let ((pipe nil))
    (unwind-protect
        (with-temp-buffer
          (ghostel-mode)
          (let ((child 'fake-child)
                (ghostel--term 'fake-term)
                (ghostel--pid nil))
            (cl-letf (((symbol-function 'user-ptrp)
                       (lambda (handle) (eq handle child)))
                      ((symbol-function 'ghostel--open-connection)
                       (lambda (term process endpoint _framing _control)
                         (should (eq term 'fake-term))
                         (should (equal endpoint '(:pty ("cmd.exe"))))
                         (setq pipe process)
                         child))
                      ((symbol-function 'ghostel--native-child-pid)
                       (lambda (handle)
                         (should (eq handle child))
                         1234))
                      ((symbol-function 'ghostel--connection-close) #'ignore))
              (let ((process (ghostel--spawn-via-native '("cmd.exe"))))
                (should (eq process pipe))
                (should (eq (process-get process 'ghostel--connection-kind) :pty))
                (should (eq (process-get process 'ghostel--connection-handle) child))
                (should (equal (process-get process 'ghostel--native-pid) 1234))
                (should (equal ghostel--pid 1234))
                (ghostel-connection-close
                 (process-get process 'ghostel--connection-token))))))
      (when (and pipe (process-live-p pipe))
        (set-process-sentinel pipe #'ignore)
        (delete-process pipe)))))

(ert-deftest ghostel-test-native-connection-open-pty-entry ()
  "The common native opener and sender run a PTY without a stream worker."
  :tags '(native)
  (let ((ghostel-kill-buffer-on-exit nil))
    (ghostel-test--with-terminal-buffer (buf term 24 80 1000)
      (let* ((pipe (make-pipe-process
                    :name "ghostel-native-connection-pty"
                    :buffer buf
                    :coding 'binary
                    :filter #'ghostel--events-filter
                    :sentinel #'ghostel--native-event-sentinel
                    :noquery t))
             (script
              "import sys; print('GHOSTEL_CONNECTION_PTY_READY', flush=True); line=sys.stdin.readline(); print('GHOSTEL_CONNECTION_PTY_REPLY=' + line.rstrip(), flush=True)")
             handle pid)
        (unwind-protect
            (progn
              (setq handle
                    (ghostel--open-connection
                     term pipe (list :pty (list (ghostel-test--python) "-u" "-c" script))
                     :raw nil))
              (should (user-ptrp handle))
              (setq pid (ghostel--native-child-pid handle))
              (should (> pid 0))
              (process-put pipe 'ghostel--connection-handle handle)
              (process-put pipe 'ghostel--connection-kind :pty)
              (process-put pipe 'ghostel--native-pid pid)
              (setq ghostel--process pipe
                    ghostel--pid pid)
              (should-not ghostel--terminal-stream-process)
              (should-not (process-get pipe 'ghostel--stream-renderer-term))
              (should-error
               (ghostel--open-connection
                term pipe (list :pty (list (ghostel-test--python) "-u" "-c" "raise SystemExit(0)"))
                :raw nil))

              (ghostel-test--wait-for-text "GHOSTEL_CONNECTION_PTY_READY" pipe 5)
              (should-error (ghostel--connection-feed handle "not PTY input"))
              (should
               (ghostel--connection-send
                handle 2 (concat "connection-pty-input"
                                 (if (ghostel-test--windows-p) "\r\n" "\n"))))
              (ghostel-test--wait-for-text
               "GHOSTEL_CONNECTION_PTY_REPLY=connection-pty-input" pipe 5)
              (ghostel-test--wait-until
               (lambda () (not (process-live-p pipe))) pipe 5)
              (should (= (process-get pipe 'ghostel--exit-status) 0)))
          (when handle (ignore-errors (ghostel--terminate-native-child handle)))
          (when (process-live-p pipe)
            (set-process-sentinel pipe #'ignore)
            (delete-process pipe)))))))

(ert-deftest ghostel-test-native-connection-open-pty-excludes-stream-and-invalid-input ()
  "The native PTY entry rejects streams, invalid handles, empty commands, and dead pipes."
  :tags '(native)
  (let ((ghostel-kill-buffer-on-exit nil))
    (ghostel-test--with-terminal-buffer (buf term 24 80 1000)
      (let (live-pipe closed-pipe stream-token)
        (unwind-protect
            (progn
              (setq live-pipe
                    (make-pipe-process
                     :name "ghostel-native-pty-invalid-live"
                     :buffer buf
                     :coding 'binary
                     :noquery t))
              (should-error
               (ghostel--open-connection nil live-pipe '(:pty ("python")) :raw nil))
              (should-error
               (ghostel--open-connection term live-pipe '(:pty nil) :raw nil))

              (setq closed-pipe
                    (make-pipe-process
                     :name "ghostel-native-pty-invalid-closed"
                     :buffer buf
                     :coding 'binary
                     :noquery t))
              (delete-process closed-pipe)
              (should-not (process-live-p closed-pipe))
              (should-error
               (ghostel--open-connection term closed-pipe '(:pty ("python")) :raw nil))

              (setq stream-token
                    (ghostel-open-connection :terminal buf :endpoint '(:fed)))
              (should (integerp stream-token))
              (should ghostel--terminal-stream-process)
              (should-error
               (ghostel--open-connection term live-pipe '(:pty ("python")) :raw nil))
              (ghostel-connection-close stream-token)
              (setq stream-token nil)
              (should-not ghostel--terminal-stream-process))
          (when (integerp stream-token)
            (ignore-errors (ghostel-connection-close stream-token)))
          (ignore-errors (ghostel--close-current-terminal-stream))
          (when (and live-pipe (process-live-p live-pipe))
            (set-process-sentinel live-pipe #'ignore)
            (delete-process live-pipe))
          (when (and closed-pipe (process-live-p closed-pipe))
            (set-process-sentinel closed-pipe #'ignore)
            (delete-process closed-pipe)))))))

(ert-deftest ghostel-test-native-generic-fed-terminal-entries ()
  "The common native feed orders VT, replies, resize, and close barriers."
  :tags '(native)
  (let ((ghostel-kill-buffer-on-exit nil))
    (ghostel-test--with-terminal-buffer (buf term 24 80 1000)
      (let* ((pipe (make-pipe-process
                    :name "ghostel-native-generic-terminal"
                    :buffer buf
                    :coding 'binary
                    :filter #'ghostel--events-filter
                    :sentinel #'ghostel--native-event-sentinel
                    :noquery t))
             replies handle resize-id snapshot-id fence-id)
        (unwind-protect
            (progn
              (setq ghostel--pty-out-function
                    (lambda (bytes) (push bytes replies)))
              (setq ghostel--terminal-stream-process pipe)
              (process-put pipe 'ghostel--connection-kind :generic)

              (setq handle (ghostel--open-connection term pipe '(:fed) :raw nil))
              (should (user-ptrp handle))
              (process-put pipe 'ghostel--connection-handle handle)
              (process-put pipe 'ghostel--connection-token 4242)
              (should-error
               (ghostel--open-connection term pipe '(:fed) :raw nil))

              (should (ghostel--connection-feed handle "\e[31"))
              (should (ghostel--connection-feed handle "mHello"))
              (ghostel-test--wait-for-text "Hello" pipe 5)

              (should (ghostel--connection-feed handle "\e["))
              (should (ghostel--connection-feed handle "6n"))
              (ghostel-test--wait-until
               (lambda () (member "\e[1;6R" replies)) pipe 5)

              (setq resize-id
                    (ghostel--connection-terminal-resize
                     handle 40 10 400 200))
              (should (integerp resize-id))
              (ghostel-test--wait-until
               (lambda () (equal '(40 . 10) (ghostel-terminal-size)))
               pipe 5)

              (setq snapshot-id
                    (ghostel--connection-terminal-snapshot handle t))
              (should (integerp snapshot-id))
              (should (eq t
                          (ghostel--connection-terminal-snapshot handle nil)))

              (setq fence-id
                    (ghostel--connection-terminal-fence handle 0))
              (should (integerp fence-id))
              (accept-process-output pipe 0.1)

              (should (ghostel--connection-close handle 1000 "native test close"))
              (ghostel-test--wait-until
               (lambda () (not (process-live-p pipe))) pipe 5)
              (should-not ghostel--terminal-stream-process))
          (ignore-errors
            (ghostel--connection-close handle nil))
          (when (process-live-p pipe)
            (set-process-sentinel pipe #'ignore)
            (delete-process pipe))
          (setq ghostel--terminal-stream-process nil))))))

(ert-deftest ghostel-test-native-generic-terminal-entry-invalids ()
  "Generic native terminal entries reject wrong handles and invalid configuration."
  :tags '(native)
  (let ((ghostel-kill-buffer-on-exit nil))
    (ghostel-test--with-terminal-buffer (buf term 24 80 1000)
      (let (live-pipe closed-pipe handle)
        (unwind-protect
            (progn
              (should-error
               (ghostel--open-connection
                nil '("pipe") '(:fed) :raw nil))
              (should-error
               (ghostel--open-connection
                term nil '(:invalid) :raw nil))

              (setq closed-pipe
                    (make-pipe-process
                     :name "ghostel-native-generic-terminal-closed"
                     :buffer buf
                     :coding 'binary
                     :noquery t))
              (delete-process closed-pipe)
              (should-not (process-live-p closed-pipe))
              (should-error
               (ghostel--open-connection
                term closed-pipe '(:fed) :raw nil))

              (setq live-pipe
                    (make-pipe-process
                     :name "ghostel-native-generic-terminal-invalid"
                     :buffer buf
                     :coding 'binary
                     :filter #'ghostel--events-filter
                     :sentinel #'ghostel--native-event-sentinel
                     :noquery t))
              (should-error
               (ghostel--open-connection
                term live-pipe '(:fed) '(:unknown) nil))
              (should-error
               (ghostel--open-connection
                term live-pipe '(:fed) :raw
                '(:delimited :start "\e_" :terminator nil)))

              (should-error
               (ghostel--open-connection
                term live-pipe '(:fed) :raw (lambda (&rest _))))
              (setq handle
                    (ghostel--open-connection
                     term live-pipe '(:fed) :raw nil))
              (should (user-ptrp handle))
              (process-put live-pipe 'ghostel--connection-kind :generic)
              (process-put live-pipe 'ghostel--connection-handle handle)
              (setq ghostel--terminal-stream-process live-pipe)

              (should-error
               (ghostel--open-connection
                term live-pipe '(:fed) :raw nil))
              (should-error
               (ghostel--connection-feed 'not-a-user-ptr "bytes"))
              (should-error
               (ghostel--connection-feed term "bytes"))
              (should-error
               (ghostel--connection-terminal-resize handle 0 10 0 0)))
          (ignore-errors
            (ghostel--connection-close handle nil))
          (when (and live-pipe (process-live-p live-pipe))
            (set-process-sentinel live-pipe #'ignore)
            (delete-process live-pipe))
          (when (and closed-pipe (process-live-p closed-pipe))
            (set-process-sentinel closed-pipe #'ignore)
            (delete-process closed-pipe))
          (setq ghostel--terminal-stream-process nil))))))

(ert-deftest ghostel-test-process-set-window-size-skips-native-pipe ()
  "`ghostel--process-set-window-size' does not resize native event pipes."
  (let ((pipe nil)
        (resize-args nil))
    (unwind-protect
        (progn
          (setq pipe (make-pipe-process
                      :name "ghostel-native-process"
                      :buffer (current-buffer)
                      :noquery t))
          (cl-letf (((symbol-function 'set-process-window-size)
                     (lambda (&rest args)
                       (setq resize-args args))))
            (process-put pipe 'ghostel--connection-kind :pty)
            (ghostel--process-set-window-size pipe 25 80)
            (should-not resize-args)
            (process-put pipe 'ghostel--connection-kind nil)
            (ghostel--process-set-window-size pipe 24 100)
            (should (equal (list pipe 24 100) resize-args))))
      (when (and pipe (process-live-p pipe))
        (delete-process pipe)))))

(ert-deftest ghostel-test-native-pty-exit-cleans-up-a-detached-pipe ()
  "Late completion from a detached pipe deletes only that pipe."
  (let ((old-buffer (generate-new-buffer " *ghostel-test-old-events*"))
        (new-buffer (generate-new-buffer " *ghostel-test-new-events*"))
        old-pipe
        new-pipe
        (ghostel-test-native-process--events nil)
        (invalidations 0))
    (unwind-protect
        (progn
          (setq old-pipe (make-pipe-process
                          :name "ghostel-test-old-events"
                          :buffer old-buffer
                          :noquery t)
                new-pipe (make-pipe-process
                          :name "ghostel-test-new-events"
                          :buffer new-buffer
                          :noquery t))
          (set-process-buffer old-pipe nil)
          (process-put old-pipe 'ghostel--native-pid 101)
          (process-put old-pipe 'ghostel--connection-handle 'old-handle)
          (process-put old-pipe 'ghostel--connection-kind :pty)
          (process-put new-pipe 'ghostel--connection-handle 'new-handle)
          (cl-letf (((symbol-function 'ghostel--invalidate)
                    (lambda () (cl-incf invalidations))))
            (ghostel--native-event old-pipe :pty-exit 101 0)
            (should-not (process-live-p old-pipe))
            (should (= 0 (process-get old-pipe 'ghostel--exit-status))))
          (should (process-live-p new-pipe))
          (should (eq (process-get new-pipe 'ghostel--connection-handle) 'new-handle))
          (should-not ghostel-test-native-process--events)
          (should (= invalidations 0)))
      (dolist (pipe (list old-pipe new-pipe))
        (when (and pipe (process-live-p pipe))
          (delete-process pipe)))
      (dolist (buffer (list old-buffer new-buffer))
        (when (buffer-live-p buffer)
          (kill-buffer buffer))))))

(ert-deftest ghostel-test-native-pty-exit-ignores-a-stale-pid ()
  "An exit event for an old PID cannot close a restarted pipe."
  (ghostel-test-native-process--with-events-filter
   (lambda (proc _buffer _invalidations)
     (process-put proc 'ghostel--native-pid 202)
     (ghostel--native-event proc :pty-exit 101 255)
     (should (process-live-p proc))
     (should-not (process-get proc 'ghostel--exit-status))
     (ghostel--native-event proc :pty-exit 202 137)
     (should-not (process-live-p proc))
     (should (= 137 (process-get proc 'ghostel--exit-status))))))

(ert-deftest ghostel-test-native-pipe-sentinel-forces-final-redraw ()
  "Pipe EOF redraws the fully drained native terminal before cleanup."
  (let ((buffer (generate-new-buffer " *ghostel-test-native-sentinel*"))
        pipe
        redraw)
    (unwind-protect
        (progn
          (setq pipe (make-pipe-process
                      :name "ghostel-test-native-sentinel"
                      :buffer buffer
                      :noquery t
                      :sentinel #'ignore))
          (delete-process pipe)
          (process-put pipe 'ghostel--connection-kind :pty)
          (process-put pipe 'ghostel--native-pid 4242)
          (with-current-buffer buffer
            (setq-local ghostel--term 'term
                        ghostel--process pipe
                        ghostel--pid 4242
                        ghostel-kill-buffer-on-exit nil
                        ghostel-exit-functions nil
                        ghostel--redraw-timer nil
                        ghostel--plain-link-detection-timer nil)
            (cl-letf (((symbol-function 'process-buffer)
                       (lambda (_process) buffer))
                      ((symbol-function 'ghostel--redraw-now)
                       (lambda (buf force) (setq redraw (list buf force))))
                      ((symbol-function 'ghostel--write-vt) #'ignore)
                      ((symbol-function 'ghostel-write-output) #'ignore)
                      ((symbol-function 'ghostel--invalidate) #'ignore)
                      ((symbol-function 'ghostel--cancel-password-confirm-timer) #'ignore)
                      ((symbol-function 'ghostel--spinner-stop) #'ignore)
                      ((symbol-function 'ghostel--fake-cursor-clear) #'ignore))
              (ghostel--sentinel pipe "finished\n")
              (should (equal redraw (list buffer t))))))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(ert-deftest ghostel-test-native-pipe-sentinel-redraw-bypasses-inhibition ()
  "Pipe EOF cannot defer its final redraw to a timer that cleanup cancels."
  (let ((buffer (generate-new-buffer " *ghostel-test-native-sentinel-inhibit*"))
        pipe
        scheduled
        cancelled
        (rendered 0))
    (unwind-protect
        (save-window-excursion
          (setq pipe (make-pipe-process
                      :name "ghostel-test-native-sentinel-inhibit"
                      :buffer buffer
                      :noquery t
                      :sentinel #'ignore))
          (delete-process pipe)
          (process-put pipe 'ghostel--connection-kind :pty)
          (process-put pipe 'ghostel--native-pid 4242)
          (set-window-buffer (selected-window) buffer)
          (with-current-buffer buffer
            (setq-local ghostel--term 'term
                        ghostel--process pipe
                        ghostel--pid 4242
                        ghostel-kill-buffer-on-exit nil
                        ghostel-exit-functions nil
                        ghostel--redraw-timer nil
                        ghostel--plain-link-detection-timer nil)
            (add-hook 'ghostel-inhibit-redraw-functions
                      (lambda (_buffer) t) nil t)
            (cl-letf (((symbol-function 'process-buffer)
                       (lambda (_process) buffer))
                      ((symbol-function 'ghostel--terminal-live-p)
                       (lambda () t))
                      ((symbol-function 'ghostel--schedule-redraw)
                       (lambda (&rest _args)
                         (setq scheduled t
                               ghostel--redraw-timer 'deferred)))
                      ((symbol-function 'cancel-timer)
                       (lambda (timer) (push timer cancelled)))
                      ((symbol-function 'ghostel--defer-synchronized-output-redraw-p)
                       (lambda (_buffer) nil))
                      ((symbol-function 'ghostel--line-mode-pre-redraw) #'ignore)
                      ((symbol-function 'ghostel--get-render-window)
                       (lambda (_buffer) (selected-window)))
                      ((symbol-function 'ghostel--anchored-windows)
                       (lambda (&rest _args) nil))
                      ((symbol-function 'ghostel--redraw)
                       (lambda (&rest _args) (cl-incf rendered)))
                      ;; Footer repainting is separate from the forced drain.
                      ((symbol-function 'ghostel--write-vt) #'ignore)
                      ((symbol-function 'ghostel--invalidate) #'ignore)
                      ((symbol-function 'ghostel--apply-cursor-style) #'ignore)
                      ((symbol-function 'ghostel--schedule-link-detection) #'ignore)
                      ((symbol-function 'ghostel--viewport-start) #'point-min)
                      ((symbol-function 'ghostel--line-mode-post-redraw) #'ignore)
                      ((symbol-function 'ghostel--detect-password-prompt) #'ignore)
                      ((symbol-function 'ghostel--cancel-password-confirm-timer) #'ignore)
                      ((symbol-function 'ghostel-write-output) #'ignore)
                      ((symbol-function 'ghostel--spinner-stop) #'ignore)
                      ((symbol-function 'ghostel--fake-cursor-clear) #'ignore))
              (ghostel--sentinel pipe "finished\n")
              (should (equal (list scheduled cancelled rendered)
                             '(nil nil 1))))))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

;;; ghostel-native-process-test.el ends here
