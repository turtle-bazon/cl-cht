# cl-cht benchmark

Compares cl-cht with the implementation's own thread-safe hash table and with
the portable alternative: one mutex around a plain table. Runs on SBCL, CCL
and ECL.

```
sh benchmark/run.sh
LISP=ecl sh benchmark/run.sh
LISP=/home/turtle/ccl/lx86cl64 sh benchmark/run.sh
```

The runner loads quicklisp (for bordeaux-threads), loads cl-cht from this
checkout, and prints Markdown tables. Set `QUICKLISP_SETUP` if setup.lisp is
not at `~/quicklisp/setup.lisp`. It uses the default heap; cl-cht does not
depend on ironclad-unsafe, whose cold compile is the dependency that needs a
larger one.

The checkout is put first in `CL_SOURCE_REGISTRY`; an explicitly set
`CL_SOURCE_REGISTRY` is respected. `LISP=/home/turtle/ccl/lx86cl64` also sets
`CCL_DEFAULT_DIRECTORY` so the kernel finds its image.

## Comparators

| implementation | built-in thread-safe table | keyword |
| --- | --- | --- |
| SBCL | `:synchronized` | `:synchronized t` |
| CCL 1.12.2 | lock-free hash table | `:lock-free t` |
| ECL 21.2.1 | `:synchronized` (unusable here) | `:synchronized t` |

`locked` is a plain table plus one `bordeaux-threads` mutex, the portable
baseline. `plain` is the ordinary table and is single-thread only.

ECL 21.2.1's `:synchronized` table is excluded: it signals "Thread already
owns this lock" while rehashing and under concurrent writers. A plain table
without a lock is not thread-safe either (a concurrent-write probe hit a
segfault), which is why the ECL baseline is the `locked` table.

## Method

- 100,000 entries, fixnum keys, `:test 'eql`.
- Access order is a precomputed LCG sequence over the key space; every
  implementation sees exactly the same sequence.
- Every measurement is wall-clock, median of three repetitions (two on ECL,
  where the operation counts are also reduced: 200k reads, 50k inserts, 100k
  mixed operations per thread).
- A full GC runs before each timed region; bytes consed are recorded where
  the implementation exposes a counter (SBCL).
- Insert and remove are measured over five fresh 100k tables per repetition.
- The chained cl-cht backend rehashes at a 0.75 load factor, so `:size` equal
  to the entry count does not reserve room for that many entries. The
  benchmark asks the chained table for twice the entry count, which is what
  SBCL's `:size` already does internally.
- Operations go through a function slot for every implementation, so the call
  shape is the same for all of them.
- cl-cht rejects `:test 'equalp`; `sxhash` is consistent with `equal`, not
  `equalp`, so 1/2 and 0.5 would hash differently despite being `equalp`.
  The benchmark uses `eql`, as the tables do.

## SBCL 2.6.7, four-vCPU Skylake KVM guest

### Single thread, Mops/s

| implementation | get hit | get miss | put old | put new | B/insert | remove |
| -------------- | ------- | -------- | ------- | ------- | -------- | ------ |
| plain          | 4.76    | 6.49     | 5.49    | 12.50   | 0.00     | 12.50  |
| sb-sync        | 2.03    | 3.52     | 2.38    | 4.81    | 0.00     | 4.63   |
| locked         | 2.20    | 2.96     | 2.26    | 4.03    | 0.00     | 4.46   |
| cht-sync       | 1.41    | 1.95     | 1.40    | 2.66    | 31.95    | 1.69   |
| cht-sharded    | 1.36    | 1.32     | 1.40    | 2.12    | 31.95    | 1.25   |
| cht-simd       | 1.34    | 0.54     | 1.29    | 0.50    | 0.00     | 1.44   |

### Scaling, Mops/s (aggregate)

Reads, 1M lookups per thread:

| threads | sb-sync | locked | cht-sync | cht-sharded | cht-simd |
| ------- | ------- | ------ | -------- | ----------- | -------- |
| 1       | 1.94    | 1.97   | 1.28     | 1.14        | 1.27     |
| 2       | 1.04    | 0.97   | 0.68     | 2.01        | 1.76     |
| 4       | 1.06    | 0.96   | 0.69     | 2.97        | 2.67     |

Disjoint inserts, 200k per thread:

| threads | sb-sync | locked | cht-sync | cht-sharded | cht-simd |
| ------- | ------- | ------ | -------- | ----------- | -------- |
| 1       | 4.17    | 3.85   | 2.08     | 1.67        | 0.47     |
| 2       | 2.27    | 1.72   | 1.54     | 2.56        | 0.72     |
| 4       | 2.08    | 1.60   | 1.33     | 2.90        | 1.12     |

90% read / 10% write, 500k operations per thread:

| threads | sb-sync | locked | cht-sync | cht-sharded | cht-simd |
| ------- | ------- | ------ | -------- | ----------- | -------- |
| 1       | 1.76    | 1.89   | 1.25     | 1.04        | 1.05     |
| 2       | 0.93    | 0.90   | 0.62     | 1.68        | 1.68     |
| 4       | 1.03    | 0.95   | 0.62     | 2.49        | 2.70     |

Shards at four threads:

| shards | read | write |
| ------ | ---- | ----- |
| 1      | 2.60 | 2.74  |
| 4      | 2.60 | 2.74  |
| 16     | 2.97 | 3.12  |
| 64     | 4.41 | 1.80  |
| 256    | 4.57 | 0.86  |

