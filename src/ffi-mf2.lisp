(in-package #:cl-stack-icu)

;;; MessageFormat 2 via native/mf2 C++ shim (not MF1/umsg).

;;; Shim symbols are unversioned (our C ABI).

(defcfun ("cl_stack_icu_mf2_open" mf2-open) :pointer
  (locale-bcp47 :string)
  (pattern-utf8 :pointer)
  (pattern-len :int32)
  (err :pointer))

(defcfun ("cl_stack_icu_mf2_close" mf2-close) :void
  (fmt :pointer))

(defcfun ("cl_stack_icu_mf2_args_open" mf2-args-open) :pointer)

(defcfun ("cl_stack_icu_mf2_args_close" mf2-args-close) :void
  (args :pointer))

(defcfun ("cl_stack_icu_mf2_args_set_string" mf2-args-set-string) :void
  (args :pointer)
  (name :string)
  (utf8 :pointer)
  (len :int32)
  (err :pointer))

(defcfun ("cl_stack_icu_mf2_args_set_double" mf2-args-set-double) :void
  (args :pointer)
  (name :string)
  (value :double)
  (err :pointer))

(defcfun ("cl_stack_icu_mf2_args_set_int64" mf2-args-set-int64) :void
  (args :pointer)
  (name :string)
  (value :int64)
  (err :pointer))

(defcfun ("cl_stack_icu_mf2_format" mf2-format) :int32
  (fmt :pointer)
  (args :pointer)
  (dest :pointer)
  (dest-capacity :int32)
  (err :pointer))

(defun mf2-format-message (pattern args &key (locale "en") (max-bytes 4096))
  "Format MF2 PATTERN (UTF-8 string) with ARGS alist ((name . value)…).
VALUE is string, double-float, or integer. Returns UTF-8 Lisp string."
  (let ((fmt (with-foreign-string ((pat pat-size) pattern)
               ;; The shim takes UTF-8 byte counts; PAT-SIZE counts the terminator.
               (with-icu-error (err "mf2-open")
                 (mf2-open locale pat (1- pat-size) err)))))
    (unwind-protect
         (let ((a (mf2-args-open)))
           (when (null-pointer-p a)
             (error 'icu-error :code -1 :message "mf2-args-open failed"))
           (unwind-protect
                (progn
                  (dolist (pair args)
                    (destructuring-bind (name . value) pair
                      (let ((key (if (stringp name) name (string-downcase (string name)))))
                        (with-icu-error (err "mf2-args-set")
                          (etypecase value
                            (string
                             (with-foreign-string ((v v-size) value)
                               (mf2-args-set-string a key v (1- v-size) err)))
                            (float
                             (mf2-args-set-double a key (float value 1d0) err))
                            (integer
                             (mf2-args-set-int64 a key value err)))))))
                  (with-icu-error (err "mf2-format")
                    (with-foreign-pointer (buf max-bytes)
                      (let ((n (mf2-format fmt a buf max-bytes err)))
                        (%check-size-probe err "mf2-format")
                        (if (<= n max-bytes)
                            (foreign-string-to-lisp buf :count n)
                            (with-foreign-pointer (buf2 (1+ n))
                              (let ((n2 (mf2-format fmt a buf2 (1+ n) err)))
                                (check-icu (mem-ref err :int) "mf2-format")
                                (foreign-string-to-lisp buf2 :count n2))))))))
             (mf2-args-close a)))
      (mf2-close fmt))))

;;; The libraries were loaded by the .asd's :native-library components.
(eval-when (:load-toplevel :execute)
  (setf *icu-loaded* t))
