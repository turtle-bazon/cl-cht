;;;; cl-cht benchmark: concurrent hash tables against SBCL's
;;;; :synchronized hash tables.
;;;;
;;;; Runs on SBCL only, because the comparison depends on
;;;; (MAKE-HASH-TABLE :SYNCHRONIZED T) and on SBCL's allocation counter.
;;;;
;;;; Usage from the repository root:
;;;;
;;;;   sh benchmark/run.sh
;;;;
;;;; or, with quicklisp already loaded:
;;;;
;;;;   sbcl --dynamic-space-size 2048 --load ~/quicklisp/setup.lisp \
;;;;        --load benchmark/bench.lisp
;;;;
;;;; Every measurement is wall-clock over three repetitions; the table
;;;; reports the median.  A full GC runs before each timed region and the
;;;; bytes consed during it are recorded.  Operations go through a function
;;;; slot for every implementation, so no one is charged or credited for the
;;;; call shape.

(require :asdf)

#-sbcl
(error "This benchmark needs SBCL: it compares against SBCL's synchronized hash tables.")

(asdf:load-asd (merge-pathnames "../cl-cht.asd" *load-truename*))
(asdf:load-system :cl-cht)
(unless (find-package :bordeaux-threads)
  (error "bordeaux-threads is required; load quicklisp/setup.lisp first."))

