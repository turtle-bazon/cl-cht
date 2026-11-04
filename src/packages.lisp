(defpackage #:cl-cht
  (:use #:cl)
  (:export #:make-cht
           #:cht-get
           #:cht-put
           #:cht-rem
           #:cht-clr
           #:cht-count
           #:cht-test
           #:cht-mode
           #:cht-shards
           #:cht-map
           #:cht-keys
           #:cht-values
           #:with-cht-lock
           #:cht-gethash
           #:cht-remhash
           #:cht-maphash
           #:cht-clrhash
           #:cht-hash-table-count
           #:*simd-available-p*))