The synchronized SBCL table serialises every operation and its read
throughput falls with threads. cl-cht's sharded table is about 2.8x faster on
reads and 2.4x on the 90/10 mix at four threads; disjoint inserts are
1.4x here and have been parity in other runs. The insert path conses a pair
per entry.

## CCL 1.12.2, same host

### Single thread, Mops/s

| implementation | get hit | get miss | put old | put new | B/insert | remove |
| -------------- | ------- | -------- | ------- | ------- | -------- | ------ |
| plain          | 3.10    | 2.72     | 2.26    | 1.78    | n/a      | 2.21   |
| ccl-lock-free  | 3.19    | 3.33     | 2.36    | 1.68    | n/a      | 2.26   |
| locked         | 1.19    | 1.08     | 1.06    | 0.89    | n/a      | 1.02   |
| cht-sync       | 0.96    | 1.09     | 0.88    | 0.58    | n/a      | 0.87   |
| cht-sharded    | 0.64    | 0.58     | 0.63    | 0.48    | n/a      | 0.49   |

### Scaling, Mops/s (aggregate)

Reads, 1M lookups per thread:

| threads | ccl-lock-free | locked | cht-sync | cht-sharded |
| ------- | ------------- | ------ | -------- | ----------- |
| 1       | 2.88          | 1.08   | 0.84     | 0.61        |
| 2       | 6.47          | 0.58   | 0.53     | 0.96        |
| 4       | 15.31         | 0.79   | 0.69     | 1.46        |

Disjoint inserts, 200k per thread:

| threads | ccl-lock-free | locked | cht-sync | cht-sharded |
| ------- | ------------- | ------ | -------- | ----------- |
| 1       | 1.57          | 0.87   | 0.55     | 0.39        |
| 2       | 2.00          | 0.41   | 0.32     | 0.54        |
| 4       | 1.32          | 0.47   | 0.34     | 0.71        |

90% read / 10% write, 500k operations per thread:

| threads | ccl-lock-free | locked | cht-sync | cht-sharded |
| ------- | ------------- | ------ | -------- | ----------- |
| 1       | 2.12          | 1.03   | 0.85     | 0.55        |
| 2       | 4.36          | 0.59   | 0.48     | 0.90        |
| 4       | 10.27         | 0.83   | 0.74     | 1.55        |

CCL's `:lock-free` table is the clear winner here: it scales reads to 15.3
Mops/s at four threads, more than 10x cl-cht's sharded table. cl-cht's chained
backend works and scales a little, but it is not competitive on CCL.

## ECL 21.2.1, same host

ECL's `:synchronized` table is unusable (see above), so the comparison is
cl-cht against the portable `locked` table.

### Single thread, Mops/s

| implementation | get hit | get miss | put old | put new | B/insert | remove |
| -------------- | ------- | -------- | ------- | ------- | -------- | ------ |
| plain          | 0.67    | 0.61     | 0.59    | 0.65    | n/a      | 0.76   |
| locked         | 0.26    | 0.24     | 0.21    | 0.20    | n/a      | 0.28   |
| cht-sync       | 0.31    | 0.34     | 0.22    | 0.24    | n/a      | 0.27   |
| cht-sharded    | 0.26    | 0.19     | 0.19    | 0.15    | n/a      | 0.21   |

### Scaling, Mops/s (aggregate)

Reads, 200k lookups per thread:

| threads | locked | cht-sync | cht-sharded |
| ------- | ------ | -------- | ----------- |
| 1       | 0.23   | 0.33     | 0.23        |
| 2       | 0.02   | 0.02     | 0.44        |
| 4       | 0.02   | 0.03     | 0.30        |

Disjoint inserts, 50k per thread:

| threads | locked | cht-sync | cht-sharded |
| ------- | ------ | -------- | ----------- |
| 1       | 0.20   | 0.26     | 0.15        |
| 2       | 0.02   | 0.02     | 0.27        |
| 4       | 0.02   | 0.02     | 0.26        |

90% read / 10% write, 100k operations per thread:

| threads | locked | cht-sync | cht-sharded |
| ------- | ------ | -------- | ----------- |
| 1       | 0.23   | 0.29     | 0.17        |
| 2       | 0.03   | 0.03     | 0.32        |
| 4       | 0.02   | 0.02     | 0.29        |

Shards at four threads:

| shards | read | write |
| ------ | ---- | ----- |
| 1      | 0.13 | 0.12  |
| 4      | 0.13 | 0.10  |
| 16     | 0.26 | 0.24  |
| 64     | 0.45 | 0.29  |
| 256    | 0.27 | 0.21  |

ECL's mutex and thread runtime are slow: the single-lock baselines collapse
from about 0.2 Mops/s to 0.02 under two threads. cl-cht's sharded table is the
only one that scales at all, reaching 0.44 Mops/s on reads at two threads,
but the absolute numbers are low and four threads are worse than two.

## Caveats

- One shared four-vCPU guest. Run-to-run variance is significant, especially
  for inserts; the ratios are more useful than the absolute numbers.
- Keys are fixnums. String keys make `sxhash` more expensive on every
  implementation and can change the balance.
- CCL `:lock-free` and SBCL `:synchronized` have different designs; the
  comparison is "what the implementation gives you", not an apples-to-apples
  lock implementation.
- ECL's built-in synchronized table is broken in 21.2.1, not merely slower.
