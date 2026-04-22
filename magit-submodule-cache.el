;;; magit-submodule-cache.el --- Parallel cache for magit submodule list -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Each column function in magit-list-submodules spawns a git subprocess
;; serially for every submodule.  This library pre-builds a cache in
;; parallel (up to 16 concurrent processes) before the list is rendered.
;;
;; - Builds cache before magit-submodule-list-refresh runs
;; - Wraps each magit-repolist-column-* with a cache-first :around advice

;;; Code:

(require 'magit)
(require 'magit-submodule)

(defvar magit-submodule-cache--table (make-hash-table :test 'equal)
  "Cache for submodule data.
Key: absolute path string.  Value: hash table parsed from JSON output.")

(defun magit-submodule-cache--script (abspath)
  "Return a bash script that collects git data for ABSPATH and prints JSON."
  (concat
   "cd " (shell-quote-argument (directory-file-name abspath)) "\n"
   "V=$(git describe --tags --dirty 2>/dev/null || git log -1 --format='%cd-g%h' --date=format:%Y%m%d 2>/dev/null)\n"
   "B=$(git symbolic-ref --short HEAD 2>/dev/null)\n"
   ;; If upstream/push is not configured, git exits non-zero with no stdout,
   ;; leaving UA/UB/PA/PB unset.  The ${:-0} expansions below catch that case.
   "read -r UA UB < <(git rev-list --count --left-right HEAD...@{upstream} 2>/dev/null || printf '0 0')\n"
   "read -r PA PB < <(git rev-list --count --left-right HEAD...@{push} 2>/dev/null || printf '0 0')\n"
   "BR=$(git branch 2>/dev/null | wc -l | tr -d ' ')\n"
   "ST=$(git stash list 2>/dev/null | wc -l | tr -d ' ')\n"
   "jq -n"
   " --arg v \"$V\" --arg b \"$B\""
   " --argjson ua ${UA:-0} --argjson ub ${UB:-0}"
   " --argjson pa ${PA:-0} --argjson pb ${PB:-0}"
   " --argjson br ${BR:-0} --argjson st ${ST:-0}"
   " '{version:$v,branch:$b,upstream:{ahead:$ua,behind:$ub},push:{ahead:$pa,behind:$pb},branches:$br,stashes:$st}'"))

(defun magit-submodule-cache--build ()
  "Collect data for all submodules in parallel.
Store results in `magit-submodule-cache--table'."
  (clrhash magit-submodule-cache--table)
  (let* ((base default-directory)
         (pending (copy-sequence (magit-list-module-paths)))
         (running 0))
    (while (or pending (> running 0))
      (while (and pending (< running 16))
        (let* ((module (pop pending))
               (abspath (expand-file-name (file-name-as-directory module) base))
               (buf (generate-new-buffer " *magit-submodule-cache*")))
          (cl-incf running)
          (make-process
           :name "magit-submodule-cache"
           :buffer buf
           :command (list "bash" "-c" (magit-submodule-cache--script abspath))
           :sentinel (let ((path abspath))
                       (lambda (proc _)
                         (unless (process-live-p proc)
                           (unwind-protect
                               (when (eq (process-status proc) 'exit)
                                 (with-current-buffer (process-buffer proc)
                                   (condition-case nil
                                       (puthash path
                                                (json-parse-string (buffer-string))
                                                magit-submodule-cache--table)
                                     (error nil))))
                             (kill-buffer (process-buffer proc))
                             (cl-decf running))))))))
      (accept-process-output nil 0.01))))

(defun magit-submodule-cache--get (key &optional subkey)
  "Return cached value for KEY in current `default-directory'.
If SUBKEY is given, look it up inside the nested hash table at KEY."
  (when-let ((data (gethash default-directory magit-submodule-cache--table)))
    (if subkey
        (when-let ((nested (gethash key data)))
          (gethash subkey nested))
      (gethash key data))))

(defun magit-submodule-cache--diff-count (key subkey spec)
  "Return cached integer at KEY/SUBKEY formatted via `magit-repolist-insert-count'.
SPEC is passed as-is to that function."
  (when-let ((n (magit-submodule-cache--get key subkey)))
    (magit-repolist-insert-count n spec)))

;;; Advice

(defun magit-submodule-cache--around-refresh (orig-fn)
  "Build the cache then call ORIG-FN."
  (magit-submodule-cache--build)
  (funcall orig-fn))

(defun magit-submodule-cache--around-version (orig-fn arg)
  "Return version from cache, or fall back to ORIG-FN ARG."
  (if-let* ((data (gethash default-directory magit-submodule-cache--table))
            (v (gethash "version" data))
            ((not (string-empty-p v))))
      (save-match-data
        (when (string-match magit-repolist-column-version-regexp v)
          (magit--put-face (match-beginning 0) (match-end 0) 'shadow v)
          (when (match-end 2)
            (magit--put-face (match-beginning 2) (match-end 2) 'bold v))
          (when (match-end 4)
            (magit--put-face (or (match-beginning 3) (match-beginning 4))
                             (match-end 4) 'error v)))
        (cond ((not v) nil)
              ((string-match "\\`[0-9]" v) (concat " " v))
              ((string-match "\\`[^0-9]+" v)
               (magit--put-face 0 (match-end 0) 'shadow v)
               v)))
    (funcall orig-fn arg)))

(defun magit-submodule-cache--around-branch (orig-fn arg)
  "Return branch from cache, or fall back to ORIG-FN ARG."
  (if-let ((branch (magit-submodule-cache--get "branch")))
      (if (member branch magit-main-branch-names)
          (magit--propertize-face branch 'shadow)
        branch)
    (funcall orig-fn arg)))

(defun magit-submodule-cache--around-unpulled-upstream (orig-fn spec)
  "Return upstream unpulled count from cache with SPEC.
Fall back to ORIG-FN SPEC if no cache entry exists."
  (or (magit-submodule-cache--diff-count "upstream" "behind" spec)
      (funcall orig-fn spec)))

(defun magit-submodule-cache--around-unpushed-upstream (orig-fn spec)
  "Return upstream unpushed count from cache with SPEC.
Fall back to ORIG-FN SPEC if no cache entry exists."
  (or (magit-submodule-cache--diff-count "upstream" "ahead" spec)
      (funcall orig-fn spec)))

(defun magit-submodule-cache--around-unpulled-push (orig-fn spec)
  "Return push-remote unpulled count from cache with SPEC.
Fall back to ORIG-FN SPEC if no cache entry exists."
  (or (magit-submodule-cache--diff-count "push" "behind" spec)
      (funcall orig-fn spec)))

(defun magit-submodule-cache--around-unpushed-push (orig-fn spec)
  "Return push-remote unpushed count from cache with SPEC.
Fall back to ORIG-FN SPEC if no cache entry exists."
  (or (magit-submodule-cache--diff-count "push" "ahead" spec)
      (funcall orig-fn spec)))

(defun magit-submodule-cache--around-branches (orig-fn spec)
  "Return branch count from cache with SPEC, or fall back to ORIG-FN SPEC."
  (if-let ((n (magit-submodule-cache--get "branches")))
      ;; :normal-count 1 mirrors the original: dim when branch count is exactly 1
      (magit-repolist-insert-count n `((:normal-count 1) ,@spec))
    (funcall orig-fn spec)))

(defun magit-submodule-cache--around-stashes (orig-fn spec)
  "Return stash count from cache with SPEC, or fall back to ORIG-FN SPEC."
  (if-let ((n (magit-submodule-cache--get "stashes")))
      (magit-repolist-insert-count n spec)
    (funcall orig-fn spec)))

;;; Setup

;;;###autoload
(defun magit-submodule-cache-setup ()
  "Enable cache-first advice for the submodule list column functions."
  (unless (executable-find "jq")
    (user-error "Magit-submodule-cache requires `jq' to be installed"))
  (advice-add 'magit-submodule-list-refresh          :around #'magit-submodule-cache--around-refresh)
  (advice-add 'magit-repolist-column-version         :around #'magit-submodule-cache--around-version)
  (advice-add 'magit-repolist-column-branch          :around #'magit-submodule-cache--around-branch)
  (advice-add 'magit-repolist-column-unpulled-from-upstream   :around #'magit-submodule-cache--around-unpulled-upstream)
  (advice-add 'magit-repolist-column-unpushed-to-upstream     :around #'magit-submodule-cache--around-unpushed-upstream)
  (advice-add 'magit-repolist-column-unpulled-from-pushremote :around #'magit-submodule-cache--around-unpulled-push)
  (advice-add 'magit-repolist-column-unpushed-to-pushremote   :around #'magit-submodule-cache--around-unpushed-push)
  (advice-add 'magit-repolist-column-branches        :around #'magit-submodule-cache--around-branches)
  (advice-add 'magit-repolist-column-stashes         :around #'magit-submodule-cache--around-stashes))

(provide 'magit-submodule-cache)
;;; magit-submodule-cache.el ends here
