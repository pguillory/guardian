# refactor-assessment-2026-11-30: refactoring assessment

A survey of Guardian's code for behavior-preserving refactors, at two levels: module
boundaries (internal APIs, encapsulation, code in the wrong module) and module and
function shape. Two refactors landed with it; the rest are listed as independent
projects, each with enough detail to start from. Bugs found are listed separately.
Base: main at `40df329` (Erlang/OTP 29 build).

The bar: a little duplication beats the wrong abstraction. Everything landed is
behavior-preserving, and no product spec statement changes.

## Overall

The subsystem boundaries hold. Nothing outside `lib/guardian/storage` calls a Storage
internal (`Segment`, `MutableSegments`, `ReadableSegments`, segment expiry); Web reaches
queries only through Query's public modules; no module reads another subsystem's ETS
tables or uses `:sys`. The hypex 2 shim is contained: `Guardian.Aggregation.CountDistinct`
is the only module that touches Hypex, and only its `to_hypex/1` and `from_hypex/1` know
the 1.x tuple shape. What remains is mostly code in the wrong place, small duplication,
and test-only code in `lib/`.

## Landed

### toolchain-version-home

The exact Elixir and OTP versions were written out in the Dockerfile, AGENTS.md, the
development guide (three places) and system.md (four places), so every bump edited all
of them. The Dockerfile's `ELIXIR_VERSION` and `OTP_VERSION` build args are now their
one home: the other docs point there and name at most the release line where the prose
needs it (the Homebrew `erlang` formula tracking OTP 29, the Elixir 1.21 hold, the
PCRE2 gap of the OTP 29 build). A deployment test reads the two build args and fails if
any tracked Markdown file names either exact version, except `docs/changes/` and
TODO.md, which record history.

### rules-write-lock-release

`Guardian.Rules.Server` released the rule write lock in seven branches across its
locked write and save, so a new failure branch that missed one would hold the lock
until its 120 s lease ran out. The locked part now returns either the saved result or
an error, and the write releases the lock in one place, then activates and broadcasts
as before (release still comes before activation). The size and path checks are one
`with`, and the one-line `prepare/1` wrapper is gone. Errors, their order and their
messages are unchanged.

### P1 landed: test-only and dead code out of `lib/`

Done as P1 below describes, with these specifics:

- `Guardian.Test.Storage` (`libtest`) now holds `append/2`, `dump_table/1` and
  `table_row_count/1`, with the same 5 s segment reads and kind-only exits as before.
  Segment's bang readers (`count!/1`, `keys!/1`, `get_column!/2`) are gone, and
  `storage/AGENTS.md` lists the new helper among the exceptions that may read
  internals. `delete_table/1` and `delete_segment/1` stay, as the operator's
  remote-console deletion path.
- `Segment.full/2` and its call handler are gone. The storage tests that checked it
  read the segment's state, and the golden-file test checks that a loaded segment
  refuses a row.
- `Tokenizer.truncate_after_semicolon/1,3` had no caller but its own test, so it was
  deleted with that test, like `Utils.simultaneously/2`.
- Constant folding (`pre_eval/1` and its list of non-deterministic functions) moved to
  `Guardian.Test.ConstantFolding`, and `RuleSet.validate/1`, a wrapper over
  `prepare/1`, to `Guardian.Test.Rules.validate/1`.
- `RuleSet.max_files/0` and `max_tables/0` and both commented-out blocks are deleted.
  `RuleSet.valid_name?/1` and `error_key/1` are private, and `Rules.Server.lock_key/0`
  is gone in favor of its module attribute. `Segment.normal_exit?/1`, whose one caller
  was the moved row count, moved with it.

Behavior-preserving; no product spec statement changes.

### Possible bug 1 fixed: partitions only on ready nodes

