(in-package #:cl-stack-icu/tests)

(deftest auto-loaded-on-system-load
  (ok *icu-loaded*)
  (let ((v (icu-version-string)))
    (ok (stringp v))
    (ok (search "79." v) (format nil "expected ICU 79.x, got ~S" v))))

(deftest grovel-major-matches-soname
  (ok (= u-icu-version-major-num +icu-soname-major+)))

(deftest ecl-calls-go-through-a-cached-pointer
  ;; #20: CFFI on ECL (dffi) looks a DEFCFUN's symbol up by name on every
  ;; call (~44 us); a cached pointer costs ~0.1 us.
  (let ((expansion (macroexpand-1 '(cl-stack-icu::defcfun-icu ("u_charType" char-type-probe)
                                    :int8 (c :int32)))))
    #+ecl
    (ok (not (eq (first expansion) 'cffi:defcfun)) "ECL: no DEFCFUN")
    #-ecl
    (ok (eq (first expansion) 'cffi:defcfun) "other Lisps: DEFCFUN"))
  (ok (= (u-char-type (char-code #\A)) (u-char-type (char-code #\B)))
      "calls still answer"))

(deftest zero-error-is-success
  (ok (u-success-p (foreign-enum-value 'u-error-code :zero-error)))
  (ok (u-failure-p (foreign-enum-value 'u-error-code :illegal-argument-error))))

(deftest uidna-error-bits
  ;; #19: UIDNAInfo.errors bits, as in unicode/uidna.h.
  (ok (= 1 (foreign-enum-value 'uidna-error :empty-label)))
  (ok (= #x80 (foreign-enum-value 'uidna-error :disallowed)))
  (ok (= #x4000 (foreign-enum-value 'uidna-error :contexto-digits)))
  (ok (= 15 (length (foreign-enum-keyword-list 'uidna-error))))
  (ok (null (set-exclusive-or
             '(:leading-hyphen :bidi)
             (loop for key in (foreign-enum-keyword-list 'uidna-error)
                   when (logtest #x808 (foreign-enum-value 'uidna-error key))
                     collect key)))))

(deftest with-uchars-converts-to-utf-16
  ;; #25: the UChar buffer helpers the ICU backends shared as copies.
  (with-uchars (src n "Žluť")
    (ok (= 4 n))
    (ok (string= "Žluť" (u-chars-to-lisp src n))))
  (with-uchars (src n (string (code-char #x1F600)))
    (declare (ignore src))
    (ok (= 2 n) "a supplementary character is two UChars"))
  (ok (= 0 (call-with-uchars "" (lambda (src n) (declare (ignore src)) n)))))

(deftest call-with-uchars-keeps-every-character
  ;; #28: UTF-16 is written from the characters, so NUL does not end the text
  ;; and a lone surrogate reaches ICU as it is.
  (flet ((units (string)
           (call-with-uchars string
                             (lambda (src n)
                               (loop for i below n collect (mem-aref src :uint16 i))))))
    (ok (equal '(97 0 98) (units (format nil "a~Cb" (code-char 0)))))
    (ok (equal '(#xD800) (units (string (code-char #xD800)))))
    (ok (equal '(#xD83D #xDE00 97) (units (format nil "~Ca" (code-char #x1F600))))))
  (ok (= 0 (call-with-uchars "ab" (lambda (src n) (mem-aref src :uint16 n))))
      "the buffer ends in a 0 UChar"))

(deftest foreign-uchars-is-a-kept-buffer
  (multiple-value-bind (pointer n) (foreign-uchars (format nil "a~C~C" (code-char 0) (code-char #x1F600)))
    (unwind-protect
         (progn
           (ok (= 4 n))
           (ok (equal '(97 0 #xD83D #xDE00 0)
                      (loop for i to n collect (mem-aref pointer :uint16 i)))))
      (foreign-free pointer))))

(deftest with-icu-error-checks-the-slot
  (ok (eq :done (with-icu-error (err "probe")
                  (ok (u-success-p (mem-ref err :int)) "starts zeroed")
                  :done)))
  (ok (signals (with-icu-error (err "probe")
                 (setf (mem-ref err :int)
                       (foreign-enum-value 'u-error-code :illegal-argument-error)))
               'icu-error))
  (ok (search "probe"
              (handler-case
                  (with-icu-error (err "probe")
                    (setf (mem-ref err :int)
                          (foreign-enum-value 'u-error-code :illegal-argument-error)))
                (icu-error (c) (icu-error-message c))))))

(deftest call-with-uchar-output-sizes-then-fills
  (flet ((lower (string)
           (with-uchars (src n string)
             (call-with-uchar-output
              (lambda (dest capacity err)
                (u-str-to-lower dest capacity src n "" err))
              "u-str-to-lower"))))
    (ok (string= "žluťoučký kůň" (lower "ŽLUŤOUČKÝ KŮŇ")))
    (ok (string= "" (lower "")))
    (ok (string= (make-string 300 :initial-element #\a)
                 (lower (make-string 300 :initial-element #\A)))))
  (ok (signals (call-with-uchar-output
                (lambda (dest capacity err)
                  (u-str-to-lower dest capacity (null-pointer) 5 "" err))
                "u-str-to-lower")
               'icu-error)
      "a failure on the size call is signalled"))

(deftest call-with-uchar-output-capacity-guess
  ;; #28: with a CAPACITY that fits, one ICU call and no size call.
  (flet ((lower (string capacity)
           (let ((calls 0))
             (with-uchars (src n string)
               (values (call-with-uchar-output
                        (lambda (dest capacity err)
                          (incf calls)
                          (u-str-to-lower dest capacity src n "" err))
                        "u-str-to-lower"
                        capacity)
                       calls)))))
    (multiple-value-bind (out calls) (lower "ŽLUŤ" 16)
      (ok (string= "žluť" out))
      (ok (= 1 calls) "one call when the guess fits"))
    (multiple-value-bind (out calls) (lower (make-string 300 :initial-element #\A) 8)
      (ok (string= (make-string 300 :initial-element #\a) out))
      (ok (= 2 calls) "too small a guess: one more call at the size ICU answered"))
    (multiple-value-bind (out calls) (lower "ab" 2)
      (ok (string= "ab" out) "output exactly the guess (no room for the 0)")
      (ok (<= calls 2))))
  (ok (signals (call-with-uchar-output
                (lambda (dest capacity err)
                  (u-str-to-lower dest capacity (null-pointer) 5 "" err))
                "u-str-to-lower" 16)
               'icu-error)))

(deftest uchar-basics
  (ok (plusp (u-has-binary-property
              #x0041
              (foreign-enum-value 'u-property :alphabetic))))
  (ok (zerop (u-has-binary-property
              #x0030
              (foreign-enum-value 'u-property :alphabetic))))
  (ok (= (u-tolower #x0041) #x0061))
  (ok (= (u-toupper #x0061) #x0041))
  (ok (= (u-char-type #x0041)
         (foreign-enum-value 'u-char-category :uppercase-letter))))

(deftest nfc-instance
  (with-foreign-object (err :int)
    (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
    (let ((nfc (unorm2-get-nfc-instance err)))
      (ok (u-success-p (mem-ref err :int)))
      (ok (not (null-pointer-p nfc))))))

(deftest locale-default
  (ok (stringp (uloc-get-default)))
  (ok (plusp (uloc-count-available))))

(deftest collation-utf8
  (with-foreign-object (err :int)
    (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
    (let ((coll (ucol-open "en" err)))
      (ok (u-success-p (mem-ref err :int)))
      (ok (not (null-pointer-p coll)))
      (unwind-protect
           (with-foreign-strings ((a "a") (b "b"))
             (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
             (let ((r (ucol-strcoll-utf8 coll a -1 b -1 err)))
               (ok (u-success-p (mem-ref err :int)))
               (ok (= r (foreign-enum-value 'u-collation-result :less)))))
        (ucol-close coll)))))

(deftest number-format-decimal
  (with-foreign-object (err :int)
    (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
    (let ((fmt (unum-open (foreign-enum-value 'u-number-format-style :decimal)
                          (null-pointer) 0 "en_US" (null-pointer) err)))
      (ok (u-success-p (mem-ref err :int)))
      (ok (not (null-pointer-p fmt)))
      (unwind-protect
           (with-foreign-pointer (buf 64)
             (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
             (let ((n (unum-format-double fmt 1234.5d0 buf 64 (null-pointer) err)))
               (ok (u-success-p (mem-ref err :int)))
               (ok (plusp n))
               (let ((s (u-chars-to-lisp buf n)))
                 (ok (search "1" s)))))
        (unum-close fmt)))))

(deftest date-format-short
  (with-foreign-object (err :int)
    (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
    (let* ((style (foreign-enum-value 'u-date-format-style :short))
           (fmt (udat-open style style "en_US" (null-pointer) -1 (null-pointer) 0 err)))
      (ok (u-success-p (mem-ref err :int)))
      (ok (not (null-pointer-p fmt)))
      (unwind-protect
           (with-foreign-pointer (buf 64)
             (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
             ;; UDate epoch ms: 0 = 1970-01-01 UTC
             (let ((n (udat-format fmt 0d0 buf 64 (null-pointer) err)))
               (ok (u-success-p (mem-ref err :int)))
               (ok (plusp n))))
        (udat-close fmt)))))

(deftest plural-cardinal
  (with-foreign-object (err :int)
    (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
    (let ((pr (uplrules-open-for-type
               "en"
               (foreign-enum-value 'u-plural-type :cardinal)
               err)))
      (ok (u-success-p (mem-ref err :int)))
      (ok (not (null-pointer-p pr)))
      (unwind-protect
           (with-foreign-pointer (buf 32)
             (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
             (let ((n (uplrules-select pr 1d0 buf 32 err)))
               (ok (u-success-p (mem-ref err :int)))
               (ok (plusp n))
               (ok (string= "one" (u-chars-to-lisp buf n)))))
        (uplrules-close pr)))))

(deftest mf2-hello
  (let ((out (mf2-format-message "Hello {$name}!" '(("name" . "Ada")) :locale "en")))
    (ok (search "Ada" out))
    (ok (search "Hello" out))))

(deftest mf2-non-ascii
  ;; #24: the shim takes UTF-8 byte counts, not character counts.
  ;; MF2 wraps each placeholder in FSI ... PDI (bidi isolation).
  (flet ((isolated (before name after)
           (format nil "~A~C~A~C~A" before (code-char #x2068) name (code-char #x2069) after)))
    (ok (string= (isolated "Hello " "Žofie Dvořák" "!")
                 (mf2-format-message "Hello {$name}!" '(("name" . "Žofie Dvořák")))))
    (ok (string= (isolated "Zdravím, " "Ada" "!")
                 (mf2-format-message "Zdravím, {$name}!" '(("name" . "Ada")))))
    (ok (string= (isolated "Příliš žluťoučký " "Ada" "!")
                 (mf2-format-message "Příliš žluťoučký {$name}!"
                                     '(("name" . "Ada")))))))

(deftest mf2-small-buffer-and-errors
  (ok (string= (mf2-format-message "Zdravím, {$name}!" '(("name" . "Ada")))
               (mf2-format-message "Zdravím, {$name}!" '(("name" . "Ada"))
                                   :max-bytes 4))
      "output past MAX-BYTES is fetched again")
  (ok (signals (mf2-format-message "Hello {$name" '(("name" . "Ada")))
               'icu-error)
      "syntax error"))

(deftest char-name-latin-capital-a
  (with-foreign-object (err :int)
    (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
    (with-foreign-pointer (buf 128)
      (let ((n (u-char-name #x0041
                            (foreign-enum-value 'u-char-name-choice :unicode)
                            buf 128 err)))
        (ok (u-success-p (mem-ref err :int)))
        (ok (plusp n))
        (ok (search "LATIN CAPITAL LETTER A"
                    (foreign-string-to-lisp buf :count n)))))))

(deftest uset-letter-pattern
  (with-foreign-object (err :int)
    (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
    (with-foreign-string (pat "[:Letter:]" :encoding :utf-16)
      ;; pattern as UTF-16 UChars — convert via u_strFromUTF8 instead
      ))
  (with-foreign-object (err :int)
    (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
    (with-foreign-string (utf8 "[:Letter:]" :encoding :utf-8)
      (with-foreign-objects ((needed :int32))
        (u-str-from-utf8 (null-pointer) 0 needed utf8 -1 err)
        (let ((n (mem-ref needed :int32)))
          (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
          (with-foreign-pointer (uchars (* (foreign-type-size 'u-char) (1+ n)))
            (u-str-from-utf8 uchars (1+ n) needed utf8 -1 err)
            (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
            (let ((set (uset-open-pattern uchars (mem-ref needed :int32) err)))
              (ok (u-success-p (mem-ref err :int)))
              (ok (plusp (uset-contains set #x0041)))
              (ok (zerop (uset-contains set #x0030)))
              (uset-close set))))))))

(deftest break-grapheme-smoke
  (with-foreign-object (err :int)
    (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
    (let ((bi (ubrk-open (foreign-enum-value 'u-break-iterator-type :character)
                         "en" (null-pointer) 0 err)))
      (ok (u-success-p (mem-ref err :int)))
      (unwind-protect
           (with-foreign-string (utf8 "ab" :encoding :utf-8)
             (with-foreign-objects ((needed :int32))
               (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
               (u-str-from-utf8 (null-pointer) 0 needed utf8 -1 err)
               (let ((n (mem-ref needed :int32)))
                 (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
                 (with-foreign-pointer (uchars (* (foreign-type-size 'u-char) (1+ n)))
                   (u-str-from-utf8 uchars (1+ n) needed utf8 -1 err)
                   (ubrk-set-text bi uchars (mem-ref needed :int32) err)
                   (ok (u-success-p (mem-ref err :int)))
                   (ok (= (ubrk-first bi) 0))
                   (ok (plusp (ubrk-next bi)))
                   (ok (plusp (ubrk-is-boundary bi 1)))))))
        (ubrk-close bi)))))

(deftest relative-date-numeric
  (with-foreign-object (err :int)
    (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
    (let ((fmt (ureldatefmt-open "en" (null-pointer)
                                 (foreign-enum-value 'u-date-relative-date-time-formatter-style :long)
                                 +udispctx-capitalization-none+
                                 err)))
      (ok (u-success-p (mem-ref err :int)))
      (unwind-protect
           (progn
             (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
             (let ((n (ureldatefmt-format-numeric
                       fmt -1d0
                       (foreign-enum-value 'u-relative-date-time-unit :day)
                       (null-pointer) 0 err)))
               (setf (mem-ref err :int) (foreign-enum-value 'u-error-code :zero-error))
               (with-foreign-pointer (buf (* (foreign-type-size 'u-char) (1+ (max n 0))))
                 (setf n (ureldatefmt-format-numeric
                          fmt -1d0
                          (foreign-enum-value 'u-relative-date-time-unit :day)
                          buf (1+ n) err))
                 (ok (u-success-p (mem-ref err :int)))
                 (let ((s (u-chars-to-lisp buf n)))
                   (ok (or (search "day" s :test #'char-equal)
                           (search "yesterday" s :test #'char-equal)
                           (plusp (length s))))))))
        (ureldatefmt-close fmt)))))
