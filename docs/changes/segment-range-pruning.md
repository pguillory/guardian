# Segment range pruning

Status: complete.

## Problem

Every query read every segment of its table. Nearly every log query is windowed by
time ("errors in the last hour"), and a table of logs, at many times the volume of
today's largest tables, kept for 15 days, would make such queries scan the whole
retention and run into the 30-second query time limit.

## Behavior after the change

1. Each AND-ed conjunct of a SELECT's WHERE on a stored table (through parentheses)
   that compares a column with a constant, `<`, `<=`, `>`, `>=` with the column on
   either side, or `column BETWEEN a AND b`, becomes a pruning condition. Before
   reading a segment, the node holding it asks the segment its range of each named
   column and skips it when some condition is true for none of its rows.
2. A comparison is true only for two numbers or two strings (strings byte by byte),
   and null otherwise, so a segment's range is two pairs: the least and greatest
   number, and the least and greatest string. A number bound is checked against the
   first, a string bound against the second. A segment without the column, or without
   values of the bound's type, is skipped. Mixed integers and floats compare exactly,
   as the operators do.
3. Only persisted segments answer with a range: their rows can no longer change. A
   writable segment, or one frozen but not yet written, answers `:unknown` and is
   always read. A persisted segment computes a column's range on the first request
   (two NIF scans of that one column) and keeps it for its life. Nothing is added to
   the file format and nothing is computed at load.
4. A bound is any expression without a column, an aggregate, `random()` or
   `generate_uuid()`. The planner evaluates it once and substitutes the value into the
   WHERE, so rows are filtered with the same value segments were skipped with. Without
   that, `now()`, read per row, would move past the bound used for skipping during the
   query, and `timestamp < now()` could miss rows. Visible effect: `now()` in such a
   bound is read once per query rather than once per row. A bound that evaluates to
   anything but a number or string is left as written and gives no condition.
5. OR, NOT, `=` and `IN` give no conditions (possible follow-ups). The virtual
   `schema` table and SELECT without FROM are unaffected.

Granularity: a segment holds up to 16,384 rows and is written at most an hour after
its first row, and events arrive roughly in time order, so ranges are tight. A busy
table gets many small-range segments; a quiet one gets about one per hour.

## Product spec impact

`docs/product/spec.md` section 6.4 gains a paragraph saying a bounded query reads only
the segments whose values can fall within the bound; section 7 item 8 says which WHERE
shapes skip persisted segments, that writable segments are always read, and that such
a constant, `now()` included, is evaluated once per query. The overview is unchanged.

## Validation

1. Unit tests: `test/guardian/query/pruning_test.exs` (conditions from each operator,
   either side, BETWEEN, nesting, constant folding including `now()`, what is never
   folded, and the range check for numbers, strings, unknown and absent columns),
   `min_max_string` in `test/guardian/storage/column_test.exs`, and segment ranges in
   `test/guardian/storage/segment_test.exs`.
2. End to end: `test/guardian/query/segment_pruning_test.exs` builds persisted
   segments of string, number, mixed and absent timestamps plus a writable segment,
   and checks for each WHERE that the rows equal those of the same WHERE hidden from
   pruning behind `NOT NOT`, and how many segments are read.
   `test/guardian/query/segment_pruning_cluster_test.exs` does the same across two
   nodes, each skipping its own segments.
3. Realistic data: a local synthetic usage-style table
   (756,000 rows over 15 days ending now, 2,100 an hour, one segment per hour as
   one-hour rotation gives at that volume). Every query returned identical rows with
   and without pruning. Segments read and times:

   | Query | Read | Pruned | Unpruned |
   | --- | --- | --- | --- |
   | last hour, `count`, `avg` | 1/360 | 2 ms | 1,091 ms |
   | last day, GROUP BY service | 24/360 | 36 ms | 1,123 ms |
   | one day five days ago (`now()` bounds), GROUP BY type | 25/360 | 49 ms | 1,425 ms |
   | the same day with literal bounds | 25/360 | 54 ms | 130 ms |
   | last 3 hours, failures, ORDER BY | 3/360 | 2 ms | 949 ms |
   | `time_ms` in the last 2 hours | 2/360 | 2 ms | 701 ms |
   | no WHERE, `count` | 360/360 | 229 ms | 228 ms |

   The first windowed query, which computed all 360 segments' ranges cold, took
   31 ms. Bounds on `now()` also gain from being evaluated once instead of per row.

## Deployment

No migration, configuration or format change; existing segment files work as they
are. Ranges are computed lazily after a restart.