(defpackage #:cl-cht-bench
  (:use #:cl))

(in-package #:cl-cht-bench)

(defparameter *entries* 100000
  "Entries in the pre-populated tables.")
(defparameter *single-ops* 2000000
  "Lookups or updates in one single-threaded measurement.")
(defparameter *read-ops* 1000000
  "Lookups per thread in a read-scaling measurement.")
(defparameter *write-ops* 200000
  "Inserts per thread in a write-scaling measurement.")
(defparameter *mixed-ops* 500000
  "Operations per thread in the 90% read / 10% write measurement.")
(defparameter *reps* 3)
(defparameter *write-rounds* 5
  "Fresh tables per insert/remove measurement.  A 100k insert takes only a
few milliseconds, close to the 1 ms clock tick; five rounds keep the timing
well above the resolution without changing per-operation cost.")
(defparameter *access-size* 65536
  "Size of the pseudo-random key-access vector; a power of two.")

;;; ---------------------------------------------------------------- plumbing

(defstruct bench
  (name "" :type string)
  (thread-safe-p t)
  (make nil :type function)
  (get nil :type function)
  (put nil :type function)
  (rem nil :type function))

(defun sb-bench (name &key synchronized)
  (make-bench
   :name name
   :thread-safe-p (not (null synchronized))
   :make (if synchronized
              (lambda (size)
                (make-hash-table :test 'eql :size size :synchronized t))
              (lambda (size)
                (make-hash-table :test 'eql :size size)))
   :get (lambda (table key) (gethash key table))
   :put (lambda (table key value) (setf (gethash key table) value))
   :rem (lambda (table key) (remhash key table))))

(defun cht-bench (name mode &key (shards 16))
  (make-bench
   :name name
   :make (lambda (size)
           ;; The chained table rehashes at a 0.75 load factor, so :SIZE
           ;; entries alone do not reserve room for :SIZE entries.  SBCL's
           ;; :SIZE does; ask cl-cht for twice as many so both start with
           ;; enough buckets for the run and the measurement is of the
           ;; operation, not of a resize.  The SIMD table already reserves
           ;; well beyond the entry count in MAKE-CHT.
           (cl-cht:make-cht :test 'eql
                            :size (if (eq mode :simd) size (* 2 size))
                            :mode mode :shards shards))
   :get (lambda (table key) (cl-cht:cht-gethash key table))
   :put (lambda (table key value)
          (setf (cl-cht:cht-gethash key table) value))
   :rem (lambda (table key) (cl-cht:cht-remhash key table))))

(defun seconds-since (start)
  (/ (float (- (get-internal-real-time) start) 1d0)
     internal-time-units-per-second))

(defun median (values)
  (let ((sorted (sort (copy-list values) #'<)))
    (nth (floor (length sorted) 2) sorted)))

(defun mops (operations seconds)
  (if (plusp seconds) (/ operations seconds 1d0 1000000d0) 0d0))

(defun cpu-count ()
  (or (ignore-errors
        (with-open-file (stream "/proc/cpuinfo")
          (loop for line = (read-line stream nil nil)
                while line
                count (search "processor" line))))
      1))

(defun thread-counts ()
  (let* ((cpus (max 1 (cpu-count)))
         (counts (remove-duplicates
                  (remove-if (lambda (n) (> n cpus))
                             (list 1 2 4 cpus))
                  :test #'=)))
    (sort counts #'<)))

(defun avx2-p ()
  (and (find-package :sb-cpu-features)
       (let ((var (find-symbol "AVX2-SUPPORTED" :sb-cpu-features)))
         ;; AVX2-SUPPORTED is an alien variable (a symbol macro), so EVAL is
         ;; the portable way to read it from here.
         (and var (ignore-errors (plusp (eval var)))))))

;;; A deterministic access pattern: an LCG over the key space.  Precomputing
;;; it keeps the timed loop to one array read and one LOGAND, and every
;;; implementation sees exactly the same sequence.
(defparameter *access*
  (let ((v (make-array *access-size* :element-type 'fixnum))
        (state 123456789))
    (dotimes (i *access-size* v)
      (setf state (ldb (byte 32 0) (+ (* state 1664525) 1013904223)))
      (setf (aref v i) (mod state *entries*)))))

(defun fill-keys (bench table count)
  (let ((put (bench-put bench)))
    (dotimes (i count)
      (funcall put table i i)))
  table)

(defun make-filled (bench count)
  (fill-keys bench (funcall (bench-make bench) count) count))

(defun run-threads (n state thunk)
  "Run THUNK with STATE and thread index on N threads, released together.
Returns (values wall-seconds bytes-consed)."
  (let ((ready (bordeaux-threads:make-semaphore))
        (go (bordeaux-threads:make-semaphore))
        (errors (make-array n :initial-element nil))
        (threads (make-array n)))
    (dotimes (i n)
      (let ((index i))
        (setf (aref threads i)
              (bordeaux-threads:make-thread
               (lambda ()
                 (handler-case
                     (progn
                       (bordeaux-threads:signal-semaphore ready)
                       (bordeaux-threads:wait-on-semaphore go)
                       (funcall thunk state index))
                   (error (e)
                     (setf (aref errors index) e))))
               :name (format nil "cl-cht-bench-~D" i)))))
    (dotimes (i n)
      (bordeaux-threads:wait-on-semaphore ready))
    (sb-ext:gc :full t)
    (let ((start (get-internal-real-time))
          (consed-at-start (sb-ext:get-bytes-consed)))
      (dotimes (i n)
        (bordeaux-threads:signal-semaphore go))
      (dotimes (i n)
        (bordeaux-threads:join-thread (aref threads i)))
      (let ((seconds (seconds-since start))
            (consed (- (sb-ext:get-bytes-consed) consed-at-start)))
        (dotimes (i n)
          (when (aref errors i)
            (error (aref errors i))))
        (values seconds consed)))))

(defun measure (setup thunk &key warmup)
  "Run THUNK on (SETUP) for *REPS*, returning (values median-seconds
median-bytes-consed).  With WARMUP, one untimed call runs first."
  (when warmup
    (funcall thunk (funcall setup)))
  (let ((times nil)
        (allocs nil))
    (dotimes (rep *reps*)
      (let ((state (funcall setup)))
        (sb-ext:gc :full t)
        (let ((start (get-internal-real-time))
              (consed-at-start (sb-ext:get-bytes-consed)))
          (funcall thunk state)
          (push (seconds-since start) times)
          (push (- (sb-ext:get-bytes-consed) consed-at-start) allocs))))
    (values (median times) (median allocs))))

(defun measure-parallel (setup thunk threads &key warmup)
  (when warmup
    (run-threads threads (funcall setup) thunk))
  (let ((times nil)
        (allocs nil))
    (dotimes (rep *reps*)
      (let ((state (funcall setup)))
        (multiple-value-bind (seconds consed)
            (run-threads threads state thunk)
          (push seconds times)
          (push consed allocs))))
    (values (median times) (median allocs))))

;;; -------------------------------------------------------------- workloads

(defun measure-get-hit (bench)
  (measure (lambda () (make-filled bench *entries*))
           (lambda (table)
             (let ((get (bench-get bench))
                   (access *access*)
                   (mask (1- *access-size*)))
               (declare (type function get)
                        (type (simple-array fixnum (*)) access)
                        (type fixnum mask))
               (dotimes (i *single-ops*)
                 (funcall get table (aref access (logand i mask))))))
           :warmup t))

(defun measure-get-miss (bench)
  (measure (lambda () (make-filled bench *entries*))
           (lambda (table)
             (let ((get (bench-get bench))
                   (access *access*)
                   (mask (1- *access-size*))
                   (base *entries*))
               (declare (type function get)
                        (type (simple-array fixnum (*)) access)
                        (type fixnum mask base))
               (dotimes (i *single-ops*)
                 (funcall get table
                          (+ base (aref access (logand i mask)))))))
           :warmup t))

(defun measure-put-existing (bench)
  (measure (lambda () (make-filled bench *entries*))
           (lambda (table)
             (let ((put (bench-put bench))
                   (access *access*)
                   (mask (1- *access-size*)))
               (declare (type function put)
                        (type (simple-array fixnum (*)) access)
                        (type fixnum mask))
               (dotimes (i *single-ops*)
                 (funcall put table (aref access (logand i mask)) i))))
           :warmup t))

(defun measure-put-new (bench)
  (measure (lambda ()
             (loop repeat *write-rounds*
                   collect (funcall (bench-make bench) *entries*)))
           (lambda (tables)
             (let ((put (bench-put bench)))
               (dolist (table tables)
                 (dotimes (i *entries*)
                   (funcall put table i i)))))
           :warmup t))

(defun measure-rem (bench)
  (measure (lambda ()
             (loop repeat *write-rounds*
                   collect (make-filled bench *entries*)))
           (lambda (tables)
             (let ((rem (bench-rem bench)))
               (dolist (table tables)
                 (dotimes (i *entries*)
                   (funcall rem table i)))))
           :warmup nil))

(defun read-thunk (bench)
  (let ((get (bench-get bench))
        (access *access*)
        (mask (1- *access-size*))
        (ops *read-ops*))
    (lambda (table thread)
      (let ((offset (* thread 4099)))
        (dotimes (i ops)
          (funcall get table
                   (aref access (logand (+ i offset) mask))))))))

(defun write-thunk (bench)
  (let ((put (bench-put bench))
        (ops *write-ops*))
    (lambda (table thread)
      (let ((base (* thread ops)))
        (dotimes (i ops)
          (funcall put table (+ base i) i))))))

(defun mixed-thunk (bench)
  (let ((get (bench-get bench))
        (put (bench-put bench))
        (access *access*)
        (mask (1- *access-size*))
        (ops *mixed-ops*)
        (entries *entries*))
    (lambda (table thread)
      (let ((read-offset (* thread 4099))
            (write-base (* thread (ceiling ops 10))))
        (dotimes (i ops)
          (if (< (mod i 10) 9)
              (funcall get table
                       (aref access (logand (+ i read-offset) mask)))
              (funcall put table
                       (+ entries write-base (floor i 10))
                       i)))))))

;;; ---------------------------------------------------------------- reports

(defun format-number (value)
  (format nil "~,2F" value))

(defun print-table (title headers rows)
  (format t "~%~A~%" title)
  (let* ((all (cons headers rows))
         (widths (mapcar (lambda (column)
                           (reduce #'max (mapcar #'length column)))
                         (apply #'mapcar #'list all))))
    (flet ((line (cells)
             (format t "|")
             (loop for cell in cells
                   for width in widths
                   do (format t " ~VA |" width cell))
             (terpri)))
      (line headers)
      (format t "|")
      (loop for width in widths
            do (format t " ~VA |" width (make-string width :initial-element #\-)))
      (terpri)
      (dolist (row rows)
        (line row)))))

(defun single-table (impls)
  (let ((rows nil))
    (dolist (bench impls)
      (multiple-value-bind (get-hit-seconds get-hit-consed)
          (measure-get-hit bench)
        (declare (ignore get-hit-consed))
        (multiple-value-bind (get-miss-seconds get-miss-consed)
            (measure-get-miss bench)
          (declare (ignore get-miss-consed))
          (multiple-value-bind (put-old-seconds put-old-consed)
              (measure-put-existing bench)
            (declare (ignore put-old-consed))
            (multiple-value-bind (put-new-seconds put-new-consed)
                (measure-put-new bench)
              (multiple-value-bind (rem-seconds rem-consed)
                  (measure-rem bench)
                (declare (ignore rem-consed))
                (let ((inserts (* *entries* *write-rounds*)))
                  (push (list (bench-name bench)
                              (format-number
                               (mops *single-ops* get-hit-seconds))
                              (format-number
                               (mops *single-ops* get-miss-seconds))
                              (format-number
                               (mops *single-ops* put-old-seconds))
                              (format-number
                               (mops inserts put-new-seconds))
                              (format-number
                               (/ put-new-consed inserts))
                              (format-number
                               (mops inserts rem-seconds)))
                        rows))))))))
    (print-table
     (format nil "Single thread, ~:D entries, Mops/s (2M get/put, 5x100k insert/remove; median of ~D)"
             *entries* *reps*)
     '("implementation" "get hit" "get miss" "put old" "put new" "B/insert" "remove")
     (nreverse rows))))

(defun scaling-table (impls title thunk ops-per-thread setup)
  (let ((rows nil))
    (dolist (threads (thread-counts))
      (let ((row (list (format nil "~D" threads))))
        (dolist (bench impls)
          (multiple-value-bind (seconds consed)
              (measure-parallel (lambda () (funcall setup bench threads))
                                (funcall thunk bench threads)
                                threads
                                :warmup nil)
            (declare (ignore consed))
            (push (format-number (mops (* threads ops-per-thread) seconds))
                  row)))
        (push (nreverse row) rows)))
    (print-table
     (format nil "~A (~:D ops per thread, Mops/s, median of ~D)"
             title ops-per-thread *reps*)
     (cons "threads" (mapcar #'bench-name impls))
     (nreverse rows))))

(defun shard-table ()
  (let ((rows nil)
        (threads (reduce #'max (thread-counts))))
    (dolist (shards '(1 4 16 64 256))
      (let* ((bench (cht-bench (format nil "~D" shards) :sharded :shards shards))
             (read-seconds
               (measure-parallel
                (lambda () (make-filled bench *entries*))
                (read-thunk bench) threads))
             (write-seconds
               (measure-parallel
                (lambda () (funcall (bench-make bench)
                                    (* threads *write-ops*)))
                (write-thunk bench) threads)))
        (push (list (format nil "~D" shards)
                    (format-number (mops (* threads *read-ops*) read-seconds))
                    (format-number (mops (* threads *write-ops*) write-seconds)))
              rows)))
    (print-table
     (format nil ":sharded at ~D threads, by shard count (Mops/s, median of ~D)"
             threads *reps*)
     '("shards" "read" "write")
     (nreverse rows))))

(defun banner (impls)
  (format t "cl-cht benchmark~%")
  (format t "  cl-cht source: ~A~%" (asdf:system-source-directory :cl-cht))
  (let ((cpu-features (asdf:find-system :sb-cpu-features nil)))
    (when cpu-features
      (format t "  sb-cpu-features: ~A~%"
              (asdf:system-source-directory cpu-features))))
  (format t "  SBCL ~A, ~A, ~D logical CPU~:P~%"
          (lisp-implementation-version)
          (machine-type)
          (cpu-count))
  (format t "  AVX2: ~:[no~;yes~], cl-cht SIMD backend: ~:[no~;yes~]~%"
          (avx2-p) cl-cht:*simd-available-p*)
  (format t "  implementations: ~{~A~^, ~}~%"
          (mapcar #'bench-name impls)))

(defun main ()
  (let ((impls
          (remove nil
                  (list (sb-bench "sb-hash" :synchronized nil)
                        (sb-bench "sb-sync" :synchronized t)
                        (cht-bench "cht-sync" :synchronized)
                        (cht-bench "cht-sharded" :sharded :shards 16)
                        (when cl-cht:*simd-available-p*
                          (cht-bench "cht-simd" :simd :shards 16))))))
    (banner impls)
    (single-table impls)
    (let ((parallel-impls (remove-if-not #'bench-thread-safe-p impls)))
      (scaling-table parallel-impls "Read scaling"
                     (lambda (bench threads)
                       (declare (ignore threads))
                       (read-thunk bench))
                     *read-ops*
                     (lambda (bench threads)
                       (declare (ignore threads))
                       (make-filled bench *entries*)))
      (scaling-table parallel-impls "Disjoint-key write scaling"
                     (lambda (bench threads)
                       (declare (ignore threads))
                       (write-thunk bench))
                     *write-ops*
                     (lambda (bench threads)
                       (funcall (bench-make bench)
                                (* threads *write-ops*))))
      (scaling-table parallel-impls "90% read / 10% write scaling"
                     (lambda (bench threads)
                       (declare (ignore threads))
                       (mixed-thunk bench))
                     *mixed-ops*
                     (lambda (bench threads)
                       (make-filled bench
                                    (+ *entries*
                                       (* threads (ceiling *mixed-ops* 10)))))))
    (shard-table))
  (format t "~%Done.~%"))

(main)