Confirmed by a test: a peer that had begun to stop (its prep_stop flag set, so
`Storage.ready?/0` is false) still got GROUP BY partitions. The gap was wider than
listed: ORDER BY ... LIMIT's random fan-out picks from the same `partitions/1`.
`DistributedStream.partitions/1` now asks only `Guardian.Cluster.connected_nodes/0`
(a `:nodes` option overrides it, for tests), so neither sends work to a peer that is
starting or stopping. No remotely called name changes: it uses `Storage.ready?/0` and
`node_schedulers/0`, both already called on other nodes. Pipeline closures from the
changed module still need the same build on every node, so, as for any change to
`DistributedStream`, queries during a rolling deploy can fail until every node runs it
(spec section 10). A peer that does not say whether it is ready now fails
the lookup with the usual "temporarily unavailable" error rather than silently getting
no partitions; every table query already failed that way at its FROM step. The one
new place is a query with no table that uses GROUP BY or ORDER BY, such as
`SELECT 1 ORDER BY 1`, which now also asks the peers whether they are ready.
No product spec statement changes.

## Projects

Each is independent of the others; sizes are S (an hour or two), M (a day) or L.

### P1. Test-only and dead code out of `lib/` (S)

Production modules carry functions only tests call, which widens the API a reader
has to understand:

- `Guardian.Storage`: `append/2`, `dump_table/1` and `table_row_count/1` have no
  callers in `lib/`. Not `delete_table/1` and `delete_segment/1`: they have no callers
  either, but they are the documented operator deletion path from the remote console
  (spec section 9, system.md section 4.6), so they stay in production. Check
  the spec and system.md for other console uses before moving anything, since a search
  for callers misses them. `dump_table/1` is the only caller of
  `Segment.count!/1`, `keys!/1`, `get_column!/2` and `ok!/1`. `storage/AGENTS.md` still
  says Storage's own callers use those bang readers. Keep `storage_read_timeout/0` and
  `exit_unavailable/1`, which `schema/1` uses.
- `Guardian.Storage.Segment.full/2` and its `:full` call handler: tests only.
- `Guardian.AST.Tokenizer.truncate_after_semicolon/1,3` and `split_tokens_at_row_col`
  (about 45 lines): tests only.
- `Guardian.Query.Evaluation.pre_eval/1` (constant folding) and
  `Guardian.Rules.RuleSet.validate/1`: tests only. Runtime queries do no folding, so
  `Evaluation`'s `@non_deterministic_functions` list serves only `pre_eval/1` and moves
  with it; `query/function/AGENTS.md` names that list and changes too.
- No callers at all: `Guardian.Utils.simultaneously/2` (its test goes with it),
  `RuleSet.max_files/0` and `max_tables/0`.
- Public but used only in their own module, so private: `RuleSet.valid_name?/1` and
  `error_key/1`, `Rules.Server.lock_key/0`. Their moduledocs name `error_key/1` and
  `lock_key/0`; reword those references too.
- Commented-out code: `ast/parser.ex` around line 680 and `query/resolver.ex` around
  line 151.

Move the test-only functions to helpers under `libtest/` (or into the tests), delete the
dead ones, and update `storage/AGENTS.md` and Storage's moduledoc to match. Check each
function's callers again first, since tests may reach some through other helpers.

### P2. One home for MCP caller fields and the recorders' bounded send (S to M)

