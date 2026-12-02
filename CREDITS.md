# Credits

Code derived from other projects is listed with its license; design
influences are credited separately.

## Code derived

- **42nd-at-threadmill** — Hayley Patton, BSD-2-Clause.
  The SIMD metadata-probing layout in `src/simd.lisp` and the constants in
  `src/layout.lisp` are derived from its `sse-metadata.lisp`,
  `avx2-metadata.lisp` and `hash-table.lisp`. See
  `LICENSE-42ND-AT-THREADMILL`.

## Design derived

- **concurrent-hash-tables** — The Cooperative of Applied Language,
  BSD-2-Clause. The sharded/segmented table design in `src/cht.lisp` follows
  its segment layout and per-segment locking; the implementation is a
  rewrite. See `LICENSE-CONCURRENT-HASH-TABLES`.

## Design influences, no code

- **Cliff Click's NonBlockingHashMap** and **Abseil's `flat_hash_map`** — the
  table layout and metadata-probing ideas that 42nd-at-threadmill itself
  credits. No code from either is present.
- **SBCL** — `sb-vm` VOP infrastructure and `sb-cpu-features` dispatch.
  SBCL is public domain.

## Dependencies

- **bordeaux-threads** (MIT) and **sb-cpu-features** (GPL-3.0-or-later, with
  the BSD-2-Clause parts above) are dependencies, not derived code.
