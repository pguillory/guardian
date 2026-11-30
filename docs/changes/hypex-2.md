# hypex-2: hypex 2.1.0

## Problem and change

`hypex`, the HyperLogLog behind `count_distinct` (queries and TRACK counters), was
held at 1.1.1 since version 2 changed the sketch representation. Versions 2.0.0 and
2.1.0 were published on January 1 and 2, 2026. Dependency passes now take majors
once they have been public for a week or two, so it moves to 2.1.0.

- `mix.exs` requires `~> 2.1`, and `mix.lock` moves hypex from 1.1.1 to 2.1.0. No
  other package changes.
- `Guardian.Aggregation.CountDistinct` calls hypex with the bitstring register's new
  module, `Hypex.Register.Bitstring` (1.x: `Hypex.Bitstring`), but keeps its state in
  1.x's shape (see Compatibility). Precision stays 8, with 256 register bytes.
- New tests pin hypex's registers (by SHA-256) and estimates for a set of inputs,
  including mixed types, to the values hypex 1.1.1 produced before the upgrade, and a
  merge of two `count_distinct` states to 1.1.1's union, in 1.x's shape. The existing
  tests that match the state's shape are unchanged.
- `THIRD_PARTY_NOTICES.md` names 2.1.0; its license is still MIT.
- `docs/architecture/system.md` section 10.4 no longer lists hypex as held.

## Compatibility

Comparing the 1.1.1 and 2.1.0 sources, for Guardian's use (precision 8, bitstring
registers):

1. Unchanged: the hash (`:erlang.phash2/2` into 32 bits), the register index and
   leading-zero count, the update, the estimator and its corrections, and the empty
   sketch (256 zero bytes).
2. Merge: 1.x converted the registers to byte lists and took the maximum of each; 2.x
   walks the bitstrings a byte at a time and takes the maximum. With 8-bit registers
   both are the same per-register maximum. 2.x merges two sketches at a time, which is
   how Guardian calls it.
3. The sketch is now a record, `{:hypex, Hypex.Register.Bitstring, 8, registers}`,
   instead of `{Hypex.Bitstring, 8, registers}`, and a merge requires both sketches to
   have the same module and width.

Sketches are never written to disk, and queries don't pass them between nodes: a
query's fan-out sends group keys and argument values, and one node builds, merges and
finishes each group's sketches. TRACK counters do share them. A counter's owner stores
whatever state the calling node merged and wrote, so an owner's table can hold a sketch
another node built, and the calling node merges the owner's state into its own.

So Guardian's `count_distinct` state keeps hypex 1.x's shape,
`{Hypex.Bitstring, 8, registers}`. `CountDistinct` wraps the registers in hypex 2's
record only around its calls into hypex and returns them in the old shape. A node on
hypex 1.x and one on 2.x can merge each other's states, so a cluster can upgrade one
node at a time, or roll back, with counters working throughout. `Hypex.Bitstring` is
now only the state's tag; no such module exists in hypex 2.

## Product spec impact

None. No statements in `docs/product/overview.md` or `docs/product/spec.md` change.

## Validation

- The golden tests' values were computed with hypex 1.1.1 before the upgrade; they
  pass on 2.1.0, so the registers, merges and estimates are bit-for-bit the same.
- Formatting, Credo, compiling with warnings as errors, and
  `mix test --include cluster --include lifecycle` pass, and so does the pre-commit
  gate.

## Deploy notes

Nothing beyond the standard deploy.
