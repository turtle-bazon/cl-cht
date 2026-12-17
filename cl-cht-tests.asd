(asdf:defsystem "cl-cht-tests"
  :description "Tests for cl-cht"
  :version "0.0.1.0"
  :author "turtle"
  :license "GPL-3.0-or-later"
  :depends-on ("cl-cht" "fiveam" "bordeaux-threads")
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "packages")
                             (:file "tests"))))
  :perform (test-op (op c)
             (unless (uiop:symbol-call :fiveam :run!
                                       (uiop:find-symbol* :cl-cht-suite :cl-cht-tests))
               (error "cl-cht-tests failed"))))
