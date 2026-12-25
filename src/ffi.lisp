(in-package #:cl-stack-icu)

;;; ICU ships versioned C entry points by default (u_strlen_79). Bind via major.

(defun icu-symbol-pointer (c-symbol)
  "Address of the ICU entry point C-SYMBOL; ICU-ERROR when it is not loaded."
  (or (foreign-symbol-pointer c-symbol)
      (error 'icu-error :code nil
                        :message (format nil "entry point ~A not found" c-symbol))))

(defmacro defcfun-icu ((c-name lisp-name) return-type &body args)
  "DEFCFUN for the versioned ICU entry point C-NAME_<major>. On ECL (CFFI's
dffi method looks a DEFCFUN's symbol up by name on every call, #20) a DEFUN
that calls through a pointer looked up once, on first use."
  (let ((c-symbol (format nil "~A_~D" c-name +icu-soname-major+)))
    #-ecl
    `(defcfun (,c-symbol ,lisp-name) ,return-type ,@args)
    #+ecl
    (let ((cell (gensym "CELL")))
      `(defun ,lisp-name ,(mapcar #'first args)
         (let ((,cell (load-time-value (list nil))))
           (cffi:foreign-funcall-pointer
            (or (car ,cell)
                (setf (car ,cell) (icu-symbol-pointer ,c-symbol)))
            ()
            ,@(loop for (name type) in args append (list type name))
            ,return-type))))))

(define-condition icu-error (error)
  ((code :initarg :code :reader icu-error-code)
   (message :initarg :message :reader icu-error-message))
  (:report (lambda (c s)
             (format s "ICU error ~A (~A)"
                     (icu-error-code c)
                     (icu-error-message c)))))

(defun u-success-p (code)
  "U_SUCCESS — code <= U_ZERO_ERROR (warnings are success)."
  (<= code (load-time-value (foreign-enum-value 'u-error-code :zero-error))))

(defun u-failure-p (code)
  (not (u-success-p code)))

(defun check-icu (code &optional (op "icu"))
  (unless (u-success-p code)
    (error 'icu-error
           :code code
           :message (format nil "~A: ~A" op (u-error-name code))))
  code)

;;; --- libraries ----------------------------------------------------------------
;;; The .asd's :native-library components load data → uc → i18n → MF2 shim
;;; before this file (asdf-native). The soname major there must match
;;; +ICU-SONAME-MAJOR+.

(defvar *icu-loaded* nil
  "T once the system finished loading, with the ICU libraries in place.")

;;; --- version / errors ---------------------------------------------------------

(defcfun-icu ("u_getVersion" u-get-version) :void
  (version-array :pointer))

(defcfun-icu ("u_versionToString" u-version-to-string) :void
  (version-array :pointer)
  (version-string :pointer))

(defcfun-icu ("u_errorName" u-error-name) :string
  (code :int))

(defun icu-version-string ()
  "Return ICU version string (e.g. \"79.1\")."
  (with-foreign-objects ((ver :uint8 u-max-version-length)
                         (buf :char u-max-version-string-length))
    (u-get-version ver)
    (u-version-to-string ver buf)
    (foreign-string-to-lisp buf)))

;;; --- strings ------------------------------------------------------------------

(defcfun-icu ("u_strlen" u-strlen) :int32
  (s :pointer))

(defcfun-icu ("u_strToUTF8" u-str-to-utf8) :int32
  (dest :pointer)
  (dest-capacity :int32)
  (p-dest-length :pointer)
  (src :pointer)
  (src-length :int32)
  (p-error-code :pointer))

(defcfun-icu ("u_strFromUTF8" u-str-from-utf8) :pointer
  (dest :pointer)
  (dest-capacity :int32)
  (p-dest-length :pointer)
  (src :pointer)
  (src-length :int32)
  (p-error-code :pointer))

(defmacro with-icu-error ((err &optional (op "icu")) &body body)
  "Bind ERR to a foreign UErrorCode set to U_ZERO_ERROR and run BODY; then
CHECK-ICU the slot, naming OP. Returns BODY's values."
  `(with-foreign-object (,err :int)
     (setf (mem-ref ,err :int) (load-time-value (foreign-enum-value 'u-error-code :zero-error)))
     (multiple-value-prog1 (progn ,@body)
       (check-icu (mem-ref ,err :int) ,op))))

(defun %check-size-probe (err op)
  "After a call with no output buffer: clear U_BUFFER_OVERFLOW_ERROR in ERR,
signal any other failure."
  (if (= (mem-ref err :int) (load-time-value (foreign-enum-value 'u-error-code :buffer-overflow-error)))
      (setf (mem-ref err :int) (load-time-value (foreign-enum-value 'u-error-code :zero-error)))
      (check-icu (mem-ref err :int) op)))

(defun u-chars-to-lisp (pointer uchar-count)
  "Convert ICU UChar* of UCHAR-COUNT code units to a Lisp string.
ICU lengths are in UChars; CFFI :utf-16 :count is octets — do not pass
UCHAR-COUNT directly to FOREIGN-STRING-TO-LISP."
  (when (or (null pointer) (null-pointer-p pointer) (not (plusp uchar-count)))
    (return-from u-chars-to-lisp ""))
  (with-foreign-object (needed :int32)
    (with-icu-error (err "u-str-to-utf8")
      (u-str-to-utf8 (null-pointer) 0 needed pointer uchar-count err)
      (%check-size-probe err "u-str-to-utf8")
      (let ((capacity (1+ (mem-ref needed :int32))))
        (with-foreign-pointer (utf8 capacity)
          (u-str-to-utf8 utf8 capacity needed pointer uchar-count err)
          (check-icu (mem-ref err :int) "u-str-to-utf8")
          (foreign-string-to-lisp utf8 :count (mem-ref needed :int32)))))))

(defun %uchar-count (string)
  "UTF-16 length of STRING: two UChars for a character above U+FFFF."
  (declare (string string) (optimize speed))
  (let ((count (length string)))
    (declare (fixnum count))
    (loop for char across string
          when (> (char-code char) #xFFFF) do (incf count))
    count))

(defun %write-uchars (string pointer)
  "Write STRING at POINTER as UTF-16 code units from its characters and a 0
UChar after them. NUL and lone surrogate characters are written as they are."
  (declare (string string) (optimize speed))
  (let ((offset 0))
    (declare (fixnum offset))
    (flet ((unit (value)
             (setf (mem-aref pointer :uint16 offset) value)
             (incf offset)))
      (declare (inline unit))
      (loop for char across string
            for code of-type (integer 0 #x10FFFF) = (char-code char)
            do (if (> code #xFFFF)
                   (let ((bits (- code #x10000)))
                     (unit (+ #xD800 (ash bits -10)))
                     (unit (+ #xDC00 (logand bits #x3FF))))
                   (unit code)))
      (unit 0))))

(defun foreign-uchars (string)
  "STRING as a UChar buffer the caller keeps and frees with FOREIGN-FREE:
(values pointer uchar-count). The UTF-16 is written from the characters, so a
NUL or a lone surrogate reaches ICU as it is; a 0 UChar follows the text."
  (let* ((string (string string))
         (count (%uchar-count string))
         (pointer (foreign-alloc 'u-char :count (1+ count))))
    (%write-uchars string pointer)
    (values pointer count)))

(defun call-with-uchars (string fn)
  "Call FN with (pointer uchar-count): STRING as a temporary UChar buffer.
The UTF-16 is written from the characters, so a NUL or a lone surrogate
reaches ICU as it is; a 0 UChar follows the text."
  (let* ((string (string string))
         (count (%uchar-count string)))
    (with-foreign-pointer (buf (* (foreign-type-size 'u-char) (1+ count)))
      (%write-uchars string buf)
      (funcall fn buf count))))

(defmacro with-uchars ((pointer length string) &body body)
  "Run BODY with POINTER bound to STRING as a temporary UChar buffer and
LENGTH to its count of UChars."
  `(call-with-uchars ,string (lambda (,pointer ,length) ,@body)))

(defun call-with-uchar-output (fn &optional (op "icu") capacity)
  "Size-then-fill for an ICU call with UChar output. FN takes (dest capacity
err) and returns the output length in UChars. Without CAPACITY it is called
once with a null DEST to learn the size, then with a buffer of that size. A
CAPACITY is a guess: the first call gets a buffer of that many UChars, and only
an output that does not fit costs a second call at the size ICU answered.
Returns the output as a Lisp string; a failure signals ICU-ERROR naming OP."
  (with-icu-error (err op)
    (flet ((call-into (capacity)
             (with-foreign-pointer (dest (* (foreign-type-size 'u-char) (1+ capacity)))
               (let ((length (funcall fn dest capacity err)))
                 (if (= (mem-ref err :int)
                        (load-time-value (foreign-enum-value 'u-error-code
                                                             :buffer-overflow-error)))
                     (values nil length)
                     (progn
                       (check-icu (mem-ref err :int) op)
                       (values (u-chars-to-lisp dest length) length)))))))
      (multiple-value-bind (output needed)
          (if capacity
              (call-into capacity)
              (values nil (funcall fn (null-pointer) 0 err)))
        (or output
            (progn
              (%check-size-probe err op)
              (let ((output (call-into (1+ (max needed 0)))))
                ;; The size ICU answered fits, or the overflow is signalled.
                (check-icu (mem-ref err :int) op)
                output)))))))

;;; --- uchar --------------------------------------------------------------------

(defcfun-icu ("u_hasBinaryProperty" u-has-binary-property) u-bool
  (c u-char32)
  (which :int))

(defcfun-icu ("u_getIntPropertyValue" u-get-int-property-value) :int32
  (c u-char32)
  (which :int))

(defcfun-icu ("u_charType" u-char-type) :int8
  (c u-char32))

(defcfun-icu ("u_tolower" u-tolower) u-char32
  (c u-char32))

(defcfun-icu ("u_toupper" u-toupper) u-char32
  (c u-char32))

(defcfun-icu ("u_foldCase" u-fold-case) u-char32
  (c u-char32)
  (options :uint32))

;;; Portable aliases for grovelled fold/IDNA option constants.
(defparameter +u-fold-case-default+ u-fold-case-default)
(defparameter +u-fold-case-exclude-special-i+ u-fold-case-exclude-special-i)
(defparameter +uidna-default+ (foreign-enum-value 'uidna-option :default))
(defparameter +uidna-use-std3-rules+ (foreign-enum-value 'uidna-option :use-std3-rules))
(defparameter +uidna-check-bidi+ (foreign-enum-value 'uidna-option :check-bidi))
(defparameter +uidna-check-contextj+ (foreign-enum-value 'uidna-option :check-contextj))
(defparameter +uidna-check-contexto+ (foreign-enum-value 'uidna-option :check-contexto))
(defparameter +uidna-nontransitional-to-ascii+
  (foreign-enum-value 'uidna-option :nontransitional-to-ascii))
(defparameter +uidna-nontransitional-to-unicode+
  (foreign-enum-value 'uidna-option :nontransitional-to-unicode))

;;; --- Normalizer2 --------------------------------------------------------------

(defcfun-icu ("unorm2_getNFCInstance" unorm2-get-nfc-instance) :pointer
  (p-error-code :pointer))

(defcfun-icu ("unorm2_getNFDInstance" unorm2-get-nfd-instance) :pointer
  (p-error-code :pointer))

(defcfun-icu ("unorm2_getNFKCInstance" unorm2-get-nfkc-instance) :pointer
  (p-error-code :pointer))

(defcfun-icu ("unorm2_getNFKDInstance" unorm2-get-nfkd-instance) :pointer
  (p-error-code :pointer))

(defcfun-icu ("unorm2_getNFKCCasefoldInstance" unorm2-get-nfkc-casefold-instance) :pointer
  (p-error-code :pointer))

(defcfun-icu ("unorm2_normalize" unorm2-normalize) :int32
  (norm2 :pointer)
  (src :pointer)
  (length :int32)
  (dest :pointer)
  (capacity :int32)
  (p-error-code :pointer))

;;; --- BreakIterator ------------------------------------------------------------

(defcfun-icu ("ubrk_open" ubrk-open) :pointer
  (type :int)
  (locale :string)
  (text :pointer)
  (text-length :int32)
  (status :pointer))

(defcfun-icu ("ubrk_close" ubrk-close) :void
  (bi :pointer))

(defcfun-icu ("ubrk_first" ubrk-first) :int32
  (bi :pointer))

(defcfun-icu ("ubrk_next" ubrk-next) :int32
  (bi :pointer))

(defcfun-icu ("ubrk_setText" ubrk-set-text) :void
  (bi :pointer)
  (text :pointer)
  (text-length :int32)
  (status :pointer))

;;; --- IDNA / UTS#46 ------------------------------------------------------------

(defcfun-icu ("uidna_openUTS46" uidna-open-uts46) :pointer
  (options :uint32)
  (p-error-code :pointer))

(defcfun-icu ("uidna_close" uidna-close) :void
  (idna :pointer))

(defcfun-icu ("uidna_nameToASCII" uidna-name-to-ascii) :int32
  (idna :pointer)
  (name :pointer)
  (length :int32)
  (dest :pointer)
  (capacity :int32)
  (p-info :pointer)
  (p-error-code :pointer))

(defcfun-icu ("uidna_nameToUnicode" uidna-name-to-unicode) :int32
  (idna :pointer)
  (name :pointer)
  (length :int32)
  (dest :pointer)
  (capacity :int32)
  (p-info :pointer)
  (p-error-code :pointer))

(defcfun-icu ("uidna_labelToASCII" uidna-label-to-ascii) :int32
  (idna :pointer)
  (label :pointer)
  (length :int32)
  (dest :pointer)
  (capacity :int32)
  (p-info :pointer)
  (p-error-code :pointer))

(defcfun-icu ("uidna_labelToUnicode" uidna-label-to-unicode) :int32
  (idna :pointer)
  (label :pointer)
  (length :int32)
  (dest :pointer)
  (capacity :int32)
  (p-info :pointer)
  (p-error-code :pointer))

;;; Auto-load on ASDF load — consumers must not call LOAD-ICU (policy: no extra load-*).
;;; Note: LOAD-ICU is defined above; %LOAD-MF2 lives in ffi-mf2.lisp which loads after.
;;; The actual auto-load call is at the end of ffi-mf2.lisp.