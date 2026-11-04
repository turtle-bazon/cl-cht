(in-package #:cl-cht)

;;; SIMD-probed open-addressing hash table.
;;;
;;; Written fresh for cl-cht. The SIMD intrinsics live in
;;; SB-CPU-FEATURES.SIMD; this file is the table.
;;;
;;; A table is a vector of SHARDS. Each shard owns a metadata byte vector,
;;; parallel key/value vectors, and a lock. A slot is EMPTY (#x80), a
;;; TOMBSTONE (#xFE), or OCCUPIED (0..127: the low seven hash bits, "h2").
;;;
;;; A lookup scans one aligned group of sixteen metadata bytes with SSE2:
;;; one broadcast, one compare and one move-mask dispose of fifteen slots
;;; at once, and only the h2 survivors get a full key comparison. A group
;;; with no EMPTY slot keeps the probe going; one with an EMPTY slot ends
;;; it. Writes take the shard lock, and so do reads, because a resize swaps
;;; the three vectors together.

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

(declaim (inline %h2 %group-base))
(defun %h2 (hash)
  (logand hash #x7f))

(defun %group-base (slot)
  (logand slot (lognot (1- +simd-group+))))

(defun %eq-mask/sse2 (meta base byte)
  "Bits set for slots at BASE whose metadata byte equals BYTE (SSE2)."
  (sb-cpu-features:%sse2-movemask
   (sb-cpu-features:%sse2=
    (sb-cpu-features:%sse2-load meta base)
    (sb-cpu-features:%sse2-broadcast-byte byte))))

#+sb-cpu-features-avx2
(defun %eq-mask/avx2 (meta base byte)
  "As %EQ-MASK/SSE2, but broadcasting the byte with AVX2."
  (sb-cpu-features:%sse2-movemask
   (sb-cpu-features:%sse2=
    (sb-cpu-features:%sse2-load meta base)
    (sb-cpu-features:%avx2-broadcast byte))))

;; Selection goes through SB-CPU-FEATURES and is evaluated per call, so a
;; restart on a different machine (or WITH-CPU-FEATURES-DISABLED) is
;; respected. The AVX2 clause is only compiled when the assembler emitted
;; the VOP, which is what the SB-CPU-FEATURES-SIMD system gates on.
(sb-cpu-features:define-cpu-dispatch select-eq-mask
  #+sb-cpu-features-avx2 (:avx2 %eq-mask/avx2)
  (:default %eq-mask/sse2))

;; Image restart can move the image to a machine with different features, and
;; SB-EXT:*INIT-HOOKS* is a stack (later hooks run first), so re-probe
;; explicitly before the dispatcher trusts the cached list. The dispatcher
;; still re-evaluates per call, so WITH-CPU-FEATURES-DISABLED is respected.
#+sbcl
(defun refresh-simd-dispatch ()
  (sb-cpu-features:refresh-cpu-features))

#+sbcl
(pushnew 'refresh-simd-dispatch sb-ext:*init-hooks*)

(defun %high-mask (meta base)
  "Bits set for slots at BASE whose metadata byte has the high bit."
  (sb-cpu-features:%sse2-movemask
   (sb-cpu-features:%sse2-load meta base)))

(defun %lowest-bit (mask)
  (sb-cpu-features:bsf/16 (logand mask #xffff)))

(defun %make-simd-shard (capacity)
  (let ((capacity (max +simd-group+ capacity)))
    (%make-simd-shard-struct :lock (bordeaux-threads:make-lock "cl-cht-simd-shard")
                      :meta (make-array capacity :element-type '(unsigned-byte 8)
                                        :initial-element +slot-empty+)
                      :keys (make-array capacity :initial-element nil)
                      :vals (make-array capacity :initial-element nil)
                      :capacity capacity)))

(defun %simd-get (shard test key hash)
  "Return (VALUES VALUE FOUND-P). Caller holds the lock."
  (let* ((meta (simd-shard-meta shard))
         (keys (simd-shard-keys shard))
         (vals (simd-shard-vals shard))
         (capacity (simd-shard-capacity shard))
         (mask (1- capacity))
         (h2 (%h2 hash))
         (eq-mask (select-eq-mask))
         (start (%group-base (logand hash mask))))
    (loop for offset from 0 below capacity by +simd-group+
          for pos = (logand (+ start offset) mask)
          do (let ((cand (funcall eq-mask meta pos h2)))
               (loop while (plusp cand)
                     for bit = (%lowest-bit cand)
                     for slot = (+ pos bit)
                     do (when (funcall test key (aref keys slot))
                          (return-from %simd-get
                            (values (aref vals slot) t)))
                        (setf cand (logand cand (1- cand)))))
             (when (plusp (funcall eq-mask meta pos +slot-empty+))
               (return (values nil nil))))))

(defun %simd-find-writable (shard test key hash)
  "Find the slot for KEY, or a writable slot to insert it in.
Returns (VALUES SLOT FOUND-P TOMB-SLOT). Caller holds the lock."
  (let* ((meta (simd-shard-meta shard))
         (keys (simd-shard-keys shard))
         (capacity (simd-shard-capacity shard))
         (mask (1- capacity))
         (h2 (%h2 hash))
         (eq-mask (select-eq-mask))
         (start (%group-base (logand hash mask)))
         (tomb nil))
    (loop for offset from 0 below capacity by +simd-group+
          for pos = (logand (+ start offset) mask)
          do ;; Existing key in this group?
             (let ((cand (funcall eq-mask meta pos h2)))
               (loop while (plusp cand)
                     for bit = (%lowest-bit cand)
                     for slot = (+ pos bit)
                     do (when (funcall test key (aref keys slot))
                          (return-from %simd-find-writable
                            (values slot t tomb)))
                        (setf cand (logand cand (1- cand)))))
             ;; First writable (empty or tombstone) slot in this group?
             (let* ((writable (%high-mask meta pos))
                    (slot (and (plusp writable) (+ pos (%lowest-bit writable)))))
               (when slot
                 (cond ((= (aref meta slot) +slot-tomb+)
                        (unless tomb (setf tomb slot)))
                       (t                    ; empty: probe ends here
                        (return-from %simd-find-writable
                          (values (or tomb slot) nil tomb)))))))))

(defun %simd-rehash (shard test)
  "Double SHARD's capacity and reinsert every live entry. Lock held."
  (let* ((old-meta (simd-shard-meta shard))
         (old-keys (simd-shard-keys shard))
         (old-vals (simd-shard-vals shard))
         (old-cap (simd-shard-capacity shard))
         (new-cap (* 2 old-cap))
         (new-meta (make-array new-cap :element-type '(unsigned-byte 8)
                               :initial-element +slot-empty+))
         (new-keys (make-array new-cap :initial-element nil))
         (new-vals (make-array new-cap :initial-element nil))
         (mask (1- new-cap))
         (count 0))
    (dotimes (i old-cap)
      (let ((m (aref old-meta i)))
        (unless (or (= m +slot-empty+) (= m +slot-tomb+))
          (let* ((key (aref old-keys i))
                 (hash (sxhash key))
                 (h2 (%h2 hash))
                 (start (%group-base (logand hash mask))))
            (loop for offset from 0 below new-cap by +simd-group+
                  for pos = (logand (+ start offset) mask)
                  do (let ((writable (%high-mask new-meta pos)))
                       (when (plusp writable)
                         (let ((slot (+ pos (%lowest-bit writable))))
                           (setf (aref new-meta slot) h2
                                 (aref new-keys slot) key
                                 (aref new-vals slot) (aref old-vals i))
                           (incf count)
                           (return)))))))))
    (setf (simd-shard-meta shard) new-meta
          (simd-shard-keys shard) new-keys
          (simd-shard-vals shard) new-vals
          (simd-shard-capacity shard) new-cap
          (simd-shard-count shard) count
          (simd-shard-tomb shard) 0)))

(defun %simd-put (shard test key value)
  "Insert or update KEY. Caller holds the lock. Returns VALUE."
  (let* ((hash (sxhash key))
         (h2 (%h2 hash)))
    (multiple-value-bind (slot found tomb)
        (%simd-find-writable shard test key hash)
      ;; A shard full of tombstones can have no writable slot; grow and retry.
      (when (null slot)
        (%simd-rehash shard test)
        (multiple-value-setq (slot found tomb)
          (%simd-find-writable shard test key hash)))
      (when found
        (setf (aref (simd-shard-vals shard) slot) value)
        (return-from %simd-put value))
      (when (and tomb (= (aref (simd-shard-meta shard) slot) +slot-tomb+))
        (decf (simd-shard-tomb shard)))
      (setf (aref (simd-shard-meta shard) slot) h2
            (aref (simd-shard-keys shard) slot) key
            (aref (simd-shard-vals shard) slot) value)
      (incf (simd-shard-count shard))
      (when (> (* 2 (+ (simd-shard-count shard) (simd-shard-tomb shard)))
               (simd-shard-capacity shard))
        (%simd-rehash shard test))
      value)))

(defun %simd-rem (shard test key)
  "Remove KEY. Caller holds the lock. Returns T when present."
  (let* ((hash (sxhash key))
         (meta (simd-shard-meta shard))
         (keys (simd-shard-keys shard))
         (vals (simd-shard-vals shard))
         (capacity (simd-shard-capacity shard))
         (mask (1- capacity))
         (h2 (%h2 hash))
         (eq-mask (select-eq-mask))
         (start (%group-base (logand hash mask))))
    (loop for offset from 0 below capacity by +simd-group+
          for pos = (logand (+ start offset) mask)
          do (let ((cand (funcall eq-mask meta pos h2)))
               (loop while (plusp cand)
                     for bit = (%lowest-bit cand)
                     for slot = (+ pos bit)
                     do (when (funcall test key (aref keys slot))
                          (setf (aref meta slot) +slot-tomb+
                                (aref keys slot) nil
                                (aref vals slot) nil)
                          (decf (simd-shard-count shard))
                          (incf (simd-shard-tomb shard))
                          (when (> (* 2 (+ (simd-shard-count shard)
                                           (simd-shard-tomb shard)))
                                   (simd-shard-capacity shard))
                            (%simd-rehash shard test))
                          (return-from %simd-rem t))
                        (setf cand (logand cand (1- cand)))))
             (when (plusp (funcall eq-mask meta pos +slot-empty+))
               (return nil)))))
