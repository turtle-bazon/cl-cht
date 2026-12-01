# cl-cht benchmark

Compares cl-cht with SBCL's built-in hash tables, including
`(make-hash-table :synchronized t)`. SBCL only: the synchronized table and
the allocation counter are SBCL features.

```
./benchmark/run.sh
```

The runner loads quicklisp (for bordeaux-threads), loads cl-cht from this
checkout, and prints Markdown tables. Set `QUICKLISP_SETUP` if setup.lisp is
not at `~/quicklisp/setup.lisp`, and `SBCL_DYNAMIC_SPACE` is not used here:
the runner allocates 2 GB because a cold compile through quicklisp needs it,
not because the benchmark does.

## Method

- 100,000 entries, fixnum keys, `:test 'eql`.
- Access order is a precomputed LCG sequence over the key space; every
  implementation sees exactly the same sequence.
- Every measurement is wall-clock, three repetitions, median reported.
- `sb-ext:gc :full t` runs before each timed region.
- Operations go through a function slot for every implementation, so the
  call shape is the same for all of them. This slightly penalises SBCL's
  `gethash`, which the compiler can otherwise open-code.
- Insert and remove are measured over five fresh 100k tables per repetition,
  because one 100k insert is only a few milliseconds and the clock ticks at
  1 ms.
- The chained cl-cht backend rehashes at a 0.75 load factor, so `:size` equal
  to the entry count does not reserve room for that many entries. The
  benchmark asks the chained table for twice the entry count, which is what
  SBCL's `:size` already does internally. The SIMD table already reserves
  well beyond the entry count in `make-cht`, so it gets `:size` unchanged.
- The plain SBCL table (`sb-hash`) is single-thread only: it is not safe for
  concurrent writers, and the benchmark does not pretend otherwise.

## Workloads

- `get hit` / `get miss` — 2M lookups on a fixed 100k table.
- `put old` — 2M updates of existing keys.
- `put new` — 500k inserts into fresh tables.
- `remove` — 500k removals from fresh 100k tables.
- `read scaling` — 1M lookups per thread on a shared table.
- `disjoint-key write scaling` — each thread inserts 200k keys in its own
  range; no two threads write the same key.
- `90% read / 10% write` — reads over the shared table, writes into
  per-thread key ranges.
- Shard sweep — the sharded backend at 1, 4, 16, 64 and 256 shards, four
  threads.

## Results

This host: SBCL 2.6.7, x86-64, 4 logical CPUs (KVM, Xeon Skylake), AVX2
available, Linux. The machine was otherwise lightly loaded; absolute numbers
on another host will differ, and the ratios are the useful part.

### Single thread, Mops/s

| implementation | get hit | get miss | put old | put new | B/insert | remove |
| -------------- | ------- | -------- | ------- | ------- | -------- | ------ |
| sb-hash        | 4.76    | 8.62     | 4.39    | 12.50   | 0.00     | 11.36  |
| sb-sync        | 2.15    | 2.98     | 2.30    | 5.68    | 0.00     | 5.43   |
| cht-sync       | 1.33    | 1.83     | 1.29    | 2.55    | 31.95    | 1.20   |
| cht-sharded    | 1.26    | 1.15     | 1.31    | 1.64    | 31.95    | 1.29   |
| cht-simd       | 1.11    | 0.49     | 0.98    | 0.50    | 0.00     | 1.28   |

`B/insert` is bytes consed per insert during the insert measurement. The
chained table stores a key/value pair as a cons in a bucket alist, so each
insert allocates two conses (32 bytes on a 64-bit SBCL); SBCL's open table
writes into preallocated slots.

### Scaling, Mops/s (aggregate over all threads)

Read scaling — 1M lookups per thread:

| threads | sb-sync | cht-sync | cht-sharded | cht-simd |
| ------- | ------- | -------- | ----------- | -------- |
| 1       | 2.05    | 1.32     | 1.33        | 1.16     |
| 2       | 0.96    | 0.66     | 2.03        | 1.73     |
| 4       | 0.97    | 0.64     | 2.55        | 2.07     |

Disjoint-key inserts — 200k per thread:

| threads | sb-sync | cht-sync | cht-sharded | cht-simd |
| ------- | ------- | -------- | ----------- | -------- |
| 1       | 4.55    | 2.00     | 1.47        | 0.49     |
| 2       | 2.17    | 1.35     | 1.89        | 0.68     |
| 4       | 2.00    | 1.18     | 2.78        | 0.97     |

90% read / 10% write — 500k operations per thread:

| threads | sb-sync | cht-sync | cht-sharded | cht-simd |
| ------- | ------- | -------- | ----------- | -------- |
| 1       | 1.76    | 1.13     | 1.04        | 1.06     |
| 2       | 0.92    | 0.60     | 1.54        | 1.34     |
| 4       | 0.93    | 0.58     | 2.29        | 1.93     |

The synchronized SBCL table serialises every operation, so its aggregate
throughput does not grow with threads; it actually falls as threads pile up on
the one lock. The sharded table scales, but not linearly. A separate
lock-only experiment (four threads, four locks spread far apart in the heap)
reaches about 3.7x the one-thread rate, so plain lock acquisition is not the
ceiling. At 16 shards, four threads randomly hit the same shard often enough
that the shard sweep below — 64 and 256 shards reach about 3x on reads — is
the better picture: the default shard count is a compromise, not the fastest
read configuration on a four-core box.

### Shard count, sharded backend at four threads (Mops/s)

| shards | read | write |
| ------ | ---- | ----- |
| 1      | 2.33 | 2.67  |
| 4      | 2.20 | 2.50  |
| 16     | 2.78 | 2.82  |
| 64     | 3.55 | 1.90  |
| 256    | 3.94 | 0.79  |

More shards help reads (less lock contention) and hurt writes (each shard's
vectors and lock are another cache footprint, and per-shard rehashes are
smaller but more frequent). 16 shards, the default, is the balanced choice
for this mixed workload.

## Caveats

- One host, one SBCL. Mutex implementation and CPU count matter a lot;
  re-run it on the machine you care about.
- Keys are fixnums. String keys make `sxhash` more expensive for both sides,
  and SBCL caches string hashes in the string object, so the balance can
  shift.
- The SIMD backend is not a win at this size. It allocates a sparse table per
  shard, selects the probe function on every operation, and its misses scan
  more groups than a hit; it is included because it is part of cl-cht, not
  because this workload is its target.
