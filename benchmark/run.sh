#!/bin/sh
# Run the cl-cht benchmark on SBCL.
#
# cl-cht does not depend on ironclad-unsafe, whose cold compile is the one
# that needs a larger heap; the default SBCL heap is enough here.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
lisp=${LISP:-sbcl}
setup=${QUICKLISP_SETUP:-"$HOME/quicklisp/setup.lisp"}

exec "$lisp" --non-interactive \
  --load "$setup" \
  --load "$here/bench.lisp" "$@"