`Guardian.Web.QueryParseErrors.record/5` and `Guardian.Web.QueryLog.record/4` repeat the
same steps: find the recorder, check its message queue against a cap, cast without
waiting, and catch and log anything that goes wrong. Both also define the same `sync/1`.
The two differ in what they do on a full queue (QueryLog counts the drop for the next
row's `dropped_before`; QueryParseErrors only logs), so a shared helper takes that as a
callback or returns which case happened. Separately, `bound_caller_fields/1` and
`mcp_caller/1` live in QueryParseErrors but describe the MCP caller; QueryLog and the
MCP server call them from there. Move them to a `Guardian.Web.Caller` module.

### P3. Cluster-wide lookups under Query (M)

`Guardian.Cluster.connected_nodes/0` and `Guardian.Cluster.Metadata` raise
`Guardian.Query.Error`, and Query is their only user (the resolver, the schema virtual
table, the executor), so Cluster and Query depend on each other. Metadata is a
cluster-wide Storage schema lookup. Moving both under Query would leave Cluster as
discovery only and break the cycle. Caution: `Metadata.local_schema/1`,
`Metadata.local_schemas/0`,
`Storage.ready?/0` and `DistributedStream.node_schedulers/0` are called by name on other
nodes, so renaming a remotely called module or function makes queries fail during a
rolling deploy until every node runs the new build. Keep the remote entry points'
names, or keep delegates under the old names for one release.

### P4. One duplicate-clause helper in the parser (S)

`Guardian.AST.Parser` checks for a repeated FROM, GROUP BY, HAVING, ORDER BY and LIMIT
with five copies of "throw if the field is already set" (about lines 437 to 498). The
check runs at the second keyword, before its clause is parsed, so `SELECT 1 LIMIT 1
LIMIT` reports "Duplicate LIMIT clause" rather than a parse error in the missing value.
A pre-parse helper such as `reject_duplicate!(statement, field, label, tokens)` keeps
that order and makes each check one line; a helper that took the parsed value would
not. WHERE merges repeated clauses on purpose and stays as it is. No test pins these
messages today: add one per clause, including a duplicate with a missing or invalid
value like the example, before refactoring.

### P5. One table-name check (S)

The invalid-table-name message is built by hand as
`Exception.message(%Guardian.Engine.InvalidTableNameError{table: table})` in
`Guardian.Web.Ingest` and `Guardian.Rules.RuleSet`, beside the raising check in
`Guardian.Engine`. A `Guardian.Engine.check_table_name/1` returning `:ok` or
`{:error, message}` would serve all three. Engine already calls
Rules, so put the check where it adds no new dependency cycle (the error module itself
is a leaf).

### P6. Smaller items

- `Guardian.Counters.Store.add_row/6` nests `if`, `with`, `if`, `with`; a helper for the
  second `insert_new` and one `with` chain would flatten it. `increment/7` has a smaller
  version of the same (S).
- `Guardian.Rules.publish/1` and `put_store/1` (`:persistent_term` setters) and
  `published/0` (its reader) are `@doc false` on the public facade, used only by the Publisher and Server.
  A private registry module would hide them (S).
- UTF-8-safe truncation is written twice, `Guardian.Query.Text.truncate/2` and
  `Guardian.Query.Failure`'s own, with different algorithms; Web uses `Query.Text` only
  for truncation. A leaf helper could serve both, provided Failure keeps its
  `String.replace_invalid` step and its `"..."` suffix (S).
- `Guardian.AST.Tokenizer` also works out source positions for error messages and rule
  line numbers (`position`, `token_rows`, `end_position` and their helpers), each
  rescanning the source. It would split cleanly into a source-position module; do it
  only when the tokenizer is next changed (M).
- `Guardian.Rules.RuleSet` deduplicates, drops UNSETs and orders statements once for its
  error checks and again in `plan/1`; the first pass could hand its result on (S,
  optional).

## Declined

- Splitting `Guardian.Query.DistributedStream`: large, but organized into routers,
  senders and receivers with protocol rules that would scatter across files.
- Routing `Guardian.Query.ColumnOrConstant`'s per-arity clauses through one general
  function: it would allocate a list per row on a hot path.
- Merging the segment exit-reason checks: they look alike but mean different things
  (`terminate` deliberately leaves out `:normal`).
- Moving the rule grammar out of the parser: it shares about ten private parser
  helpers, which would have to become public.

## Possible bugs

Each needed a closer look before a fix; the first is fixed (above).

1. GROUP BY partitions (`DistributedStream.partitions/1`) include every connected node
   that answers, with no readiness check, while `Cluster.connected_nodes/0` leaves out
   peers whose Storage is not ready. Aggregation work can therefore go to a peer that is
   starting or stopping; if it goes away mid-query, the query fails. Rules reload and the
   counter context use `Node.list/0` directly, which may be right for them.
2. `Guardian.Cluster.Metadata`'s failure message puts `inspect(reason, limit: 5)` into a
   caller-facing `Guardian.Query.Error`, where the rest of the code names failures only
   through `Guardian.Failure` or `Guardian.Query.Failure`. Only the admin key can query,
   so the exposure is small, but it breaks the documented rule.
3. `ColumnOrConstant.n_to_list_or_constant/1`'s single-column case does not check that a
   constant tail has the first column's row count; the other arities do. Harmless while
   callers pass matching counts.

## Validation

`mix format --check-formatted`, `mix credo`, `MIX_ENV=test mix compile
--warnings-as-errors` and `mix test --warnings-as-errors --include cluster --include
lifecycle` pass. The new deployment test was checked to fail when a guide names the
pinned OTP version.
