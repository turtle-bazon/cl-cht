# cl-cht

Concurrent hash tables for Common Lisp: a portable chained table and a
SIMD-probed SBCL/x86-64 backend with runtime AVX2/SSE2 dispatch.

## Backends

The portable chained backend has two modes:

- `:synchronized` — one shard, one lock. The simple case.
- `:sharded` — N independent shards, each with its own lock; power-of-two
  shard and bucket counts; one `sxhash` per operation. This is what `:auto`
  selects: for the small, high-churn maps a server keeps (connections,
  sessions, caches) the chained table is the faster one.

The SIMD backend is selected with `:fast` / `:simd`. On SBCL/x86-64 it is an
open-addressing table: a lookup scans one aligned group of sixteen metadata
bytes with a single SSE2 load, compare and movemask, and only the surviving
slots get a full key comparison. When the CPU has AVX2 the broadcast uses it;
otherwise the SSE2 path is used. Selection goes through `sb-cpu-features` on
every call and is re-probed at image start, so a binary built on an AVX2
machine runs on one without it. On other platforms `:fast`/`:simd` fall back
to `:sharded`.

| mode | backend | notes |
| --- | --- | --- |
| `:synchronized` | chained | one shard, one lock |
| `:sharded` | chained | N shards and locks; the `:auto` choice |
| `:fast`, `:simd` | SIMD | SBCL/x86-64; `:sharded` elsewhere |

## Usage

```lisp
(defvar *sessions* (cl-cht:make-cht :test 'equal :mode :sharded :shards 16))

(setf (cl-cht:cht-gethash "token" *sessions*) session)
(cl-cht:cht-gethash "token" *sessions*)   ; => session
(cl-cht:cht-remhash "token" *sessions*)
```

`make-cht` takes `:test` (EQ, EQL, EQUAL), `:size` (expected entry count),
`:mode` and `:shards`. EQUALP is rejected: `sxhash` is consistent with
`equal`, not `equalp`, so 1/2 and 0.5 would hash to different buckets despite
being `equalp`. Normalize such keys before inserting.

`cht-gethash`, `cht-remhash`, `cht-maphash`, `cht-clrhash` and
`cht-hash-table-count` mirror the standard names and work with `setf`.
`cht-get`, `cht-put`, `cht-rem`, `cht-clr`, `cht-map`, `cht-keys`,
`cht-values`, `cht-count`, `cht-test`, `cht-mode` and `cht-shards` are there
for code that prefers explicit functions. `with-cht-lock ((cht key) ...)`
holds the shard lock for KEY around a compound operation, and
`*simd-available-p*` says whether the SIMD backend can run in this image.

## Benchmark

`benchmark/` compares cl-cht with each implementation's own thread-safe
table (SBCL `:synchronized`, CCL `:lock-free`, ECL `:synchronized`) and a
portable mutex baseline: single-threaded get/put/remove, read and write
scaling on four threads, a read/write mix, and a shard-count sweep. Run
`sh benchmark/run.sh`, or `LISP=ecl sh benchmark/run.sh`; `benchmark/README.md`
has the method and one host's results.

## Tests

`make test` runs the FiveAM suite. CI runs it with SBCL, Clozure CL and ECL
on Linux, macOS, Windows and FreeBSD.

## License

GPL-3.0-or-later, except the parts listed in `LICENSE-42ND-AT-THREADMILL`
and `LICENSE-CONCURRENT-HASH-TABLES`, which are BSD-2-Clause. BSD-2-Clause is
compatible with GPLv3, and the notices are retained as required. See
`CREDITS.md` for the code, design sources and design influences.
