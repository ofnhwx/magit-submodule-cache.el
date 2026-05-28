;;; magit-submodule-cache.el --- Parallel cache for magit submodule list -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Each column function in magit-list-submodules spawns a git subprocess
;; serially for every submodule.  This library pre-builds a cache in
;; parallel (up to 16 concurrent processes) before the list is rendered.
;;
;; - Builds cache before magit-submodule-list-refresh runs
;; - Wraps each magit-repolist-column-* with a cache-first :around advice
;; - Also accelerates magit-insert-modules-overview in the status buffer

;;; Code:

(require 'magit)
(require 'magit-submodule)

(defvar magit-submodule-cache--table (make-hash-table :test 'equal)
  "Cache for submodule data.
Key: absolute path string.  Value: hash table parsed from JSON output.")

(defconst magit-submodule-cache--field-defs
  '((version
     :init "V=$(git describe --tags --dirty 2>/dev/null || git log -1 --format='%cd-g%h' --date=format:%Y%m%d 2>/dev/null)"
     :jq-arg "--arg v \"$V\""
     :jq-expr "version:$v")
    (describe
     :init "D=$(git describe --tags 2>/dev/null)"
     :jq-arg "--arg d \"$D\""
     :jq-expr "describe:(if $d==\"\" then null else $d end)")
    (branch
     :init "B=$(git symbolic-ref --short HEAD 2>/dev/null)"
     :jq-arg "--arg b \"$B\""
     :jq-expr "branch:(if $b==\"\" then null else $b end)")
    (upstream
     :init "read -r UA UB < <(git rev-list --count --left-right HEAD...@{upstream} 2>/dev/null || printf '0 0')"
     :jq-arg "--argjson ua ${UA:-0} --argjson ub ${UB:-0}"
     :jq-expr "upstream:{ahead:$ua,behind:$ub}")
    (push
     :init "read -r PA PB < <(git rev-list --count --left-right HEAD...@{push} 2>/dev/null || printf '0 0')"
     :jq-arg "--argjson pa ${PA:-0} --argjson pb ${PB:-0}"
     :jq-expr "push:{ahead:$pa,behind:$pb}")
    (branches
     :init "BR=$(git branch 2>/dev/null | wc -l | tr -d ' ')"
     :jq-arg "--argjson br ${BR:-0}"
     :jq-expr "branches:$br")
    (stashes
     :init "ST=$(git stash list 2>/dev/null | wc -l | tr -d ' ')"
     :jq-arg "--argjson st ${ST:-0}"
     :jq-expr "stashes:$st"))
  "Field definitions for submodule cache scripts.
Each entry: (SYMBOL :init BASH-SNIPPET :jq-arg JQ-ARG-STR :jq-expr JQ-EXPR-STR).")

(defun magit-submodule-cache--script (abspath &optional fields)
  "Return a bash script that collects git data for ABSPATH and prints JSON.
If FIELDS is non-nil, collect only those field symbols."
  (let* ((defs (if fields
                   (cl-remove-if-not (lambda (d) (memq (car d) fields))
                                     magit-submodule-cache--field-defs)
                 magit-submodule-cache--field-defs))
         (inits   (mapconcat (lambda (d) (plist-get (cdr d) :init))    defs "\n"))
         (jq-args (mapconcat (lambda (d) (plist-get (cdr d) :jq-arg))  defs " "))
         (jq-expr (mapconcat (lambda (d) (plist-get (cdr d) :jq-expr)) defs ",")))
    (concat
     "cd " (shell-quote-argument (directory-file-name abspath)) "\n"
     inits "\n"
     "jq -Mn " jq-args " '{" jq-expr "}'")))

(defun magit-submodule-cache--build (&optional fields)
  "Collect data for all submodules in parallel.
If FIELDS is non-nil, collect only those field symbols.
Store results in `magit-submodule-cache--table'."
  (clrhash magit-submodule-cache--table)
  (let* ((base (magit-toplevel))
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
           :command (list "bash" "-c" (magit-submodule-cache--script abspath fields))
           :sentinel (let ((path abspath))
                       (lambda (proc _)
                         (unless (process-live-p proc)
                           (unwind-protect
                               (when (eq (process-status proc) 'exit)
                                 (with-current-buffer (process-buffer proc)
                                   (condition-case nil
                                       (puthash path
                                                (json-parse-string (buffer-string)
                                                                   :null-object nil)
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
  "Call ORIG-FN ARG with git call replaced by cache lookup where possible."
  (let ((real-git-string (symbol-function 'magit-git-string)))
    (cl-letf (((symbol-function 'magit-git-string)
               (lambda (cmd &rest args)
                 (or (and (equal cmd "describe") (equal args '("--tags" "--dirty"))
                          (magit-submodule-cache--get "version"))
                     (apply real-git-string cmd args)))))
      (funcall orig-fn arg))))

(defun magit-submodule-cache--around-branch (orig-fn arg)
  "Call ORIG-FN ARG with git call replaced by cache lookup where possible."
  (let ((real-get-branch (symbol-function 'magit-get-current-branch)))
    (cl-letf (((symbol-function 'magit-get-current-branch)
               (lambda ()
                 (or (magit-submodule-cache--get "branch")
                     (funcall real-get-branch)))))
      (funcall orig-fn arg))))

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

(defun magit-submodule-cache--around-insert-modules-overview (orig-fn &optional section)
  "Build cache, then call ORIG-FN SECTION with git call replaced by cache lookup."
  (magit-submodule-cache--build '(branch describe))
  (let ((real-git-string (symbol-function 'magit-git-string))
        (real-get-branch (symbol-function 'magit-get-current-branch)))
    (cl-letf (((symbol-function 'magit-get-current-branch)
               (lambda ()
                 (or (magit-submodule-cache--get "branch")
                     (funcall real-get-branch))))
              ((symbol-function 'magit-git-string)
               (lambda (cmd &rest args)
                 (or (and (equal cmd "describe") (equal args '("--tags"))
                          (magit-submodule-cache--get "describe"))
                     (apply real-git-string cmd args)))))
      (funcall orig-fn section))))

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
  (advice-add 'magit-repolist-column-stashes         :around #'magit-submodule-cache--around-stashes)
  (advice-add 'magit--insert-modules-overview        :around #'magit-submodule-cache--around-insert-modules-overview))

(provide 'magit-submodule-cache)
;;; magit-submodule-cache.el ends here
