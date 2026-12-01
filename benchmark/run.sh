#!/bin/sh
# Run the cl-cht benchmark on SBCL.
#
# The dynamic space is larger than the default because a cold compile of
# ironclad-unsafe (via quicklisp) does not fit in 1 GB; the benchmark itself
# needs far less.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
lisp=${LISP:-sbcl}
setup=${QUICKLISP_SETUP:-"$HOME/quicklisp/setup.lisp"}

exec "$lisp" --dynamic-space-size 2048 --non-interactive \
  --load "$setup" \
  --load "$here/bench.lisp" "$@"
