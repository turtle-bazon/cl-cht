LISP ?= sbcl
QUICKLISP_SETUP ?= $(HOME)/quicklisp/setup.lisp
LISP_NAME := $(notdir $(LISP))

ifeq ($(LISP_NAME),sbcl)
LISP_BATCH_FLAGS ?= --non-interactive
else ifeq ($(LISP_NAME),ecl)
LISP_BATCH_FLAGS ?= --norc
else ifneq (,$(filter ccl lx86cl lx86cl64,$(LISP_NAME)))
CCL_DEFAULT_DIRECTORY ?= $(dir $(abspath $(LISP)))
export CCL_DEFAULT_DIRECTORY
LISP_BATCH_FLAGS ?= -n --batch
else
LISP_BATCH_FLAGS ?= --non-interactive
endif

# Discover systems from this checkout with ASDF's source registry rather than
# Quicklisp local projects, which would write a system-index.txt into the tree.
ASDF_TREE = --eval '(asdf:initialize-source-registry (list :source-registry (list :tree "$(CURDIR)/") :inherit-configuration))'

RUN = $(LISP) $(LISP_BATCH_FLAGS) \
      --load $(QUICKLISP_SETUP) $(ASDF_TREE)

.PHONY: test clean

test:
	$(RUN) --eval '(ql:quickload :cl-cht-tests)' \
	  --eval '(asdf:test-system :cl-cht-tests)' \
	  --eval '(uiop:quit 0)'

clean:
	find . -type f -name '*.fasl' -delete
