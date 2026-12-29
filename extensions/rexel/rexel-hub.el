;;; rexel-hub.el --- Live status hub for Rex terminals -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Show live Rex terminal blocks in a sortable Tabulated List buffer.
;; The hub follows program status, connection state and command state,
;; and can be scoped to one Rex session or show every session.

;;; Code:

(require 'button)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'ghostel)
(require 'rexel)

(defgroup rexel-hub nil
  "Live status hub for Rex terminals."
  :group 'rexel
  :prefix "rexel-hub-")

(defcustom rexel-hub-buffer-name "*Rexel Hub*"
  "Name of the buffer used for the Rex terminal hub."
  :type 'string
  :group 'rexel-hub)

(defcustom rexel-hub-refresh-interval 2.0
  "Periodic fallback refresh interval for visible hub buffers.
A nil value disables periodic fallback refresh."
  :type '(choice (const :tag "Disabled" nil) number)
  :group 'rexel-hub)

(defvar rexel-hub--coalesce-timer nil
  "Timer pending for a coalesced hub refresh.")

(defvar rexel-hub--state-order '(blocked error done working idle)
  "Program states in hub urgency order.")

(defvar-local rexel-hub--scope nil
  "Current hub scope, as (HOST . SESSION-ID), or nil for all.")

(defvar-local rexel-hub--last-scope nil
  "Most recently shown scoped (HOST . SESSION-ID), or nil.")

(defvar-local rexel-hub--last-entries nil
  "Last entries rendered in this hub buffer.")

(defvar-local rexel-hub--dirty nil
  "Non-nil when this hidden hub needs a refresh.")

(defvar-local rexel-hub--periodic-timer nil
  "Periodic fallback timer local to this hub buffer.")

(defun rexel-hub--sanitize (str)
  "Replace CR, LF and TAB in STR with spaces and trim outer whitespace.
Return an empty string for nil or a non-string value that has no useful text."
  (cond
   ((null str) "")
   ((not (stringp str)) "")
   (t
    (string-trim (replace-regexp-in-string "[\r\n\t]+" " " str)))))

(defun rexel-hub--column-text (entry column)
  "Return the displayed text for ENTRY's COLUMN.
ENTRY is a Tabulated List entry."
  (let ((col (aref (cadr entry) column)))
    (cond
     ((stringp col) col)
     ((and (consp col) (stringp (car col))) (car col))
     (t ""))))

(defun rexel-hub--string-sort (a b)
  "Compare entries A and B by their current column text, case-insensitively.
The current column is selected by Tabulated List before invoking this."
  (let* ((format-column (cl-position
                         (car tabulated-list-sort-key)
                         (append tabulated-list-format nil)
                         :test #'equal
                         :key #'car))
         (column (or format-column 0))
         (a-text (downcase (rexel-hub--column-text a column)))
         (b-text (downcase (rexel-hub--column-text b column))))
    (string-lessp a-text b-text)))

(defun rexel-hub--status-rank (status)
  "Return the numeric hub rank stored on STATUS.
Unknown or unranked status strings sort after every known status."
  (let ((rank (and (stringp status)
                   (get-text-property 0 'rexel-hub-rank status))))
    (if (numberp rank) rank most-positive-fixnum)))

(defun rexel-hub--status-sort (a b)
  "Compare status entries A and B by urgency, then by session and terminal."
  (let* ((a-status (rexel-hub--column-text a 2))
         (b-status (rexel-hub--column-text b 2))
         (a-rank (rexel-hub--status-rank a-status))
         (b-rank (rexel-hub--status-rank b-status)))
    (cond
     ((< a-rank b-rank) t)
     ((< b-rank a-rank) nil)
     (t
      (let* ((a-session (downcase (rexel-hub--column-text a 1)))
             (b-session (downcase (rexel-hub--column-text b 1)))
             (a-terminal (downcase (rexel-hub--column-text a 0)))
             (b-terminal (downcase (rexel-hub--column-text b 0))))
        (cond
         ((string-lessp a-session b-session) t)
         ((string-lessp b-session a-session) nil)
         ((string-lessp a-terminal b-terminal) t)
         ((string-lessp b-terminal a-terminal) nil)
         (t
          (let* ((a-buffer (and (bufferp (car a)) (car a)))
                 (b-buffer (and (bufferp (car b)) (car b)))
                 (a-name (downcase
                          (or (and (bufferp a-buffer)
                                   (buffer-live-p a-buffer)
                                   (buffer-name a-buffer))
                              "")))
                 (b-name (downcase
                          (or (and (bufferp b-buffer)
                                   (buffer-live-p b-buffer)
                                   (buffer-name b-buffer))
                              ""))))
            (string-lessp a-name b-name)))))))))

(defvar rexel-hub--tabulated-list-format
  (vector
   '("Id" 6 rexel-hub--string-sort)
   '("Session" 16 rexel-hub--string-sort)
   '("Status" 8 rexel-hub--status-sort)
   '("Detail" 72 rexel-hub--string-sort)
   '("Directory" 0 rexel-hub--string-sort))
  "Column format for the Rex terminal hub.")

(defun rexel-hub--most-urgent-entry (records)
  "Return the earliest entry in RECORDS with the highest known urgency."
  (let ((best nil)
        (best-position most-positive-fixnum))
    (dolist (entry records)
      (let* ((record (cdr entry))
             (state (plist-get record :state))
             (position (cl-position state rexel-hub--state-order)))
        (when (and position (< position best-position))
          (setq best entry
                best-position position))))
    best))

(defun rexel-hub--live-buffer-p (buf)
  "Return non-nil if BUF is a live Rex block buffer."
  (and (bufferp buf)
       (buffer-live-p buf)
       (rexel-block-p buf)))

(defun rexel-hub--scope-buffer-p (buf)
  "Return non-nil if BUF belongs to this hub's current scope."
  (and (rexel-hub--live-buffer-p buf)
       (or (not (consp rexel-hub--scope))
           (and (equal (rexel-host buf) (car rexel-hub--scope))
                (equal (rexel-session-id buf)
                       (cdr rexel-hub--scope))))))

(defun rexel-hub--detail (buf)
  "Return the concise status and terminal title detail for Rex block BUF."
  (with-current-buffer buf
    (let* ((entry (rexel-hub--most-urgent-entry
                   ghostel-program-status))
           (record (and entry (cdr entry)))
           (msg (and record (plist-get record :msg)))
           (title (and record (plist-get record :title)))
           (app (and entry
                     (ghostel-status-app (car entry)
                                         ghostel-program-status)))
           (msg-text (rexel-hub--sanitize msg))
           (title-text (rexel-hub--sanitize title))
           (app-text (rexel-hub--sanitize app))
           (ghostel-title-text (rexel-hub--sanitize ghostel-title))
           (primary (cond
                     ((not (string-empty-p msg-text)) msg-text)
                     ((not (string-empty-p title-text)) title-text)
                     (t "")))
           (status-detail
            (cond
             ((and (not (string-empty-p app-text))
                   (not (string-empty-p primary))
                   (not (equal app-text primary)))
              (format "%s: %s" app-text primary))
             ((not (string-empty-p primary)) primary)
             ((not (string-empty-p app-text)) app-text)
             (t ""))))
      (cond
       ((string-empty-p ghostel-title-text) status-detail)
       ((string-empty-p status-detail) ghostel-title-text)
       ((or (equal status-detail ghostel-title-text)
            (equal primary ghostel-title-text))
        status-detail)
       (t (format "%s - %s" status-detail ghostel-title-text))))))

(defun rexel-hub--status (buf)
  "Return a propertized status string and rank for Rex block BUF."
  (with-current-buffer buf
    (cond
     ((not (rexel-block-live-p))
      (if (or (null rexel--conn) (eq rexel--data-state 'closed))
          (propertize "disconnected"
                      'face 'error
                      'rexel-hub-rank 7)
        (propertize "connecting"
                    'face 'shadow
                    'rexel-hub-rank 6)))
     (t
      (let ((label (ghostel-status-label ghostel-program-status)))
        (if (and (stringp label)
                 (not (string-empty-p (string-trim label))))
            (let* ((text (string-trim label))
                   (entry (rexel-hub--most-urgent-entry
                           ghostel-program-status))
                   (state (and entry
                               (plist-get (cdr entry) :state)))
                   (position (cl-position state rexel-hub--state-order))
                   (rank (cond
                          ((eq state 'blocked) 0)
                          ((eq state 'error) 1)
                          ((eq state 'done) 2)
                          ((eq state 'working) 3)
                          ((eq state 'idle) 5)
                          (t (if position 5 5)))))
              (add-text-properties 0 (length text)
                                   (list 'rexel-hub-rank rank)
                                   text)
              text)
          (cond
           ((ghostel-status-reporting-p)
            (propertize "idle"
                        'face 'shadow
                        'rexel-hub-rank 5))
           ((ghostel-command-running-p)
            (propertize "running"
                        'face 'font-lock-keyword-face
                        'rexel-hub-rank 4))
           (t
            (propertize "idle"
                        'face 'shadow
                        'rexel-hub-rank 5)))))))))

(defun rexel-hub--build-entries ()
  "Build Tabulated List entries for the current hub scope."
  (let (entries)
    (dolist (buf (rexel-block-buffers))
      (when (rexel-hub--scope-buffer-p buf)
        (let* ((terminal
                (with-current-buffer buf
                  (let* ((name (if (and rexel--block-name
                                        (string-prefix-p
                                         "*rex:" (buffer-name buf)))
                                   rexel--block-name
                                 (buffer-name buf)))
                         (display (rexel-hub--sanitize name)))
                    (list display
                          'action #'rexel-hub--button-select
                          'follow-link t
                          'help-echo (buffer-name buf)))))
               (session
                (with-current-buffer buf
                  (let ((label (or (rexel-session-label buf)
                                   (rexel-session-id buf)
                                   "?"))
                        (host (rexel-host buf)))
                    (rexel-hub--sanitize
                     (if host
                         (format "%s@%s" label host)
                       label)))))
               (status (rexel-hub--status buf))
               (detail (rexel-hub--detail buf))
               (directory
                (with-current-buffer buf
                  (let ((dir default-directory))
                    (if (not (stringp dir))
                        ""
                      (rexel-hub--sanitize
                       (if (file-remote-p dir)
                           dir
                         (abbreviate-file-name dir))))))))
          (push (list buf (vector terminal session status detail directory))
                entries))))
    (nreverse entries)))

(defun rexel-hub--mode-name ()
  "Return the hub mode name for the current scope."
  (if (not (consp rexel-hub--scope))
      "Rexel-Hub[all]"
    (let* ((scope rexel-hub--scope)
           (buf (seq-find
                 (lambda (candidate)
                   (and (rexel-hub--live-buffer-p candidate)
                        (equal (rexel-host candidate) (car scope))
                        (equal (rexel-session-id candidate) (cdr scope))))
                 (rexel-block-buffers)))
           (label (and buf (rexel-session-label buf)))
           (label (rexel-hub--sanitize
                   (or label (cdr scope) "?")))
           (host (car scope)))
      (format "Rexel-Hub[%s%s]"
              label
              (if host (concat "@" (rexel-hub--sanitize host)) "")))))

(defun rexel-hub--cancel-coalesce-timer ()
  "Cancel the pending coalesced hub refresh, if one exists."
  (when rexel-hub--coalesce-timer
    (cancel-timer rexel-hub--coalesce-timer)
    (setq rexel-hub--coalesce-timer nil)))

(defun rexel-hub--refresh (&optional force)
  "Refresh this hub, unless entries are unchanged and FORCE is nil."
  (setq-local rexel-hub--dirty nil)
  (setq mode-name (rexel-hub--mode-name))
  (let ((entries (rexel-hub--build-entries)))
    (unless (and (not force)
                 (equal-including-properties
                  entries rexel-hub--last-entries))
      (setq rexel-hub--last-entries entries
            tabulated-list-entries (copy-sequence entries))
      (tabulated-list-print t))))

(defun rexel-hub--refresh-force ()
  "Update hub data for Tabulated List revert without printing."
  (setq-local rexel-hub--dirty nil)
  (setq mode-name (rexel-hub--mode-name))
  (let ((entries (rexel-hub--build-entries)))
    (setq rexel-hub--last-entries entries
          tabulated-list-entries (copy-sequence entries))))

(defun rexel-hub--live-hub-buffers ()
  "Return live buffers currently in `rexel-hub-mode'."
  (seq-filter
   (lambda (buf)
     (and (buffer-live-p buf)
          (with-current-buffer buf
            (derived-mode-p 'rexel-hub-mode))))
   (buffer-list)))

(defun rexel-hub--run-coalesced-refresh ()
  "Run the pending coalesced hub refresh."
  (setq rexel-hub--coalesce-timer nil)
  (dolist (buf (rexel-hub--live-hub-buffers))
    (if (get-buffer-window buf t)
        (with-current-buffer buf
          (rexel-hub--refresh nil))
      (with-current-buffer buf
        (setq-local rexel-hub--dirty t)))))

(defun rexel-hub--schedule-refresh ()
  "Schedule one coalesced hub refresh after 0.05 seconds."
  (unless rexel-hub--coalesce-timer
    (setq rexel-hub--coalesce-timer
          (run-with-timer 0.05 nil
                          #'rexel-hub--run-coalesced-refresh))))

(defun rexel-hub--status-hook (_id _old _new)
  "Refresh hubs after a buffer program-status hook changes.
The ID, OLD record and NEW record arguments are ignored."
  (when (rexel-block-p)
    (rexel-hub--schedule-refresh)))

(defun rexel-hub--command-start-hook (buf)
  "Schedule a hub refresh if BUF is a live Rex block buffer."
  (when (rexel-hub--live-buffer-p buf)
    (rexel-hub--schedule-refresh)))

(defun rexel-hub--command-finish-hook (buf _status)
  "Schedule a hub refresh if BUF is a live Rex block buffer.
STATUS is ignored."
  (when (rexel-hub--live-buffer-p buf)
    (rexel-hub--schedule-refresh)))

(defun rexel-hub--event-hook (_type _payload _sid _host)
  "Schedule a hub refresh after a Rex event.
The event arguments are ignored."
  (rexel-hub--schedule-refresh))

(defun rexel-hub--connection-hook (_host _state)
  "Schedule a hub refresh after a Rex connection state change.
HOST and STATE are ignored."
  (rexel-hub--schedule-refresh))

(defun rexel-hub--block-mode-hook ()
  "Schedule a hub refresh after a Rex block mode change."
  (when (rexel-block-p)
    (rexel-hub--schedule-refresh)))

(defun rexel-hub--block-kill-hook ()
  "Schedule a hub refresh after a live Rex block buffer is killed."
  (when (rexel-block-p)
    (rexel-hub--schedule-refresh)))

(defun rexel-hub--install-hooks ()
  "Install global hooks used to refresh live Rex hubs."
  (add-hook 'ghostel-program-status-functions
            #'rexel-hub--status-hook)
  (add-hook 'ghostel-command-start-functions
            #'rexel-hub--command-start-hook)
  (add-hook 'ghostel-command-finish-functions
            #'rexel-hub--command-finish-hook)
  (add-hook 'rexel-event-functions #'rexel-hub--event-hook)
  (add-hook 'rexel-connection-functions
            #'rexel-hub--connection-hook)
  (add-hook 'rexel-block-mode-hook #'rexel-hub--block-mode-hook)
  (add-hook 'kill-buffer-hook #'rexel-hub--block-kill-hook))

(defun rexel-hub--remove-hooks ()
  "Remove the global hooks used to refresh Rex hubs."
  (remove-hook 'ghostel-program-status-functions
               #'rexel-hub--status-hook)
  (remove-hook 'ghostel-command-start-functions
               #'rexel-hub--command-start-hook)
  (remove-hook 'ghostel-command-finish-functions
               #'rexel-hub--command-finish-hook)
  (remove-hook 'rexel-event-functions #'rexel-hub--event-hook)
  (remove-hook 'rexel-connection-functions
               #'rexel-hub--connection-hook)
  (remove-hook 'rexel-block-mode-hook #'rexel-hub--block-mode-hook)
  (remove-hook 'kill-buffer-hook #'rexel-hub--block-kill-hook))

(defun rexel-hub--maybe-remove-hooks ()
  "Remove hub hooks when no hub buffer besides this one remains."
  (unless (seq-find
           (lambda (buf)
             (and (not (eq buf (current-buffer)))
                  (buffer-live-p buf)
                  (with-current-buffer buf
                    (derived-mode-p 'rexel-hub-mode))))
           (buffer-list))
    (rexel-hub--remove-hooks)
    (rexel-hub--cancel-coalesce-timer)))

(defun rexel-hub--periodic-refresh (buf)
  "Refresh hub BUF when it is visible and still in hub mode."
  (when (and (buffer-live-p buf)
             (with-current-buffer buf
               (derived-mode-p 'rexel-hub-mode))
             (get-buffer-window buf t))
    (with-current-buffer buf
      (rexel-hub--refresh nil))))

(defun rexel-hub--schedule-periodic ()
  "Start the periodic fallback timer for this hub, if configured."
  (when rexel-hub--periodic-timer
    (cancel-timer rexel-hub--periodic-timer)
    (setq rexel-hub--periodic-timer nil))
  (when (and (numberp rexel-hub-refresh-interval)
             (> rexel-hub-refresh-interval 0))
    (setq rexel-hub--periodic-timer
          (run-with-timer rexel-hub-refresh-interval
                          rexel-hub-refresh-interval
                          #'rexel-hub--periodic-refresh
                          (current-buffer)))))

(defun rexel-hub--visibility-change (_window)
  "Refresh this visible hub immediately if it was marked dirty.
WINDOW is ignored."
  (when (and rexel-hub--dirty
             (get-buffer-window (current-buffer) t))
    (rexel-hub--refresh nil)))

(defun rexel-hub--mode-cleanup ()
  "Cancel local timers and remove hub hooks if this is the last buffer."
  (when rexel-hub--periodic-timer
    (cancel-timer rexel-hub--periodic-timer)
    (setq rexel-hub--periodic-timer nil))
  (setq-local rexel-hub--dirty nil)
  (remove-hook 'window-buffer-change-functions
               #'rexel-hub--visibility-change t)
  (remove-hook 'kill-buffer-hook
               #'rexel-hub--mode-cleanup t)
  (remove-hook 'change-major-mode-hook
               #'rexel-hub--mode-cleanup t)
  (rexel-hub--maybe-remove-hooks))

(defvar rexel-hub-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'rexel-hub-select)
    (define-key map (kbd "f") #'rexel-hub-select)
    (define-key map (kbd "o") #'rexel-hub-other-window)
    (define-key map (kbd "C-o") #'rexel-hub-display-other-window)
    (define-key map (kbd "a") #'rexel-hub-toggle-scope)
    (define-key map (kbd "A") #'rexel-hub-acknowledge)
    map)
  "Keymap for `rexel-hub-mode'.")

(define-derived-mode rexel-hub-mode tabulated-list-mode
  "Rexel-Hub"
  "Major mode for a live hub of Rex terminal blocks."
  (setq-local tabulated-list-format rexel-hub--tabulated-list-format)
  (setq-local tabulated-list-sort-key '("Status" . nil))
  (tabulated-list-init-header)
  (setq-local tabulated-list-revert-hook
              (list #'rexel-hub--refresh-force))
  (setq truncate-lines t)
  (rexel-hub--install-hooks)
  (rexel-hub--schedule-periodic)
  (add-hook 'window-buffer-change-functions
            #'rexel-hub--visibility-change nil t)
  (add-hook 'kill-buffer-hook
            #'rexel-hub--mode-cleanup nil t)
  (add-hook 'change-major-mode-hook
            #'rexel-hub--mode-cleanup nil t))

(defun rexel-hub--current-buffer ()
  "Return the live Rex block buffer at point.
Refresh the hub and signal `user-error' if no live row is present."
  (let ((buf (tabulated-list-get-id)))
    (if (rexel-hub--live-buffer-p buf)
        buf
      (rexel-hub--refresh t)
      (user-error "No live Rex terminal on this line"))))

(defun rexel-hub--button-select (button)
  "Select the Rex block row containing BUTTON in the current window."
  (let* ((buf (tabulated-list-get-id (button-start button))))
    (if (rexel-hub--live-buffer-p buf)
        (pop-to-buffer-same-window buf)
      (rexel-hub--refresh t)
      (user-error "No live Rex terminal on this line"))))

(defun rexel-hub-select ()
  "Open the Rex block on the current hub line in this window."
  (interactive)
  (pop-to-buffer-same-window (rexel-hub--current-buffer)))

(defun rexel-hub-other-window ()
  "Open the Rex block on the current hub line in another window."
  (interactive)
  (switch-to-buffer-other-window (rexel-hub--current-buffer)))

(defun rexel-hub-display-other-window ()
  "Display the Rex block on the current line in another window."
  (interactive)
  (display-buffer (rexel-hub--current-buffer)))

(defun rexel-hub-toggle-scope ()
  "Toggle this hub between one Rex session and all sessions."
  (interactive)
  (if (consp rexel-hub--scope)
      (progn
        (setq rexel-hub--last-scope rexel-hub--scope
              rexel-hub--scope nil))
    (if rexel-hub--last-scope
        (setq rexel-hub--scope rexel-hub--last-scope)
      (let* ((buf (tabulated-list-get-id)))
        (if (rexel-hub--live-buffer-p buf)
            (let ((scope (cons (rexel-host buf) (rexel-session-id buf))))
              (setq rexel-hub--scope scope
                    rexel-hub--last-scope scope))
          (rexel-hub--refresh t)
          (user-error "No Rex session to filter to")))))
  (rexel-hub--refresh t))

(defun rexel-hub-acknowledge ()
  "Acknowledge status in the Rex block at point and refresh the hub."
  (interactive)
  (let ((buf (rexel-hub--current-buffer)))
    (with-current-buffer buf
      (ghostel-status-acknowledge))
    (rexel-hub--refresh t)))

;;;###autoload
(defun rexel-hub (&optional all-sessions)
  "Show live status for Rex terminal blocks.
With ALL-SESSIONS non-nil, show all Rex sessions.  Otherwise, when called
from a Rex block, show that block's session; otherwise show all sessions."
  (interactive "P")
  (let* ((in-hub (derived-mode-p 'rexel-hub-mode))
         (source-scope
          (and (rexel-block-p)
               (cons (rexel-host) (rexel-session-id)))))
    (let ((buf (get-buffer-create rexel-hub-buffer-name)))
      (with-current-buffer buf
        (unless (derived-mode-p 'rexel-hub-mode)
          (rexel-hub-mode))
        (cond
         (all-sessions
          (when (consp rexel-hub--scope)
            (setq rexel-hub--last-scope
                  rexel-hub--scope))
          (setq rexel-hub--scope nil))
         (source-scope
          (setq rexel-hub--scope source-scope
                rexel-hub--last-scope source-scope))
         (in-hub
          nil)
         (t
          (setq rexel-hub--scope nil)))
        (rexel-hub--refresh t))
      (pop-to-buffer buf))))

(provide 'rexel-hub)
;;; rexel-hub.el ends here
