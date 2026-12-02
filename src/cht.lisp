;;;; The sharded table design follows concurrent-hash-tables
;;;; (https://github.com/no-defun-allowed/concurrent-hash-tables),
;;;; Copyright 2020 The Cooperative of Applied Language.
;;;; BSD-2-Clause; see LICENSE-CONCURRENT-HASH-TABLES.

(in-package #:cl-cht)

;;; Concurrent hash table for Common Lisp.
;;;
;;; Portable: bordeaux-threads only (no implementation-specific code).
;;;
;;; The table is a vector of SHARDS. Each shard owns a bucket vector, a
;;; lock, and a count. A key belongs to exactly one shard, so operations
;;; never take more than one shard's lock. Every operation takes that
;;; shard's mutex; different shards run concurrently, which is where the
;;; scaling comes from. Rehash happens under the shard lock.
;;;
;;; Buckets are alists (chaining). No CL hash tables are used, so the
;;; SBCL concurrent-grow bug cannot occur.
;;;
;; ; Modes:
;;;   :synchronized — one shard (simplest)
;;;   :sharded      — N shards, N locks (fast path, contention / N)
;;;   :fast / :simd — SIMD-probed table (src/simd.lisp), SBCL/x86-64 only;
;;;                   otherwise falls back to :sharded. Probing dispatches
;;;                   AVX2/SSE2 at runtime, so a binary built on one host runs
;;;                   on another.
;;;   :auto         — :sharded (the chained table is faster for the small,
;;;                   high-churn connection maps; :fast/:simd remain explicit)

(defstruct (shard (:constructor %make-shard-struct))
  (lock nil)
  (buckets nil)                ; simple-vector of alists
  (capacity 64 :type fixnum)
  (count 0 :type fixnum)
  (load-factor 0.75 :type single-float))

(defvar *simd-available-p*
  #+sbcl (and (member :x86-64 *features*)
              (find-package :sb-cpu-features)
              (fboundp 'sb-cpu-features:%sse2-load))
  #-sbcl nil
  "True when the SIMD-probed backend can run: SBCL on x86-64 with the SIMD
intrinsics loaded from SB-CPU-FEATURES.")

(defstruct (cht (:constructor %make-cht))
  (backend :chained :type (member :chained :simd))
  (tm-table nil)
  (mode :synchronized :type (member :synchronized :sharded :fast))
  (test 'eql :type symbol)
  (test-fn #'eql :type function)
  (shard-count 1 :type fixnum)
  (shard-mask 0 :type fixnum)
  (shards nil))                ; simple-vector of shards

(defun %resolve-test (test)
  (case test
    (eq #'eq)
    (eql #'eql)
    (equal #'equal)
    (equalp
     (error "cl-cht: EQUALP is not supported: SXHASH is consistent with ~
             EQUAL, not EQUALP. 1/2 and 0.5 are EQUALP but hash to different ~
             values, so a key stored as one would be missed as the other. Use ~
             EQUAL, or normalize keys before inserting."))
    (t (error "cl-cht: unsupported test ~S (use EQ, EQL or EQUAL)" test))))

(defun %make-buckets (capacity)
  (make-array capacity :initial-element nil :element-type t))

(defun %make-shard (capacity)
  (%make-shard-struct :lock (bordeaux-threads:make-lock "cht-shard")
                      :buckets (%make-buckets capacity)
                      :capacity capacity))

(defun %next-pow2 (n)
  (let ((p 8))
    (loop while (< p n) do (setf p (* p 2)))
    p))

(defun make-cht (&key (test 'eql) (size 64) (mode :auto) (shards 16))
  "Create a concurrent hash table.

TEST is one of EQ, EQL, EQUAL.  EQUALP is rejected: SXHASH is not
consistent with EQUALP (1/2 and 0.5 are EQUALP but hash differently).
SIZE is the expected number of entries (used to size the shards).
MODE is:
  :auto         — :sharded (the chained table is faster for the small,
                  high-churn connection maps; :fast/:simd remain explicit)
  :fast / :simd — SIMD-probed table when available, else :sharded
  :sharded      — N shards, N locks (portable fast path)
  :synchronized — one lock (portable, simplest)
SHARDS is the number of shards in :sharded mode (ignored otherwise)."
  (let* ((mode (if (eq mode :auto) :sharded mode))
         (simd (and (member mode '(:fast :simd)) *simd-available-p*)))
    (if simd
        ;; SIMD backend: our own SIMD-probed table (src/simd.lisp).
        (let* ((n (%next-pow2 (max 1 shards)))
               (per-shard (%next-pow2 (max +simd-group+
                                           (* +simd-group+
                                              (ceiling (max 1 size) n)))))
               (test-fn (%resolve-test test))
               (table (%make-cht :backend :simd
                                 :mode :fast
                                 :test test
                                 :test-fn test-fn
                                 :shard-count n
                                 :shard-mask (1- n))))
          (let ((v (make-array n)))
            (dotimes (i n)
              (setf (aref v i) (%make-simd-shard per-shard)))
            (setf (cht-shards table) v))
          table)
        (let* ((mode (if (member mode '(:fast :simd)) :sharded mode))
               (n (if (eq mode :sharded) (%next-pow2 (max 1 shards)) 1))
               (per-shard (%next-pow2 (max 8 (ceiling (max 1 size) n))))
               (test-fn (%resolve-test test))
               (table (%make-cht :backend :chained
                                 :mode mode :test test :test-fn test-fn
                                 :shard-count n
                                 :shard-mask (1- n))))
          (let ((v (make-array n)))
            (dotimes (i n)
              (setf (aref v i) (%make-shard per-shard)))
            (setf (cht-shards table) v))
          table))))

(declaim (inline %hash %shard-for %shard-of-hash %bucket-index))

(defun %hash (key)
  (sxhash key))

(defun %shard-of-hash (cht hash)
  "The shard HASH belongs to."
  (let ((n (cht-shard-count cht)))
    (if (<= n 1)
        (aref (cht-shards cht) 0)
        (aref (cht-shards cht) (logand hash (cht-shard-mask cht))))))

(defun %shard-for (cht key)
  (%shard-of-hash cht (sxhash key)))

(defun %bucket-index (capacity hash)
  (declare (type fixnum capacity hash))
  (logand hash (1- capacity)))

(declaim (inline %chain-find))
(defun %chain-find (chain test key)
  "The cons in CHAIN whose car TEST matches KEY, or NIL.

Walked here rather than by ASSOC with a function object taken from the
table: a test SBCL can see as a constant is open-coded, a function in a
struct slot is an ordinary call per element - and this runs once per
dispatch-table lookup, seven to ten times per request."
  ;; IN, not ON: the bucket holds a list of (KEY . VALUE) conses, so the
  ;; element is the pair and its CAR is the key. Iterating the list cells
  ;; instead would compare against the pair and never match.
  (declare (optimize (speed 3) (safety 1))
           (type list chain))
  (case test
    (eq (loop for pair in chain
              when (eq key (car pair)) return pair))
    (eql (loop for pair in chain
               when (eql key (car pair)) return pair))
    (equal (loop for pair in chain
                 when (equal key (car pair)) return pair))
    (otherwise (assoc key chain :test (symbol-function test)))))

(defun %shard-get (shard test key hash)
  "Find KEY in SHARD. Returns (VALUES VALUE FOUND-P). Caller holds a lock."
  (let* ((buckets (shard-buckets shard))
         (idx (%bucket-index (shard-capacity shard) hash))
         (pair (%chain-find (aref buckets idx) test key)))
    (if pair
        (values (cdr pair) t)
        (values nil nil))))

(defun %shard-rehash (shard)
  "Grow SHARD's bucket vector and redistribute. Caller holds the write lock."
  (let* ((old (shard-buckets shard))
         (old-cap (length old))
         (new-cap (* 2 old-cap))
         (new (%make-buckets new-cap))
         (count 0))
    (dotimes (i old-cap)
      (dolist (pair (aref old i))
        (let* ((idx (%bucket-index new-cap (sxhash (car pair))))
               (chain (aref new idx)))
          (setf (aref new idx) (cons pair chain))
          (incf count))))
    (setf (shard-buckets shard) new
          (shard-capacity shard) new-cap
          (shard-count shard) count)))

(defun %shard-put (shard test key value hash)
  "Insert KEY -> VALUE. Returns VALUE. Caller holds the write lock."
  (let* ((buckets (shard-buckets shard))
         (capacity (shard-capacity shard))
         (idx (%bucket-index capacity hash))
         (chain (aref buckets idx))
         (pair (%chain-find chain test key)))
    (cond
      (pair
       (setf (cdr pair) value)
       value)
      (t
       (setf (aref buckets idx) (acons key value chain))
       (incf (shard-count shard))
       (when (> (shard-count shard)
                (floor (* capacity (shard-load-factor shard))))
         (%shard-rehash shard))
       value))))

(defun %shard-rem (shard test key hash)
  "Remove KEY. Returns T when present. Caller holds the write lock."
  (let* ((buckets (shard-buckets shard))
         (idx (%bucket-index (shard-capacity shard) hash))
         (chain (aref buckets idx))
         (pair (%chain-find chain test key)))
    (when pair
      (setf (aref buckets idx)
            (case test
              (eq (remove key chain :test #'eq :key #'car))
              (eql (remove key chain :test #'eql :key #'car))
              (equal (remove key chain :test #'equal :key #'car))
              (otherwise (remove key chain
                                 :test (symbol-function test)
                                 :key #'car))))
      (decf (shard-count shard))
      t)))

;;; ---- public API ----

(declaim (inline %lock-of))
(defun %lock-of (cht shard)
  (if (eq (cht-backend cht) :simd)
      (simd-shard-lock shard)
      (shard-lock shard)))

(defun cht-get (cht key)
  "Return (VALUES VALUE FOUND-P) for KEY."
  ;; SXHASH once: %SHARD-OF-HASH and the bucket index want the same value,
  ;; and it was computed twice for both.
  (let* ((hash (sxhash key))
         (shard (%shard-of-hash cht hash))
         (simd (eq (cht-backend cht) :simd)))
    (bordeaux-threads:with-lock-held
        ((if simd (simd-shard-lock shard) (shard-lock shard)))
      (if simd
          (%simd-get shard (cht-test-fn cht) key hash)
          (%shard-get shard (cht-test cht) key hash)))))

(defun cht-put (cht key value)
  "Store VALUE under KEY. Returns VALUE."
  (let* ((hash (sxhash key))
         (shard (%shard-of-hash cht hash))
         (simd (eq (cht-backend cht) :simd)))
    (bordeaux-threads:with-lock-held
        ((if simd (simd-shard-lock shard) (shard-lock shard)))
      (if simd
          (%simd-put shard (cht-test-fn cht) key value)
          (%shard-put shard (cht-test cht) key value hash)))))

(defun cht-rem (cht key)
  "Remove KEY. Returns T when it was present."
  (let* ((hash (sxhash key))
         (shard (%shard-of-hash cht hash))
         (simd (eq (cht-backend cht) :simd)))
    (bordeaux-threads:with-lock-held
        ((if simd (simd-shard-lock shard) (shard-lock shard)))
      (if simd
          (%simd-rem shard (cht-test-fn cht) key)
          (%shard-rem shard (cht-test cht) key hash)))))

(defun cht-clr (cht)
  "Remove every entry."
  (let ((shards (cht-shards cht))
        (simd (eq (cht-backend cht) :simd)))
    (dotimes (i (length shards))
      (let ((shard (aref shards i)))
        (bordeaux-threads:with-lock-held ((%lock-of cht shard))
          (if simd
              (let ((capacity (simd-shard-capacity shard)))
                (setf (simd-shard-meta shard)
                      (make-array capacity :element-type '(unsigned-byte 8)
                                  :initial-element +slot-empty+)
                      (simd-shard-keys shard) (make-array capacity :initial-element nil)
                      (simd-shard-vals shard) (make-array capacity :initial-element nil)
                      (simd-shard-count shard) 0
                      (simd-shard-tomb shard) 0))
              (let ((capacity (shard-capacity shard)))
                (setf (shard-buckets shard) (%make-buckets capacity)
                      (shard-count shard) 0)))))))
  nil)

(defun cht-count (cht)
  "The number of entries."
  (let ((total 0)
        (shards (cht-shards cht))
        (simd (eq (cht-backend cht) :simd)))
    (dotimes (i (length shards))
      (let ((shard (aref shards i)))
        (bordeaux-threads:with-lock-held ((%lock-of cht shard))
          (incf total (if simd
                          (simd-shard-count shard)
                          (shard-count shard))))))
    total))

(defun cht-map (function cht)
  "Call FUNCTION with KEY and VALUE for each entry."
  (let ((shards (cht-shards cht))
        (simd (eq (cht-backend cht) :simd)))
    (dotimes (i (length shards))
      (let ((shard (aref shards i)))
        (bordeaux-threads:with-lock-held ((%lock-of cht shard))
          (if simd
              (let* ((meta (simd-shard-meta shard))
                     (keys (simd-shard-keys shard))
                     (vals (simd-shard-vals shard)))
                (dotimes (j (length meta))
                  (unless (or (= (aref meta j) +slot-empty+)
                              (= (aref meta j) +slot-tomb+))
                    (funcall function (aref keys j) (aref vals j)))))
              (let ((buckets (shard-buckets shard)))
                (dotimes (j (length buckets))
                  (dolist (pair (aref buckets j))
                    (funcall function (car pair) (cdr pair)))))))))))

(defun cht-keys (cht)
  "A fresh list of the table's keys."
  (let ((acc '()))
    (cht-map (lambda (k v) (declare (ignore v)) (push k acc)) cht)
    acc))

(defun cht-values (cht)
  "A fresh list of the table's values."
  (let ((acc '()))
    (cht-map (lambda (k v) (declare (ignore k)) (push v acc)) cht)
    acc))

(defmacro with-cht-lock ((cht key) &body body)
  "Run BODY under the shard lock KEY belongs to."
  (let ((shard (gensym "SHARD")))
    `(let ((,shard (%shard-for ,cht ,key)))
       (bordeaux-threads:with-lock-held ((%lock-of ,cht ,shard))
         ,@body))))

;;; ---- CL-compatible API ----

(defun cht-gethash (key cht)
  "Like GETHASH: (VALUES VALUE PRESENT-P)."
  (cht-get cht key))

(defun (setf cht-gethash) (value key cht &optional default)
  "Like (SETF (GETHASH KEY TABLE)), accepting the DEFAULT that INCF and
CALLF read through."
  (declare (ignore default))
  (cht-put cht key value))

(defun cht-remhash (key cht)
  "Like REMHASH: remove KEY, return T when present."
  (cht-rem cht key))

(defun cht-clrhash (cht)
  "Like CLRHASH."
  (cht-clr cht))

(defun cht-maphash (function cht)
  "Like MAPHASH: call FUNCTION with KEY and VALUE."
  (cht-map function cht))

(defun cht-hash-table-count (cht)
  "Like HASH-TABLE-COUNT."
  (cht-count cht))
