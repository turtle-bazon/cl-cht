(defsystem "cl-cht"
  :description "Concurrent hash tables for Common Lisp"
  :version "0.0.1.1"
  :author "turtle"
  :license "GPL-3.0-or-later"
  :depends-on ("bordeaux-threads"
               #+(and sbcl x86-64) "sb-cpu-features")
  :serial t
  :components ((:module "src"
                :serial t
                :components ((:file "packages")
                             (:file "layout")
                             #+(and sbcl x86-64) (:file "simd")
                             (:file "cht")))))
