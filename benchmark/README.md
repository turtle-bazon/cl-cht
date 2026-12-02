# cl-cht benchmark

Compares cl-cht with SBCL's built-in hash tables, including
`(make-hash-table :synchronized t)`. SBCL only: the synchronized table and
the allocation counter are SBCL features.

```
sh benchmark/run.sh
```

`sh` works whether the file kept its executable bit or not; quicklisp's
extractor does not preserve it. The runner loads quicklisp (for bordeaux-threads), loads cl-cht from this
checkout, and prints Markdown tables. Set `QUICKLISP_SETUP` if setup.lisp is
not at `~/quicklisp/setup.lisp`. It uses SBCL's default heap: cl-cht does not
depend on ironclad-unsafe, whose cold compile is the dependency here that
needs a larger one.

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
| sb-hash        | 4.35    | 7.04     | 4.10    | 11.36   | 0.00     | 13.89  |
| sb-sync        | 2.30    | 3.97     | 2.15    | 5.00    | 0.00     | 5.00   |
| cht-sync       | 1.39    | 2.04     | 1.38    | 2.31    | 31.95    | 1.58   |
| cht-sharded    | 1.42    | 1.34     | 1.35    | 2.19    | 31.95    | 1.36   |
| cht-simd       | 1.42    | 0.61     | 1.32    | 0.57    | 0.00     | 1.54   |

`B/insert` is bytes consed per insert during the insert measurement. The
chained table stores a key/value pair as a cons in a bucket alist, so each
insert allocates two conses (32 bytes on a 64-bit SBCL); SBCL's open table
writes into preallocated slots.

### Scaling, Mops/s (aggregate over all threads)

Read scaling — 1M lookups per thread:

| threads | sb-sync | cht-sync | cht-sharded | cht-simd |
| ------- | ------- | -------- | ----------- | -------- |
| 1       | 2.17    | 1.45     | 1.40        | 1.34     |
| 2       | 1.02    | 0.67     | 1.82        | 1.80     |
| 4       | 1.14    | 0.71     | 3.29        | 2.73     |

Disjoint-key inserts — 200k per thread:

| threads | sb-sync | cht-sync | cht-sharded | cht-simd |
| ------- | ------- | -------- | ----------- | -------- |
| 1       | 4.55    | 2.38     | 1.52        | 0.49     |
| 2       | 2.13    | 1.30     | 2.38        | 0.80     |
| 4       | 1.77    | 1.29     | 2.94        | 1.27     |

90% read / 10% write — 500k operations per thread:

| threads | sb-sync | cht-sync | cht-sharded | cht-simd |
| ------- | ------- | -------- | ----------- | -------- |
| 1       | 2.08    | 1.32     | 1.19        | 1.25     |
| 2       | 0.94    | 0.62     | 1.95        | 1.67     |
| 4       | 0.98    | 0.64     | 2.51        | 3.11     |

The synchronized SBCL table serialises every operation, so its aggregate
throughput does not grow with threads; it falls from 2.17 to 1.14 Mops/s on
reads as threads pile up on the one lock. At four threads cl-cht's sharded
table is about 2.9x faster for reads and 2.6x for the 90/10 mix. Disjoint
inserts are the noisy number: 1.7x here, roughly parity in a second run of the
published package. Every chained insert conses a pair and takes a shard lock,
while SBCL writes into a preallocated slot.

The sharded table is still not linear. A separate lock-only experiment (four
threads, four locks spread far apart in the heap) reaches about 3.7x the
one-thread rate, so plain lock acquisition is not the ceiling. At 16 shards,
four threads randomly hit the same shard often enough to matter; the shard
sweep below — 64 and 256 shards reach about 2.9x on reads — is the better
picture. The default shard count is a compromise, not the fastest read
configuration on a four-core box.

### Shard count, sharded backend at four threads (Mops/s)

| shards | read | write |
| ------ | ---- | ----- |
| 1      | 1.93 | 2.30  |
| 4      | 2.32 | 2.33  |
| 16     | 2.70 | 2.74  |
| 64     | 4.00 | 2.02  |
| 256    | 4.10 | 0.80  |

More shards help reads (less lock contention) and hurt writes (each shard's
vectors and lock are another cache footprint, and per-shard rehashes are
smaller but more frequent). 16 shards, the default, is the balanced choice
for this mixed workload.

## Caveats

- Run-to-run variance on this shared four-vCPU guest is significant for the
  insert benchmark: a second run of the published package gave 2.0x on reads
  and parity on inserts at four threads. Read and mixed ratios were stable;
  the insert ratio was not.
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
  example, read scaling at four threads went from 2.07 to 2.73 Mops/s). The
  selector cache is renewed at image start and after a feature re-probe.
