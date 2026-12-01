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
on another host will differ, and the ratios are the useful part. This run used
the local `sb-cpu-features` checkout at rev `12 c1a9fad05354`, which selects
dispatch implementations at image start; see the last caveat.

### Single thread, Mops/s

| implementation | get hit | get miss | put old | put new | B/insert | remove |
| -------------- | ------- | -------- | ------- | ------- | -------- | ------ |
| sb-hash        | 4.06    | 7.69     | 4.55    | 15.62   | 0.00     | 15.62  |
| sb-sync        | 2.38    | 3.14     | 2.05    | 5.95    | 0.00     | 5.95   |
| cht-sync       | 1.39    | 1.97     | 1.32    | 2.50    | 31.95    | 1.52   |
| cht-sharded    | 1.43    | 1.31     | 1.31    | 2.31    | 31.95    | 1.16   |
| cht-simd       | 1.35    | 0.57     | 1.14    | 0.52    | 0.00     | 1.47   |

`B/insert` is bytes consed per insert during the insert measurement. The
chained table stores a key/value pair as a cons in a bucket alist, so each
insert allocates two conses (32 bytes on a 64-bit SBCL); SBCL's open table
writes into preallocated slots.

### Scaling, Mops/s (aggregate over all threads)

Read scaling — 1M lookups per thread:

| threads | sb-sync | cht-sync | cht-sharded | cht-simd |
| ------- | ------- | -------- | ----------- | -------- |
| 1       | 2.16    | 1.35     | 1.44        | 1.41     |
| 2       | 1.01    | 0.71     | 2.02        | 1.98     |
| 4       | 0.94    | 0.69     | 3.11        | 2.65     |

Disjoint-key inserts — 200k per thread:

| threads | sb-sync | cht-sync | cht-sharded | cht-simd |
| ------- | ------- | -------- | ----------- | -------- |
| 1       | 4.17    | 2.17     | 1.52        | 0.51     |
| 2       | 2.00    | 1.33     | 2.22        | 0.77     |
| 4       | 1.74    | 1.23     | 3.08        | 1.13     |

90% read / 10% write — 500k operations per thread:

| threads | sb-sync | cht-sync | cht-sharded | cht-simd |
| ------- | ------- | -------- | ----------- | -------- |
| 1       | 1.92    | 1.11     | 1.12        | 1.28     |
| 2       | 0.93    | 0.63     | 1.69        | 2.00     |
| 4       | 1.00    | 0.57     | 2.50        | 2.92     |

The synchronized SBCL table serialises every operation, so its aggregate
throughput does not grow with threads; it falls from 2.16 to 0.94 Mops/s on
reads as threads pile up on the one lock. At four threads cl-cht's sharded
table is about 3.3x faster for reads, 1.8x for disjoint inserts, and 2.5x for
the 90/10 mix.

The sharded table is still not linear. A separate lock-only experiment (four
threads, four locks spread far apart in the heap) reaches about 3.7x the
one-thread rate, so plain lock acquisition is not the ceiling. At 16 shards,
four threads randomly hit the same shard often enough to matter; the shard
sweep below — 64 and 256 shards reach 3.4–3.7x on reads — is the better
picture. The default shard count is a compromise, not the fastest read
configuration on a four-core box.

### Shard count, sharded backend at four threads (Mops/s)

| shards | read | write |
| ------ | ---- | ----- |
| 1      | 2.74 | 2.78  |
| 4      | 2.67 | 2.78  |
| 16     | 3.44 | 3.57  |
| 64     | 5.29 | 1.96  |
| 256    | 4.93 | 0.69  |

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
  shard, its misses scan more groups than a hit, and its per-shard tables are
  larger than the chained buckets. It is included because it is part of
  cl-cht, not because 100k fixnum keys is its target workload.
- The dispatch probe is chosen by `sb-cpu-features` at image start, not on
  every operation. The first version of this benchmark ran against the older
  per-call selector; the difference is visible in the SIMD numbers (for
  example, read scaling at four threads went from 2.07 to 2.65 Mops/s). The
  selector cache is renewed at image start and after a feature re-probe.
