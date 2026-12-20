;;; ghostel-generic-integration-test.el --- Generic public-surface integration tests -*- lexical-binding: t; -*-

;;; Commentary:

;; Integration specifications for caller-fed raw connections, caller-fed
;; bridged terminals, and native-PTY terminals opened through the generic
;; `ghostel-open-connection' surface.

;;; Code:

(require 'ghostel-test-helpers)

(declare-function ghostel-open-connection "ghostel")
(declare-function ghostel-connection-feed "ghostel")
(declare-function ghostel-connection-close "ghostel")
(declare-function ghostel-terminal-close "ghostel")
(declare-function ghostel--native-child-pid "dyn-loader-module" (child))
(declare-function ghostel--terminate-native-child "dyn-loader-module" (child))

(ert-deftest ghostel-test-generic-integration-fed-raw ()
  "The public opener feeds raw caller data and reports EOF on a :fed endpoint."
  :tags '(native)
  (let (opened data closed token)
    (unwind-protect
        (progn
          (setq token
                (ghostel-open-connection
                 :endpoint '(:fed)
                 :on-open (lambda (_connection) (setq opened t))
                 :on-data (lambda (_connection bytes)
                            (push bytes data))
                 :on-close (lambda (_connection status reason)
                             (setq closed (cons status reason)))))
          (should (integerp token))
          (ghostel-test--wait-until (lambda () opened) nil 5)
          (should-error (ghostel-connection-send token 2))

          (should (ghostel-connection-feed token "ab"))
          (should (ghostel-connection-feed token "c"))
          (ghostel-test--wait-until
           (lambda () (and (member "ab" data) (member "c" data)))
           nil 5)
          (should (equal (nreverse data) '("ab" "c")))

          (ghostel-connection-feed token nil)
          (ghostel-test--wait-until (lambda () closed) nil 5)
          (should-not (car closed))
          (should (equal (cdr closed) "EOF")))
      (when (integerp token)
        (ignore-errors (ghostel-connection-close token nil))))))

(ert-deftest ghostel-test-generic-integration-fed-terminal ()
  "A fed terminal renders split VT and routes replies and EOF through its token."
  :tags '(native)
  (let (replies control closed resized token)
    (let ((buffer
           (ghostel-make-terminal " *ghostel-generic-fed-terminal*"
                                  :size '(80 . 24)
                                  :send (lambda (bytes)
                                          (push bytes replies))
                                  :resize (lambda (size) (setq resized size)))))
      (unwind-protect
          (with-current-buffer buffer
            (ghostel-write-output "starting\r\e[2K")
            (setq token
                  (ghostel-open-connection
                   :terminal buffer
                   :endpoint '(:fed)
                   :framing :raw
                   :control '(:delimited :start "<!" :terminator "!>")
                   :on-control
                   (lambda (_terminal bytes)
                     (setq control (cons bytes (ghostel-test--terminal-text)))
                     (ghostel-set-size '(60 . 10)))
                   :on-close (lambda (terminal offset reason)
                               (setq closed (list terminal offset reason)))))
            (should (integerp token))

            (should (ghostel-connection-feed token "\e[31"))
            (should (ghostel-connection-feed token "mHello"))
            (ghostel-test--wait-until
             (lambda ()
               (ghostel-test--terminal-text-line-p
                "Hello"
                (ghostel-test--terminal-text buffer)))
             nil 5)

            (should (ghostel-connection-feed token "\e["))
            (should (ghostel-connection-feed token "6n"))
            (ghostel-test--wait-until
             (lambda () (member "\e[1;6R" replies))
             nil 5)
            (should (member "\e[1;6R" replies))
            (should (ghostel-connection-feed token "<!resize!>\e]2;worker title\a"))
            (ghostel-test--wait-until
             (lambda () (equal ghostel-title "worker title"))
             nil 5)
            (should (equal control '("resize" . "Hello")))
            (should (equal (ghostel-terminal-size) '(60 . 10)))
            (save-window-excursion
              (set-window-buffer (selected-window) buffer)
              (setq resized nil)
              (ghostel-fit-window (selected-window))
              (should (equal resized (ghostel-window-size))))

            (ghostel-connection-feed token nil)
            (ghostel-test--wait-until (lambda () closed) nil 5)
            (should (equal (nth 0 closed) token))
            (ghostel-test--wait-until
             (lambda () (not ghostel--terminal-stream-process))
             nil 5)
            (setq token (ghostel-open-connection :terminal buffer :endpoint '(:fed)))
            (ghostel-connection-close token)
            (should-not ghostel--terminal-stream-process)
            (setq token (ghostel-open-connection :terminal buffer :endpoint '(:fed))))
        (when (integerp token)
          (ignore-errors (ghostel-terminal-close token)))
        (when (buffer-live-p buffer)
          (kill-buffer buffer))))))

(ert-deftest ghostel-test-generic-integration-duplex-terminal ()
  "An attached raw terminal sends and receives on one native connection."
  :tags '(native)
  (let* (received token
         (server
          (make-network-process
           :name "ghostel-test-duplex-server" :server t :service t
           :host "127.0.0.1" :family 'ipv4 :coding 'binary :noquery t
           :filter (lambda (process bytes)
                     (setq received (concat received bytes))
                     (process-send-string process bytes))))
         (buffer (ghostel-make-terminal " *ghostel-test-duplex*" :size '(80 . 24))))
    (unwind-protect
        (with-current-buffer buffer
          (setq token (ghostel-open-connection
                       :terminal buffer
                       :endpoint (list :tcp "127.0.0.1" (process-contact server :service))))
          (should (ghostel-connection-send token "duplex"))
          (ghostel-test--wait-until
           (lambda () (equal (ghostel-test--terminal-text) "duplex")) nil 5)
          (should (equal received "duplex")))
      (when token (ghostel-connection-close token))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (delete-process server))))

(ert-deftest ghostel-test-generic-integration-native-pty-terminal ()
  "The public terminal opener owns a native PTY and does not install stream routing."
  :tags '(native)
  (let ((script
         (concat "import sys; "
                 "print('GHOSTEL_GENERIC_PTY_READY', flush=True); "
                 "print('GHOSTEL_GENERIC_PTY_OUTPUT_OK', flush=True); "
                 "sys.stdin.readline(); "
                 "raise SystemExit(0)"))
        token native-pty-pipe native-pty-pid native-pty-child)
    (ghostel-test--with-terminal-buffer (buffer _term 24 80 1000)
      (unwind-protect
          (progn
            (setq token
                  (ghostel-open-connection
                   :terminal buffer
                   :endpoint (list :pty
                                   (list (ghostel-test--python) "-u" "-c" script))
                   :framing :raw))
            (should (integerp token))

            (setq native-pty-pipe ghostel--process
                  native-pty-pid ghostel--pid)
            (should (processp native-pty-pipe))
            (should (process-live-p native-pty-pipe))
            (should (integerp native-pty-pid))
            (should (> native-pty-pid 0))
            (should (equal native-pty-pid
                           (process-get native-pty-pipe 'ghostel--native-pid)))
            (setq native-pty-child
                  (process-get native-pty-pipe 'ghostel--native-child))
            (should (user-ptrp native-pty-child))
            (should (equal native-pty-pid
                           (ghostel--native-child-pid native-pty-child)))
            (should (process-get native-pty-pipe 'ghostel-native-pty))
            (should-not ghostel--terminal-stream-process)
            (should-not
             (process-get native-pty-pipe 'ghostel--terminal-stream-handle))
            (should-not
             (process-get native-pty-pipe 'ghostel--stream-renderer-term))

            (ghostel-test--wait-for-text
             "GHOSTEL_GENERIC_PTY_READY" native-pty-pipe 5)
            (ghostel-test--wait-for-text
             "GHOSTEL_GENERIC_PTY_OUTPUT_OK" native-pty-pipe 5)

            (kill-buffer buffer)
            (ghostel-test--wait-until
             (lambda () (not (process-live-p native-pty-pipe)))
             native-pty-pipe 5)
            (should-not (process-live-p native-pty-pipe))
            (should-not (gethash token ghostel--connection-pipes))
            (should
             (integerp
              (process-get native-pty-pipe 'ghostel--exit-status))))
        (when (integerp token)
          (ignore-errors (ghostel-connection-close token nil)))
        (when (and (processp native-pty-pipe)
                   (process-live-p native-pty-pipe))
          (ignore-errors
            (delete-process native-pty-pipe)))
        (when (and (user-ptrp native-pty-child)
                   (fboundp 'ghostel--terminate-native-child))
          (ignore-errors
            (ghostel--terminate-native-child native-pty-child)))))))

(provide 'ghostel-generic-integration-test)
;;; ghostel-generic-integration-test.el ends here
