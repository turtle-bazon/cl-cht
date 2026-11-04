(in-package #:cl-cht)

;;; Concurrent hash table for Common Lisp.
;;;
;;; Portable: bordeaux-threads only. No implementation-specific code.
;;;
;;; The table is a vector of SHARDS. Each shard owns its own bucket vector,
;;; its own lock, and its own count. A key belongs to exactly one shard, so
;;; shard operations never touch another shard's state and never take more
;;; than one lock. That makes rehash safe (it happens under that shard's
;;; lock) and lock ordering irrelevant (no two locks are ever held).
;;;
;;; Two modes:
;;;   :synchronized — one shard, one lock (simplest, fully general)
;;;   :sharded      — N shards, N locks (fast path, contention / N)
;;;
;;; Buckets are alists (chaining). No SBCL hash tables are used, so the
;;; SBCL concurrent-grow bug cannot occur.

(defstruct (shard (:constructor %make-shard-struct))
  (lock nil)
  (buckets nil)                ; simple-vector of alists
  (capacity 64 :type fixnum)
  (count 0 :type fixnum)
  (load-factor 0.75 :type single-float))

(defstruct (cht (:constructor %make-cht))
  (mode :synchronized :type (member :synchronized :sharded))
  (test 'eql :type symbol)
  (test-fn #'eql :type function)
  (shard-count 1 :type fixnum)
  (shards nil))                ; simple-vector of shards

(defun %resolve-test (test)
  (case test
    (eq #'eq)
    (eql #'eql)
    (equal #'equal)
    (equalp #'equalp)
    (t (error "cl-cht: unsupported test ~S (use EQ, EQL, EQUAL, EQUALP)" test))))

(defun %make-buckets (capacity)
  (make-array capacity :initial-element nil :element-type t))

(defun %make-shard (test-fn capacity)
  (%make-shard-struct :lock (bordeaux-threads:make-lock "cht-shard")
                      :buckets (%make-buckets capacity)
                      :capacity capacity))

(defun make-cht (&key (test 'eql) (size 64) (mode :synchronized) (shards 16))
  "Create a concurrent hash table.

TEST is one of EQ, EQL, EQUAL, EQUALP.
SIZE is the expected number of entries (used to size the shards).
MODE is :synchronized (one lock) or :sharded (SHARDS locks).
SHARDS is the number of shards in :sharded mode (ignored otherwise)."
  (let* ((n (if (eq mode :sharded) (max 1 shards) 1))
         (per-shard (max 8 (ceiling (max 1 size) n)))
         (test-fn (%resolve-test test))
         (table (%make-cht :mode mode :test test :test-fn test-fn
                           :shard-count n)))
    (let ((v (make-array n)))
      (dotimes (i n)
        (setf (aref v i) (%make-shard test-fn per-shard)))
      (setf (cht-shards table) v))
    table))

(declaim (inline %shard-for %bucket-index))

(defun %shard-for (cht key)
  (let ((n (cht-shard-count cht)))
    (if (<= n 1)
        (aref (cht-shards cht) 0)
        (aref (cht-shards cht) (mod (sxhash key) n)))))

(defun %bucket-index (capacity key)
  (declare (type fixnum capacity))
  (mod (sxhash key) capacity))

(defun %shard-buckets (shard)
  (shard-buckets shard))

(defun %shard-get (shard test-fn key)
  "Find KEY in SHARD. Returns (VALUES VALUE FOUND-P). Caller holds the lock."
  (let* ((buckets (shard-buckets shard))
         (idx (%bucket-index (shard-capacity shard) key))
         (pair (assoc key (aref buckets idx) :test test-fn)))
    (if pair
        (values (cdr pair) t)
        (values nil nil))))

(defun %shard-rehash (shard test-fn)
  "Grow SHARD's bucket vector and redistribute. Caller holds the lock."
  (let* ((old (shard-buckets shard))
         (old-cap (length old))
         (new-cap (* 2 old-cap))
         (new (%make-buckets new-cap))
         (count 0))
    (dotimes (i old-cap)
      (dolist (pair (aref old i))
        (let* ((idx (%bucket-index new-cap (car pair)))
               (chain (aref new idx)))
          (setf (aref new idx) (cons pair chain))
          (incf count))))
    (setf (shard-buckets shard) new
          (shard-capacity shard) new-cap
          (shard-count shard) count)))

(defun %shard-put (shard test-fn key value)
  "Insert KEY -> VALUE. Returns VALUE. Caller holds the lock."
  (let* ((buckets (shard-buckets shard))
         (capacity (shard-capacity shard))
         (idx (%bucket-index capacity key))
         (chain (aref buckets idx))
         (pair (assoc key chain :test test-fn)))
    (cond
      (pair
       (setf (cdr pair) value)
       value)
      (t
       (setf (aref buckets idx) (acons key value chain))
       (incf (shard-count shard))
       ;; Grow when the chain load passes the threshold.
       (when (> (shard-count shard)
                (floor (* capacity (shard-load-factor shard))))
         (%shard-rehash shard test-fn))
       value))))

(defun %shard-rem (shard test-fn key)
  "Remove KEY. Returns (VALUES REMOVED-P). Caller holds the lock."
  (let* ((buckets (shard-buckets shard))
         (idx (%bucket-index (shard-capacity shard) key))
         (chain (aref buckets idx))
         (pair (assoc key chain :test test-fn)))
    (when pair
      (setf (aref buckets idx) (remove key chain :test test-fn :key #'car))
      (decf (shard-count shard))
      t)))

;;; ---- public API ----

(defun cht-get (cht key)
  "Return (VALUES VALUE FOUND-P) for KEY."
  (let ((shard (%shard-for cht key)))
    (bordeaux-threads:with-lock-held ((shard-lock shard))
      (%shard-get shard (cht-test-fn cht) key))))

(defun cht-put (cht key value)
  "Store VALUE under KEY. Returns VALUE."
  (let ((shard (%shard-for cht key)))
    (bordeaux-threads:with-lock-held ((shard-lock shard))
      (%shard-put shard (cht-test-fn cht) key value))))

(defun cht-rem (cht key)
  "Remove KEY. Returns T when it was present."
  (let ((shard (%shard-for cht key)))
    (bordeaux-threads:with-lock-held ((shard-lock shard))
      (%shard-rem shard (cht-test-fn cht) key))))

(defun cht-clr (cht)
  "Remove every entry."
  (let ((shards (cht-shards cht)))
    (dotimes (i (length shards))
      (let ((shard (aref shards i)))
        (bordeaux-threads:with-lock-held ((shard-lock shard))
          (let ((capacity (shard-capacity shard)))
            (setf (shard-buckets shard) (%make-buckets capacity)
                  (shard-count shard) 0))))))
  nil)

(defun cht-count (cht)
  "The number of entries (acquires every shard lock in turn)."
  (let ((total 0)
        (shards (cht-shards cht)))
    (dotimes (i (length shards))
      (let ((shard (aref shards i)))
        (bordeaux-threads:with-lock-held ((shard-lock shard))
          (incf total (shard-count shard)))))
    total))

(defun cht-map (function cht)
  "Call FUNCTION with KEY and VALUE for each entry.

FUNCTION runs under the shard lock, so it must not call back into CHT or
block: it exists for snapshot reads, not for arbitrary work."
  (let ((shards (cht-shards cht)))
    (dotimes (i (length shards))
      (let ((shard (aref shards i)))
        (bordeaux-threads:with-lock-held ((shard-lock shard))
          (let ((buckets (shard-buckets shard)))
            (dotimes (j (length buckets))
              (dolist (pair (aref buckets j))
                (funcall function (car pair) (cdr pair))))))))))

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
  "Run BODY under the shard lock KEY belongs to, then evaluate BODY.

For compound operations that must be atomic (check-then-act)."
  (let ((shard (gensym "SHARD")))
    `(let ((,shard (%shard-for ,cht ,key)))
       (bordeaux-threads:with-lock-held ((shard-lock ,shard))
         ,@body))))

;;; ---- CL-compatible API (same call shape as GETHASH & friends) ----
;;;
;;; These let a call site switch from a CL hash table to a concurrent one by
;;; changing only the constructor and the function names, with arguments in
;;; the familiar order (KEY before TABLE).

(defun cht-gethash (key cht)
  "Like GETHASH: (VALUES VALUE PRESENT-P)."
  (cht-get cht key))

(defun (setf cht-gethash) (value key cht)
  "Like (SETF (GETHASH KEY TABLE))."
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
