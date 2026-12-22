LISP ?= sbcl
QUICKLISP_SETUP ?= $(HOME)/quicklisp/setup.lisp
# Disable Quicklisp's local-projects searcher: tests resolve systems from the
# checkout and dists, and ECL on Windows returns NIL for file-write-date on a
# directory, which breaks the local-projects index freshness check.
QL_INIT = --load "$(QUICKLISP_SETUP)" --eval '(setf ql:*local-project-directories* nil)'
# Use the shell so a Lisp path containing spaces is not split by make's notdir.
LISP_NAME := $(shell basename "$(LISP)")

ifneq (,$(filter sbcl sbcl.exe,$(LISP_NAME)))
LISP_BATCH_FLAGS ?= --non-interactive
else ifneq (,$(filter ecl ecl.exe,$(LISP_NAME)))
LISP_BATCH_FLAGS ?= --norc
else ifneq (,$(filter ccl lx86cl lx86cl64 lx86cl64.exe lx86cl.exe wx86cl wx86cl64 wx86cl64.exe wx86cl.exe darm64cl,$(LISP_NAME)))
ifneq (,$(filter lx86cl lx86cl64 lx86cl64.exe lx86cl.exe wx86cl wx86cl64 wx86cl64.exe wx86cl.exe darm64cl,$(LISP_NAME)))
CCL_DEFAULT_DIRECTORY ?= $(dir $(abspath $(LISP)))
export CCL_DEFAULT_DIRECTORY
endif
LISP_BATCH_FLAGS ?= -n --batch
else
LISP_BATCH_FLAGS ?= --non-interactive
endif

CL_CHT_ROOT ?= $(CURDIR)

# Discover systems from this checkout with ASDF's source registry rather than
# Quicklisp local projects, which would write a system-index.txt into the tree.
# CL_CHT_ROOT may be a Windows mixed path when native Windows Lisps run under
# MSYS2, where CURDIR would be an unusable POSIX path.
ASDF_TREE = --eval '(asdf:initialize-source-registry (list :source-registry (list :tree "$(patsubst %/,%,$(CL_CHT_ROOT))/") :inherit-configuration))'

RUN = "$(LISP)" $(LISP_BATCH_FLAGS) \
      $(QL_INIT) $(ASDF_TREE)

.PHONY: test clean

test:
	$(RUN) --eval '(ql:quickload :cl-cht-tests)' \
	  --eval '(asdf:test-system :cl-cht-tests)' \
	  --eval '(uiop:quit 0)'

clean:
	find . -type f -name '*.fasl' -delete
