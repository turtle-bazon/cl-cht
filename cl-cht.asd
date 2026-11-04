(defsystem "cl-cht"
  :description "Concurrent hash tables for Common Lisp (portable, bordeaux-threads)"
  :version "0.0.1.0"
  :author "turtle"
  :license "GPL-3.0"
  :depends-on ("bordeaux-threads")
  :serial t
  :components ((:module "src"
                :serial t
                :components ((:file "packages")
                             (:file "cht")))))
