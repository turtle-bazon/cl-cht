#!/bin/sh
# Run the cl-cht benchmark on SBCL, CCL or ECL.
#
#   sh benchmark/run.sh
#   LISP=ecl sh benchmark/run.sh
#   LISP=/home/turtle/ccl/lx86cl64 sh benchmark/run.sh
#
# cl-cht does not depend on ironclad-unsafe, whose cold compile is the one
# that needs a larger heap; the default heap is enough here.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
lisp=${LISP:-sbcl}
setup=${QUICKLISP_SETUP:-"$HOME/quicklisp/setup.lisp"}

# Load the checkout under test, not a quicklisp release that happens to have
# the same name.  An explicitly set CL_SOURCE_REGISTRY is respected, so a
# developer can point at several checkouts.
if [ -z "${CL_SOURCE_REGISTRY:-}" ]; then
  root=$(cd "$here/.." && pwd)
  CL_SOURCE_REGISTRY="(:source-registry (:tree \"$root/\") :inherit-configuration)"
  export CL_SOURCE_REGISTRY
fi

case "$(basename "$lisp")" in
  *ccl*|*lx86cl*)
    CCL_DEFAULT_DIRECTORY=$(cd "$(dirname "$lisp")" && pwd)
    export CCL_DEFAULT_DIRECTORY
    exec "$lisp" -l "$setup" -l "$here/bench.lisp" -e '(ccl:quit)' ;;
  *ecl*)
    exec "$lisp" -load "$setup" -load "$here/bench.lisp" -eval '(ext:quit)' ;;
  *)
    exec "$lisp" --non-interactive \
      --load "$setup" \
      --load "$here/bench.lisp" "$@" ;;
esac
