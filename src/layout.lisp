;;;; Derived from 42nd-at-threadmill
;;;; (https://github.com/telekons/42nd-at-threadmill),
;;;; Copyright 2021 Hayley Patton.  BSD-2-Clause; see
;;;; LICENSE-42ND-AT-THREADMILL.
;;;; Upstream: Code/x86-64/sse-metadata.lisp

(in-package #:cl-cht)

;;; Layout constants and the SIMD shard type, loaded before both the SIMD and
;;; chained files.  The chained code mentions them in branches selected at
;;; runtime, and the SIMD file is not compiled outside SBCL/x86-64, so they
;;; cannot live in either backend alone.
(defconstant +simd-group+ 16)
(defconstant +slot-empty+ #x80)
(defconstant +slot-tomb+ #xfe)

(defstruct (simd-shard (:constructor %make-simd-shard-struct))
  (lock nil)
  (meta nil)                ; (simple-array (unsigned-byte 8) (*))
  (keys nil)                ; simple-vector
  (vals nil)                ; simple-vector
  (capacity 16 :type fixnum)
  (count 0 :type fixnum)
  (tomb 0 :type fixnum))

;;; The chained code mentions the SIMD entry points in branches guarded by
;;; the backend slot.  On implementations where src/simd.lisp is not built,
;;; define stubs so the compiler sees a definition; the branches are never
;;; taken because MAKE-CHT selects :CHAINED there.
#-(and sbcl x86-64)
(progn
  (defun %simd-get (&rest arguments)
    (declare (ignore arguments))
    (error "cl-cht: the SIMD backend is SBCL/x86-64 only"))
  (defun %simd-put (&rest arguments)
    (declare (ignore arguments))
    (error "cl-cht: the SIMD backend is SBCL/x86-64 only"))
  (defun %simd-rem (&rest arguments)
    (declare (ignore arguments))
    (error "cl-cht: the SIMD backend is SBCL/x86-64 only"))
  (defun %make-simd-shard (&rest arguments)
    (declare (ignore arguments))
    (error "cl-cht: the SIMD backend is SBCL/x86-64 only")))
