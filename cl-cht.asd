(defsystem "cl-cht"
  :description "Concurrent hash tables for Common Lisp: a portable chained table and a SIMD-probed SBCL/x86-64 backend with runtime AVX2/SSE2 dispatch"
  :version "0.0.1.0"
  :author "turtle"
  :license "GPL-3.0-or-later"
  :depends-on ("bordeaux-threads"
               #+(and sbcl x86-64) "sb-cpu-features")
  :serial t
  :components ((:module "src"
                :serial t
                :components ((:file "packages")
                             #+(and sbcl x86-64) (:file "simd")
                             (:file "cht")))))
