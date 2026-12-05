# Guardian system architecture

This document describes how Guardian is built: its processes, the paths an event and a
query take through them, the storage engine, the interfaces, clustering, configuration,
deployment, and testing. Each part says why it is built that way and where it falls
short.

How this fits with the other docs:

1. What Guardian does, as a caller sees it, is the [product spec](../product/spec.md),
   which extends the [overview](../product/overview.md). This document assumes it and
   cites its sections instead of repeating behavior.
2. Trust boundaries, the API keys, secrets, and logging exposure are the [security architecture](security.md). This document links
   to it rather than restating it.
3. Rules for editing a subsystem are in the `AGENTS.md` file in each `lib/` directory.
   Those files are the working notes for agents changing that code; this document is
   the map that connects them.
4. Known limits are named where they arise and collected in section 12.

Where behavior was not verified, this document says so.

## 1. The shape of the system

Guardian is one Elixir release (on the Elixir and OTP the `Dockerfile` pins) with
three native components written in C. Each machine runs the whole system: HTTP and
MCP interfaces, the ingest path, a columnar storage engine over files on the
machine's own disk, and a query engine. Machines that can see each other form a
cluster in which every query and schema lookup runs on all of them.

```text
            producers, agents, scripts
                       |  HTTPS at the deployment's edge, then HTTP to GUARDIAN_PORT
                       v
  Bandit -> Guardian.Web.MainRouter -+- GET /health
                            +- /api/json -> Guardian.Web.JsonApi (auth, JSON, request log)
                            +- /mcp      -> Guardian.Web.MCP.Router (auth) -> Anubis -> Guardian.Web.MCP.Server
                                    |                     |
                           send_events                  query
                                    v                     v
                          Guardian.Web.Ingest -> Engine     Guardian.Query.Resolver -> Guardian.Query.Planner
                                    |                     |       \-> Guardian.Cluster.Metadata
                                    v                     v
                          Guardian.Storage.MutableSegments   Guardian.Query.run -> Guardian.Query.DistributedStream
                                    |                     |   workers on every node
                                    v                     v
                 Segment processes (NIF columns)       Guardian.Query.Evaluation
                                    ^                     | segment IDs only
                                    +---- Storage reads <-+ (segment_row_count,
                                    |                        get_column, by ID through
                                    |                        ReadableSegments)
                 each segment persists itself -> {table}.{id}.seg on the volume,
                 then serves from the mmap'd file
```

The design follows from the product commitments (spec section 1):

1. Single user: there is no identity, namespace, or permission model anywhere in the
   code. Every storage and query operation is scoped by table only.
2. Schemaless: storage keeps one column per distinct flattened key, holding any mix of
   types, and the schema is whatever per-type counts the stored columns report. There
   is no catalog to keep in sync.
3. Predictable ingestion: the write path is a validation step, the table's rules (if
   any, compiled in memory), and an append to an in-memory segment. It calls no
   external service, and nothing on it waits for disk.
4. Read-only queries: the query language has no write statements, so the query engine
   only reads segments and builds temporary results.
5. Self-observing: Guardian's own metrics and logs go through the same ingest path as
   producer events, so they are ordinary tables.

## 2. Runtime and supervision

### 2.1 The supervision tree

`Guardian.Application` (the application module) starts these children in order, under a
`:one_for_one` supervisor:

```text
Guardian.Application (one_for_one)
├── Guardian.Rules.Server                     loads the rule store, publishes compiled rules, reloads when a writer asks
├── Guardian.Counters.Restarter               trapping lifecycle owner; backs off subtree recovery
│   └── Guardian.Counters.Supervisor (one_for_one)
│       └── Guardian.Counters.Store           ephemeral node-local ETS counter storage
├── Storage (supervisor, rest_for_one)
│   ├── Guardian.Storage.Schema               per-table schema of frozen segments
│   ├── segments (supervisor, one_for_all)
│   │   ├── Guardian.Storage.SegmentSupervisor  DynamicSupervisor: every segment, temporary (shutdown budget 90 s each)
│   │   ├── Guardian.Storage.ReadableSegments   registry of every segment; loads all files at boot; expiry, deletion
│   │   └── Guardian.Storage.MutableSegments    registry of writable segments; creates and rotates them
│   └── Guardian.Storage.SegmentExpiration    deletes segments older than 15 days, every 10 minutes
├── SystemStats                      one system_stats row per second
├── Guardian.Web.QueryParseErrors             records query parse failures, asynchronously
├── Guardian.Web.QueryLog                     records every API query in `queries`, asynchronously
├── Guardian.Web.IngestIdempotency            bounded, node-local client-keyed ingest receipts
├── Web (supervisor, rest_for_one)
│   ├── Guardian.Web.MCP.Server               Anubis's MCP server supervisor: session registry,
│   │                                         one process per session, request tasks
│   └── Bandit.HTTP                  HTTP listener on GUARDIAN_PORT, default 8080 (shutdown 500 ms)
└── DNSCluster                       peer discovery; does nothing unless DNS_CLUSTER_QUERY is set
```

Why this order:

1. Guardian.Rules.Server starts first: its `init` loads and validates the whole rule set from
   the store (section 3.4). Any failed read, wrong credentials and a missing bucket included, is retried until
   the store answers (backoff up to 10 s), so Guardian is not up meanwhile; invalid
   settings refuse startup. Starting before Storage makes invalid settings fail in
   seconds instead of after every segment has loaded. It
   holds nothing the ingest path needs between calls: the compiled rules are in
   `:persistent_term`, so if it restarts, ingestion keeps the published rules and the
   new process reloads in the background instead of failing again.
2. Guardian.Counters.Restarter starts after Guardian.Rules.Server and owns a linked counter supervisor
   that starts Store with an empty public ETS table. It does no loading and is independent of rule
   compilation and event storage. Invalid Store options still refuse startup. Storage
   starts next, and `ReadableSegments.init/1` loads every segment file on the
   volume before returning. Supervisors start children one at a time, so the HTTP
   listener does not exist until all stored data is loaded. That is what lets
   `GET /health` double as a readiness check at boot (spec section 4.3), and it is why
   boot time grows with stored data. After boot, `GET /health` answers 503 unless
   `Guardian.Storage.ready?/0`: every Storage child is registered. It only looks up names, so it
   never blocks on a supervisor that is restarting children; because a GenServer
   registers its name before its `init`, it relies on MutableSegments starting after
   ReadableSegments has finished loading, also when only their group restarts.
3. The writers of built-in tables (SystemStats, Guardian.Web.QueryParseErrors, Guardian.Web.QueryLog)
   start after Storage because they write to it.
4. Web starts after everything it calls.
5. Shutdown starts with `Guardian.Application.prep_stop/1` setting a flag:
   `Guardian.Storage.ready?/0` answers false, so peers leave this node out of new queries and
   `/health` answers 503, and `Guardian.Query.execute/1` refuses new queries. No lock: a query
   already running, or racing the flag, can fail. The tree then stops in reverse: discovery stops, then the HTTP listener (in-flight requests
   get at most 500 ms), so no new events arrive while Storage persists what it holds.

Inside Storage, `:rest_for_one` puts Schema first, which every segment calls when it
freezes, and SegmentExpiration last. Between them, the segments run under
SegmentSupervisor, a DynamicSupervisor, as `:temporary` children (a crashed segment
stays dead), and ReadableSegments and MutableSegments are plain registries that monitor
them (section 4.2). Those three form a `:one_for_all` group: a crash of any restarts all
three, and the restart reloads every file. ReadableSegments loads into a table under
another name and renames it when every file is in, so until then queries on the
machine fail instead of answering from part of its data. Stopping the group, for a restart or at
shutdown, stops SegmentSupervisor with `:shutdown`, which stops every segment
concurrently; each traps exits, and its `terminate` writes its file if it still has
unwritten rows. So a crash of either registry, or of the supervisor short of a kill,
writes the writable segments before the reload, and loses nothing unless a write fails
or overruns its budget; ingest and queries on the machine fail meanwhile, and
`/health` answers 503. A Schema crash restarts everything after it; a segment that
freezes while Schema is down crashes on its call to it and loses its rows.
SegmentExpiration skips its tick while Storage is not ready, since it outlives a
restart of the group. Shutdown needs only the segments' budget: they stop at once
together, 90 s at most each; the two registries keep the default 5 s but stop at once,
and the supervisors in between have no budget of their own (`:infinity`). A
deployment must give the VM longer than that between SIGTERM and a kill: on Fly, the Fly guide's 150-second `kill_timeout` covers it after
`bin/fly-start` has drained the tunnel connector (up to 10 s, and 20 s at worst before
it is killed; section 10.1), leaving about 40 s for the processes that stop before
Guardian.Storage.

`Guardian.Application` uses the default restart intensity (3 restarts in 5 seconds). The release starts
the application as permanent, so if Storage or Web keeps crashing the VM exits, and the
deployment's supervisor restarts it (on Fly, the platform's default restart policy,
which restarts a machine whose process exits with an error).

Counter failures use a separate restart boundary. Guardian.Counters.Supervisor restarts each
child independently, with its own 3-in-5-second intensity. Guardian.Counters.Restarter traps
the linked subtree's exits, so even exhaustion (which exits with `:shutdown`) never
spends Guardian.Application's restart allowance. It logs an error with a fixed reason category and
retries after 15 seconds, doubling after each failed start or short-lived recovery
to a four-minute cap. One continuously healthy minute resets the delay. Failed
starts retry without crashing the owner, including when a prior owner's subtree
still holds names; it never adopts an old generation. A recovery logs at info.
On orderly shutdown Guardian.Application stops the stable owner, which synchronously stops its
subtree before exiting; no counter failure is logged and no retry survives.
The owner has an infinite shutdown budget for this cleanup, while its leaf child
retains the default five-second budget.

### 2.2 Native code

Two C components live in `src/` and are built by the Makefile through
`elixir_make`:

1. `column.c` (`priv/column.so`): the column NIF. It implements typed, packed columns
   and every per-column operation the query engine uses (arithmetic, comparison,
   filtering, type counts). See the [column reference](storage-columns.md).
2. `mmap.c` (`priv/mmap.so`): maps a segment file read-only and returns it as a
   binary. The descriptor is closed at once, and the mapping is removed when the last
   binary referring to it is garbage collected, so deleting a mapped file is safe.

Native code is used where it pays: columns because evaluation runs over every value of
a column. A NIF runs inside the VM, so a NIF bug can abort the whole node; the column
NIF validates every value before it can reach a C `assert`
(`lib/guardian/storage/column/AGENTS.md`), but packed binaries it is handed are trusted. No
dependency brings native code of its own and no system library is linked, so the
build needs only a C toolchain and nothing in it is x86-only. Regular expressions
(`RLIKE`, `replace`) run on Erlang's built-in `:re` (section 5.6; `LIKE` is matched in
Elixir), and `count_distinct` uses `hypex`, a HyperLogLog written in Elixir.

## 3. Ingest path

```text
POST /api/json/send_events or MCP send_events
  -> Guardian.Web.Ingest.send_events/1           request validation, result shaping
       -> Guardian.Web.IngestIdempotency.run/6   optional keyed claim/receipt around Engine
  -> Guardian.Engine.ingest_events/2             table name check, then each event on its own
       -> Guardian.Storage.Flattening.flatten_event/1
       -> drop invalid values and over-long keys
       -> Guardian.Rules.run_with_metadata/2, if rules exist (3.4): in the caller, one outcome per event
       -> drop invalid values the rules produced
       -> Guardian.Storage.append_flattened_result/2
            -> MutableSegments: pick the table's writable segment
            -> Segment.append (GenServer call into the segment process)
```

Internal writers go through `Guardian.Engine.log_event/2`, which stringifies keys and calls
`Guardian.Engine.ingest_event/2`, the raising single-event variant of the same path,
which never runs rules.
`Guardian.SystemStats`, `Guardian.Web.Logger` and `Guardian.Web.QueryParseErrors` call `Guardian.Engine.try_log_event/2`,
which returns a failure as `{:error, kind}`, so a write that fails (Storage restarting,
say) is skipped and logged by kind instead of crashing SystemStats, failing the
request, or crashing the recorder.

`Guardian.Failure` is the leaf helper for value-free diagnostic labels, shared by Engine,
Storage, Query and Web. It depends only on the standard library. Query
errors returned to callers are described separately by `Guardian.Query.Failure`.

Client idempotency keys are checked only at `Guardian.Web.Ingest`, shared by HTTP and MCP.
The coordinator returns plain outcomes (ran, duplicate with its failed-event count,
or a changed/pending/uncertain conflict); `Guardian.Web.Ingest` maps them to the
receipt body and HTTP 409/MCP tool-error messages. The supervised
`Guardian.Web.IngestIdempotency` coordinator starts before Web and never runs
ingestion itself. Its GenServer atomically claims `{table, key}` and monitors the
caller; that caller runs Engine and synchronously records a compact completion
before returning. Token and owner checks prevent stale completion/cancellation.
Caught exceptions, throws or exits explicitly record uncertainty before reraising;
monitoring alone cannot notice a failure caught by a reused HTTP/MCP process.

Only independent copies of bounded table/key strings, a SHA-256 digest of
deterministically encoded `{events, return_keys}`, tokens, monitors, status/count
and expiry are kept. There are at most 10,000 entries. Completed and uncertain
entries enter a monotonic expiry tree, cleared on claim (as of the caller's `now`, a
required argument) and every second, and live for ten seconds after completion, which
the coordinator stamps with its own clock. Pending entries do not expire. At capacity the
oldest completed entry is evicted first; with only pending entries left, the new
batch runs unprotected. Coordinator calls time out after 100 ms and catch exits;
unavailable claims fail open without logging, and completion failures do not hide
results. Timed-out claims receive an ordered token cancellation on the exact
coordinator pid, preventing a late claim from stranding a long-lived caller's slot.
No payload or full response is retained. No state is replicated or persisted:
retries on another node, cache eviction, expiry, fail-open operation and coordinator
restarts can duplicate batches. See spec section 5 for receipt/conflict semantics.
An MCP call can wait behind an earlier call in the same session before reaching the check.

### 3.1 Validation in Engine

1. Table names are checked once per request, before any event is touched. The rule
   (`[a-z_][a-z0-9_]*`, at most 64 bytes, not a tokenizer keyword or reserved name) is
   exactly what SQL can address as a bare identifier, so every stored table can be
   queried, and it keeps names safe inside filenames. The keyword list comes from
   `Guardian.AST.Tokenizer.keywords/0`, so the rule follows the tokenizer.
2. Each event is flattened (section 4.1) and every flattened value is checked with the
   column NIF's own validity test (`Guardian.Storage.Column.valid_value?/1`) and every key
   against the 250-byte limit. Invalid entries are dropped one by one; the rest of the
   event is stored. Using the NIF's own test means the rules cannot drift from what a
   column accepts.
3. The validated flat row is what gets stored, and it is also what the caller gets
   back (spec section 5 item 4): after rules, exactly the stored columns. Nothing in
   Guardian rebuilds nested JSON from a flat row; ingest results, queries and stored
   segments are all flat, and a dropped value shows only as a missing column.
4. Expected failures are data, per event: a value that cannot be stored, or an explicit
   storage refusal (both not stored). Engine catches nothing else. An exception or exit,
   in rules or once an append has started (a timed-out call can still complete), fails
   the whole request (spec section 5 item 6), and its details reach the server log
   through the web server or the crash report.

Why validation lives in Engine and not Storage: Engine is the boundary where caller
input becomes a row and the place that tells the caller what was stored. Storage
re-validates values as an assertion (`Guardian.Storage.Value.validate/1`), so a caller that
bypasses Engine fails loudly instead of corrupting a column.

### 3.2 Appending

`MutableSegments` keeps an ETS table of writable segments, keyed by segment ID with
the table name and segment PID. The append runs in the caller's process: it reads the
table's writable segments from ETS and calls one directly. Only creating a segment, or
rotating one out to persist, goes through the MutableSegments process.

1. A table normally has one writable segment. A new one is created only when the table
   has none (on first write, and after the previous one fills). The selection code
   picks between two random candidates by mailbox length when there are several, but
   nothing currently creates a second segment while one is open, so all writes to one
   table go through one segment process. Different tables append in parallel.
2. The segment appends a row atomically: every value is validated before any column
   changes.
3. A segment is full at 16,384 rows, when the packed size of its columns reaches its
   64 MiB budget, or one hour after its first row
   (`GUARDIAN_MUTABLE_SEGMENT_MAX_AGE_MS`).
   The budget is soft: the row that crosses it is stored. The row that fills a segment
   has the segment persist at once, so a quiet table does not wait for a
   next row.
4. An append that finds the segment full or dead retries in a new segment. An append
   that times out or crashes the segment is not retried, since it may have stored the
   row or may crash the next segment too.
5. A row is visible to queries as soon as the append returns, because queries read
   writable segments too (section 4.2).

Why one in-memory segment per table, appended through a process: the column NIF has no
locks and reallocates buffers as it grows, so a column must be touched by exactly one
process. Making that process the segment itself gives atomic rows and simple
visibility. The cost is that a table's ingest rate is bounded by one process, and an
append waits behind any reads queued on that segment (each read of a mutable column
packs a snapshot of it; `lib/guardian/storage/AGENTS.md` covers the costs).

### 3.3 What the ingest path does not do

1. No durability wait: a successful response means the row is in memory, not on disk.
   Spec section 9 item 3 states the crash window.
2. No batching across events or enrichment. Each event is its own append call.
   Duplicate suppression is limited to the optional short-lived client-key
   receipts around Engine (section 3 above).
3. No bound on flattening cost beyond the 8 MB request body. Engine also flattens
   each event twice.
4. Request logging is synchronous: `Guardian.Web.Logger` writes the `web_requests` row through
   Engine before the request runs, so a stalled Storage delays every JSON API request.

### 3.4 Rules

Rules ([spec section 5.1](../product/spec.md#51-rules)) are files of SET, UNSET, TRACK and LOOKUP statements, `<table>/<name>.gsql`,
in a rule store: a local folder or an S3-compatible bucket (`lib/guardian/rules/AGENTS.md`;
the design and its reviews are `docs/changes/ingest-rules.md`).

1. Parsing and validation: `Guardian.AST.Parser.parse_rules/1` parses a file (statement words
   are matched by position, not reserved). `Guardian.Rules.RuleSet.prepare/1` takes the whole
   set and returns each table's resolved `Guardian.Rules.Plan` (dependencies ordered, UNSETs last,
   identical duplicates merged) or its errors: parse errors, paths and limits,
   invalid scalar/aggregate use, a field defined two ways and cycles.
   `prepare/1` validates counter operators/scalar clauses/windows/targets,
   orders SET/TRACK/LOOKUP expression dependencies with a LOOKUP-before-TRACK
   barrier, and binds immutable definition identities through `Guardian.Rules.Resolution`.
   Invalid target tables propagate to dependent plans to a fixed point.
   It is pure. Typed per-kind steps (`Guardian.Rules.Step`), scalar/counter checks
   (`Guardian.Rules.Validation`) and dependency ordering
   (`Guardian.Rules.DependencyGraph`) are separate from rule-set orchestration.
   Server uses the same `prepare/1` on boot, reload and both sides of write
   admission, and Publisher publishes its per-table results as they are: there is
   no retention of prior plans, so boot and reload give the same result. Local
   candidates have `resolved?: false`; only successful whole-set resolution marks
   them ready for compilation.
2. Compilation: `Guardian.Rules.Compiler` turns a plan into a module from a fixed template,
   calling `Guardian.Rules.Runtime.run/3` with dependency levels of typed steps as literals
   (expressions run through the scalar evaluator, `Guardian.Query.Eval` on an event map).
   Each table has one module, named from the table (`Guardian.Rules.Compiled.<table>`,
   `Compiler.module_name/1`): table names are dot-free, so names are distinct, the
   prefix is reserved for generated modules, and at most 95 characters. Atoms grow
   with the distinct tables that have had rules since the node started.
   Compiler independently refuses unresolved candidates and LOOKUPs without bound
   targets.
   A plan holds only its flat steps; Compiler derives the dependency levels from them
   once at compile time and writes them as one literal in a fixed Erlang
   abstract-format template, compiled to a binary without loading. A generated module
   also has `table/0` and `hash/0`; Publisher reuses a module whose hash is unchanged.
3. Publication: `Guardian.Rules.Publisher` owns activation and publication,
   synchronously inside Server's callbacks, and has no state. Server keeps store
   reads, reload, locked writes and admission. One `:persistent_term` map holds table
   to module, or `{:invalid, message}`. A change replaces a table's module in place
   with the VM's hot code swap: an activation compiles every changed table to a
   binary, soft-purges each one's old code, loads them all at once
   (`:code.atomic_load/1`) and publishes the new map, so a change is all or nothing on
   each node. Loading over old code would kill a process still running it, so if a
   soft purge fails nothing loads and the activation fails with "rules changed too
   recently; try again". A row runs its module only while reading the levels
   (`apply/2` tail-calls the runtime), so that takes two changes milliseconds apart. A
   deleted or invalid table leaves the map but its module stays loaded, uncalled, so a
   row that read the map just before cannot find it gone; new rules for the table
   replace it. A Server restart keeps the map and modules. A write checks the same
   condition before saving, on every node: under the lock, each connected node's
   Server soft-purges what it would load for the new set's plan hashes
   (`Publisher.purge_for/1`), and any refusal fails the write with nothing saved.
   The check runs in the Server, so it never interleaves with an activation there. A
   node that doesn't answer in 10 s (or answers with an error) is not waited on; its
   own pre-load purge still protects it, and if that fails it misses the reload and is
   named as unconfirmed. The lock is released right after the save, so an earlier
   write's reload can still reach a node after this write's check passed there; a
   purge that then fails at this write's reload has the same outcome. A Server waiting
   on a peer's Server (a check or a reload) while that peer waits on it, as when one
   writer's broadcast meets the next writer's check, stalls both until the 10 s
   timeout; the waiting writer then treats that node as not answering. No prior plans
   or per-reload history are kept. Write admission compares only the stored sets'
   preparation errors.
4. Running: `Guardian.Rules.Runner` runs a batch in the caller, one row at a time, with
   no time or memory limit; a raise fails the request. It reads the map per row.
   `Guardian.Rules.Runtime` threads the flattened row, a flat map, through the
   statements: reads and the evaluation context are the map itself, WHERE applies
   when true, SET, TRACK and LOOKUP put one key and UNSET deletes one key, so a
   statement costs what it touches. SET/UNSET exceptions fail the request; counter
   exceptions supply aggregate defaults and continue, including final UNSETs.
   Engine captures private Unix/monotonic arrival coordinates
   (`Guardian.Counters.Arrival`) before each event's validation; they are carried
   outside the row and never automatically stored.
   Runner takes each event's membership snapshot as its rules start. Generated
   modules accept this context through `apply/2`; `apply/1` creates a fresh event.
5. Loading: at boot, on every write, when a writer asks a node to reload, and once in
   the background after the rules process restarts; nothing reads on a timer, because
   rules change only through writes. A failed reload is not retried, and the writer
   lists the node as unconfirmed. A connected node that missed a reload catches up at
   the next one or at restart. The store is listed (a
   bucket under its prefix, or every file in a local folder through the generic
   `Guardian.ObjectStore.Local`); objects not ending in `.gsql` are ignored, a `.gsql`
   object at any other path than `<table>/<name>.gsql` is a path error that belongs to
   no table, and
   objects whose ETag changed are fetched with `If-Match` on the listed ETag (a change
   in between restarts the read). A table whose stored copy is invalid is published
   as invalid, at boot and on every reload alike.
6. Writes (`Guardian.Rules.Server`): take the lock, an object in the store at
   `_write.lock` (the object-store client's generic key lock, `Guardian.ObjectStore.Lock`:
   `If-None-Match: *` create, 120 s lease judged by the store's own clock, takeover of
   an expired or released lock with `If-Match`, ownership-safe release; one attempt,
   so a held lock fails the write at once as `{:error, :busy}`), read the set
   from the store, refuse the change if it adds an error,
   save the one file conditionally, release, publish locally, and ask
   every connected node to reload (10 s). A failed save releases the lock too and says
   the file may have been saved. Server owns the rule lock key and lease.
   A local folder writes each rule or lock file through
   `Guardian.AtomicFile.write/2`, as segments are written (section 4.3): a crash never
   leaves a torn file, but a power
   loss can roll a recent write back to the previous version, or to no file for a
   new key (no directory fsync), and a crash mid-write can leave an ignored
   `{key}.{n}.tmp` file.
7. The S3 client is the generic `Guardian.ObjectStore.S3` (`lib/guardian/object_store/`):
   `req_s3` (signing, `s3://` URLs, path-style on R2, ListObjectsV2 parsing), region
   `auto` for R2, 5 s connect and 15 s receive timeouts, no retries. A failed store call
   is `:not_found`, `:precondition_failed` or a message.

Why a lock object and not `:global`: `:global` gives each side of a partition its own
lock. Why no manifest: the design keeps the store as plain files, so a set
validated on a write is serialized by the lease but not fenced: a writer stalled past
its lease, or a request applied long after it was abandoned, can still leave an
invalid set, which loading then handles per table (spec section 12).

### 3.5 Counters

`Guardian.Counters.Store` is the node-local foundation for TRACK/LOOKUP
(`docs/changes/ingest-rules.md`). Public whole-set validation and Compiler admit
resolved counter plans; generated modules run them through the typed-step
dispatcher (`Guardian.Rules.Runtime`), which prepares each counter statement,
runs the level's ops through `Guardian.Counters.Execution` in the counters layer
and writes the results into fields. Counter execution keeps LOOKUP-before-TRACK ordering,
uses the mutation's returned state for current-event inclusion, defaults the
whole result on any failed operation, and leaves SET/UNSET failures fail closed.
Buckets retain the complete oldest intersecting interval (overcount bias).
TTL durations decrease toward bucket_end+window, anchored to private monotonic
arrival coordinates; network/queue transit can delay physical expiry. Only
definite lost races retry (add found a row, cas found another token or no row),
with three total attempts.
It adds no external service. SET/UNSET-only events capture private arrival/routing
metadata but make no counter-store calls. Counter identities include table, output
name and the SHA-256 of canonical TRACK source; LOOKUP plans bind target identities.
Edits start fresh, while moves/comments/whitespace retain state. Queries only read
stored historical output fields. No later rule/storage failure rolls back updates.

Counters and queries share one aggregate registry, `Guardian.Aggregation`, with one
configuration per aggregate: every registered name/arity is a TRACK operator, and
TRACK validation checks the same registry the parser uses. Step construction builds
each TRACK's immutable `Guardian.Counters.Definition` (counters layer), the single
owner of its identity, operator, window/bucket sizes and grouping arity; Rules
derives the identity and window from rule text, and the definition sizes the
buckets. Validation checks its operator
and window before plan construction; LOOKUPs bind the same definitions, and Runtime
reuses them rather than constructing metadata per event. Execution selects the aggregation
with `Guardian.Aggregation.fetch!(name)` from the definition's operator and passes
it through empty/start/merge/finish and key machines. Resolution owns the
struct-shaped input used to hash LOOKUP targets and encodes it deterministically;
it keeps the former `Guardian.Rules.CounterDefinition` atom as a frozen format tag,
so moving the definition into Counters changed no hash
(`docs/changes/counter-definition-layer.md`). The name/arity also controls
native-count dispatch. This metadata
representation preserves counter identities and dependent plan hashes.
Every aggregate has an empty mergeable state, an exact identity of its merge; a
query's no-rows default is that state finished, so a missing counter and an empty
query give the same result (sum's is null). Arbitrary and the top-N family use the
non-storable atom `:empty`, distinct from a real null. HLL is precision 8/Bitstring
(256 bytes) everywhere. Count finishes raw: the int64 limit applies where values
are stored (Engine's rule-output validation, query column construction). Average
skips states with no values, retaining signed-zero bits. All arithmetic, overflow
and ordering logic lives in the shared modules. The registry's `finish` boundary
nulls list results that storage cannot hold, leaving valid lists and all scalar
results unchanged. A merge that raises (top-N states with different n) is a rule
failure like any other: it fails the request. These states are plain terms safe to
copy through ETS and distribution; no resources or ownership transfer are involved. HLL registers
have fixed size; arbitrary, min/max and the `_by` forms retain one input of
variable byte size, the `_n` forms up to n of them, and count/avg exact integer
sizes grow logarithmically with accumulated count/sum. State size is not an
absolute byte constant and has no cap of its own; Store's payload checks and memory
target still apply.

One GenServer owns one public ETS set, with {encoded_key, value, expires_at,
version} rows. Ordinary get/gets, add, CAS and native increment run
directly in callers and remote handlers. Deterministic ETF binary keys make CAS
select_replace and conditional expired deletion keyed operations, including for
maps and match-spec atoms. This encoding is ephemeral and local to Store, separate
from Transport's phash2 owner routing. A reserved atom row holds the immutable
descriptor (budget, table generation and baseline). Named stores use ETS
name/descriptor lookup; unnamed PID stores retrieve the table reference from the
owner's process dictionary. A captured table reference cannot address a replacement
generation after restart. Suspending the named housekeeper does not stall callers.

The API follows memcached. Incr uses one update_counter list to change the integer
value and assign a fresh random version through a threshold/reset operation; unlike
memcached's, it creates a missing key. Add creates only if absent. CAS applies only to
an existing row, and answers exists for another token and not_found for no live row.
A CAS token is that version alone, one 59-bit random integer from crypto, so it stays
a small integer. Each write replaces it, which guards against reuse across updates,
eviction/recreation and restart by chance rather than by construction: a stale token,
or one from another store or an earlier table, matches a live row only with
probability 2^-59 per attempt, and would then overwrite the updates since its read
in an advisory counter. Add and CAS set expiry from the owner's positive millisecond TTL; incr
keeps the existing expiry. Reads treat expiry<=now as missing. When a physically
present expired row is reused, conditional deletion plus one retry permits creation
without deleting a concurrent fresh row. Ordinary bucket identities advance and
do not revisit expired keys. A second expired increment returns a definite :expired
error, never an unbounded retry or replay of a successful live increment.

Client accepts only batched operations; Transport's remote endpoint accepts only
owner pipelines.
Store retains the local atomic primitives; Store.batch executes
up to 4,000 operations in order and checks the original deadline before each.
Every operation takes the caller's `now` (owner-local monotonic milliseconds, read
by Transport on the owner at dispatch, one per request); deadlines use the real clock
and are checked after key preparation and before mutations/retries. Housekeeping
reads the real clock.
The 50 ms default remains; Transport bounds waits on its helpers. Errors and status
disclose no keys/values. Restart clears only counters, not Storage or Rules.Server.

Housekeeping bulk-deletes expired rows about every second, then folds resident
rows to measure ETS bytes above fixed empty/descriptor overhead plus serialized
encoded keys/values and retained backing allocations in nested value binaries,
bitstrings and function environments. Encoded keys detach original key slices.
Shared backing and inline data can be counted more than once. Diagnostic stats
perform the same fold, so their results are approximate under concurrent changes.
GUARDIAN_COUNTER_MEMORY_MB still sets positive MiB, default 64; explicit
empty/invalid values refuse startup. This is an asynchronous memory target:
concurrent writes can exceed it between housekeeping turns and during reclamation.
Individual payloads too large to fit are refused before writing.

Over budget, housekeeping samples up to 256 expiries, bulk-deletes buckets through
the sample's median expiry and repeats up to four passes per tick. Tied expiries
can evict more than half, including every live bucket. If still over budget, the
next tagged tick runs immediately; otherwise it waits one second. Stale tags do
nothing and manual sweeps do not add a timer chain. All reclamation stays outside
writes; a completed write can subsequently be evicted without changing its reply.
The budget excludes temporary copies, mailboxes and the rest of the VM. See
[counter-store.md](../changes/counter-store.md) for design and validation.

`Guardian.Counters.Client` is what the counter round loop
(`Guardian.Counters.Execution`) calls with a round's operations (`batch/2`). It routes
each operation and groups the round by owner, sorting owners (the one place that orders
them), and puts the responses back in order. It relies on
internal `Guardian.Counters.Transport`, which owns routing, owner pipelines and bounded guard/worker dispatch (`dispatch/2`). Internal
Client takes one connected-member snapshot per event, without Storage readiness RPCs. Its
typed `Guardian.Counters.Context` carries the call timeout, members and store server.
`Guardian.Rules.Event` carries it under counters, beside the event's
`Guardian.Counters.Arrival` (private Unix/monotonic arrival coordinates); Runtime
passes both, with the ops, to Execution, whose code names no Rules module.
Transport calls Store directly in production; test builds select a libtest adapter
(`Guardian.Test.Counters.Backend`) at compile time for transport probes. No
backend tuple handling enters the production path. Transport chooses the highest rendezvous score
`{:erlang.phash2({{identity, group}, member_name}, 4_294_967_296), member_name}`,
where member_name is the node's string name and breaks hash ties
(`Guardian.Rendezvous`, shared with GROUP BY routing). phash2 accepts
any term and distinguishes integers from floats. Signed zeros share an owner but
remain distinct stored counters through Store's ETF keys. All buckets share one owner.
Each dependency level expands its counter statements into bucket key machines;
`Guardian.Counters.Execution.run_counters/3` flattens them, runs them together in
batched rounds (`run_state_machines/2`) and restores the per-counter lists
(`Guardian.Lists`). Each round sends its pending operations through
one `Counters.Client.batch/2` call, which runs them on their owners, then feeds
responses back in order. `Guardian.Counters.KeyMachines` supplies read, native incr,
and gets/merge/add-or-cas callbacks. A statement's buckets combine once, in an
order that is not promised, so min/max ties and float results may vary with it;
any failed bucket defaults its whole statement. LOOKUP ancestors and LOOKUP levels
drain before any TRACK level. Scalar work finishes before a level dispatches, and
UNSETs remain last.

Each round groups operations by owner into one Store.batch pipeline per owner, in
input order; owners run concurrently, each within the call timeout. Anchored bucket
expiries become decreasing TTLs when each pipeline dispatches.
Remote operations call Store directly
on that owner, preserving terms and opaque CAS tokens, never re-routing or failing
over to another owner. The RPC entry point is
`Guardian.Counters.Transport.remote_operation/3`, with the same batch terms and
remaining-duration arguments. The former Cluster module is removed; multi-node
rolling deploys across this split are unsupported. Mixed-version calls fail as
unavailable and use fail-open defaults until every node runs
the same build. Booting peers without the endpoint also fail open.

Runner calls `new_event/1` as each event's rules start. Each call to an owner waits at
most 50 ms, and that is the only counter bound: a slow or stalled owner costs each
event that needs it about 50 ms per dependency level (a failed bucket finishes its
machine, so no further rounds follow). An owner answering just under 50 ms keeps
machines alive through later rounds, up to six per machine, so about 300 ms a level.
Nothing bounds a row or a request. Across a large request this adds up: with a
stalled, connected peer, about 50 ms times levels times rows, until the VM declares
the peer down. One machine has no such wait, since its owner is local and Store is
direct ETS.

A local guard monitors the caller and links a worker that may block in distribution
flow control. Both local and remote calls use the same bounded path. Deadline or
caller death kills the worker; caller cleanup revokes the reply alias, consumes the
guard's DOWN and flushes already delivered replies. Local requests retain the
original deadline; remote endpoints translate remaining milliseconds to their own
monotonic clock. Transit before endpoint receipt and already dispatched mutations
can outlive the wait; uncertain increments are never replayed.

Membership changes, divergent membership views, restarts, eviction and uncertain
late writes can lose or split counts. Availability takes precedence over precision;
there is no replication, migration or partition recovery protocol.

`system_stats.counters_available` reports whether the counter supervisor and Store are
registered. This samples presence without waiting for any process; it
is not a responsiveness probe. It becomes false during subtree downtime or a child
restart and true after recovery. `/health` continues to depend only on Guardian.Storage.

## 4. Storage engine

`lib/guardian/storage/AGENTS.md` is the authoritative description of the segment lifecycle
rules. This section explains the structure and the reasons.

`Guardian.Storage` is the subsystem's only public module (besides the data modules `Column`,
`Column.Metadata`, `Value` and `Flattening`). Code outside `lib/guardian/storage` names segments
by ID and never holds a segment's PID, so Storage can change how segments are held
without touching query code.

### 4.1 Data model: tables, segments, columns

1. A table is a set of segments with the same table name. It has no other existence:
   it appears with its first segment and disappears with its last.
2. A segment is a batch of up to 16,384 rows held as one column per flattened key.
   Each segment is an Erlang process (`Guardian.Storage.Segment`), identified by a segment ID:
   32 hex characters encoding the creation time in nanoseconds plus 8 random bytes
   (`Guardian.SegmentID`). IDs sort by creation time and are unique across machines. One
   ID names one process for the segment's whole life.
3. A column holds any mix of null, boolean, 64-bit integer, float, string, and list
   values (lists of scalars, or of lists of scalars). While a segment is writable a
   column is a mutable NIF resource; once frozen it is a packed binary. Packed columns
   are ordinary binaries, so they can be shared between processes and sent between
   nodes without conversion.
4. Each column reports its metadata as a list of 8-tuples of counts (total, null,
   false, true, int, float, string, list), one per layer: the first describes the
   column's values, and a column holding lists has a further tuple for the values
   inside those lists. These counts are the whole type system: schemas are maps from
   column name to such lists, and merging schemas adds them element by element. The
   virtual `schema` table reports the first layer.
5. Nested objects become dotted column names, and lists of objects add one dot per list
   level (`users..name`), spec section 6.3. Flattening at ingest means the query engine
   and the column NIF never see maps.

Why columnar: queries are mostly scans with filters and aggregates over a few columns
of many rows. Evaluating an expression over a whole column at once in C is far cheaper
than interpreting it per row, and a scan reads only the columns it names. Why so many
small segments rather than one file per table: segments are the unit of persistence,
of parallelism, and of retention, and a fixed row cap keeps every operation on one
segment bounded.

### 4.2 Segment lifecycle

A segment is one process from creation to expiry or deletion, under SegmentSupervisor:

1. Created: MutableSegments starts it with its ID and table, registers it in
   ReadableSegments, then in its own table, so no row reaches a segment that queries
   can't see. Both registries monitor it.
2. Writable: appends go to it (section 3.2).
3. Frozen: when it fills (16,384 rows or 64 MiB) or reaches its maximum age, it stops
   accepting rows and registers its final count and schema with Schema. MutableSegments
   then deregisters it and tells it to persist.
4. Persisted: in one message the segment packs its columns, writes its file, maps it
   back, swaps the mapped columns in, and hibernates, a full garbage collection that
   releases the in-memory copy. Reads and appends queued behind it wait for the whole
   step (measured at about 15 ms to pack and 9 to 20 ms to write with fsync for a 64 MiB
   segment on the development Mac). A failed write, or a file that won't map, crashes
   it.
5. It serves from the mapping until ReadableSegments stops it for expiry or deletion and
   deletes its file.

Why one process: the ID never moves, so a read resolves it once, in one registry, and
needs no retry; there is no handoff to order and no second copy to cache. The swap is
invisible to queries: the mapped columns are byte for byte the packed ones served
before, and the count is fixed from freezing.

Known limit of the lifecycle: a segment that crashes is not restarted. A writable or
frozen one loses its unwritten rows; a persisted one's rows are missing from queries
until the next restart loads its file (spec section 12).

### 4.3 Persistence and the file format

A persisted segment is one file, `{data_dir}/segments/{table}.{segment_id}.seg`:

```text
primary header   9 x 64-bit big-endian integers: row count, then the byte size of
                 each of the 8 secondary-header columns
secondary header 8 packed columns, one entry per stored column:
                 keys, null/false/true/int/float/string counts, byte sizes
column data      each stored column's packed binary, in key order
```

`Guardian.Storage.SegmentFile` encodes and decodes this layout and owns the filename rules;
`test/guardian/storage/segment_file_golden_test.exs` pins it byte for byte.

`Guardian.Storage.BlobStore.write/2` writes the file through the shared leaf
`Guardian.AtomicFile.write/2` (also used by the local rule folder, section 3.4):
under a unique temporary name (`{final}.{n}.tmp`), fsynced, then renamed into place,
so a reader never sees a partly written file under the final name, after a VM crash
or a host crash.

Why this format: it is the packed columns themselves plus enough header to find them,
so loading is a map and a header parse, with no decoding of column data.

Limits:

1. The file is fsynced before the rename, but the directory is not (Erlang cannot
   fsync a directory, and a NIF for it was judged not worth its cost). A host
   crash or power loss soon after a write can lose the rename, leaving the segment
   missing rather than torn.
2. No magic number, version, or checksum. A file is trusted to be what its name says.
3. An unreadable file (truncated, empty, with a bad header, or not mappable) is
   skipped, not loaded: the rest of the data stays available (section 4.4). Corrupt
   column data that does parse aborts the VM inside the column NIF. A persisted
   segment that raises while answering a query stays dead, and the next restart
   loads its file again (section 2.1).
4. A segment that cannot be written (full disk, rejected filename) crashes, losing its
   rows, acknowledged ones included; a freshly written file that won't map crashes it
   too, and its rows come back at the next restart if the file loads then. Each is the
   segment's own crash, and a failed write at shutdown loses only that segment: the
   others are unaffected. A transient full disk now costs each segment that fills
   meanwhile its rows; the old persister kept them in memory and retried.
5. There is no limit on concurrent writes: segments that fill at once, and every
   writable segment at shutdown, write at once, each holding its native and packed
   columns until its write is done, and each opening a file descriptor.
6. Temporary files left by a crash mid-write are never cleaned up; their names do not
   parse as segments, so they are ignored without a warning.

Changing the format or filename scheme needs an explicit migration plan
(`lib/guardian/storage/AGENTS.md`). Files in the older `{user_id}.{table}.{segment_id}.seg`
format are ignored with one startup warning and never deleted.

### 4.4 Loading and mmap

At boot, ReadableSegments lists the segment directory and starts one segment process per
file, each holding the file mapped with `Guardian.Storage.Mmap`. Columns are sub-binaries of
the mapping, so they occupy page cache, not VM heap, and the kernel pages them in as
queries touch them. After that, the only file mapped is the one a segment has just
written itself (section 4.2), so restoring or removing a file on the volume takes effect at
the next restart (spec section 9 item 6). The boot load logs "Storage: loading N
segment files" before it starts, at info.

A file that cannot be loaded (section 4.3, limit 3) is skipped. The segment process
validates the file in its `init` (header, column bounds, and each column's metadata),
stopping with `{:shutdown, reason}`, a reason that names only the failure's kind, so
neither ReadableSegments nor a crash report sees the file's bytes, and SegmentSupervisor
logs nothing for it. ReadableSegments logs one
error line (filename, size, reason), leaves the file in place, and remembers nothing:
the next restart tries it again, so a good copy restored by an operator (written under
another name, then renamed into place, never copied over the file) loads then.
SegmentExpiration deletes skipped files on the same 15-day schedule as loaded ones.
`Guardian.Storage.delete_table/1` and `delete_segment/1` (no interface calls them) do not see
a file that isn't loaded: a skipped one, or a crashed segment's. Its rows come back at
the next restart, until expiry deletes it.

Why mmap: a machine's stored data can be larger than its memory (the repository's
Fly guide pairs a 10 GB volume with a 1 GB machine). Mapping lets every segment be registered and queryable
without reading it, and lets the kernel evict cold columns.

Cost: loading still starts a process per file and computes its schema, so boot time
grows with the number of segments; on Fly with several machines, a deploy waits up to
its wait timeout (15 minutes in the guide's Scaling section) for it.

### 4.5 Schema inference

`Guardian.Storage.Schema` keeps, per table, the summed column counts, row count, and segment
count of all frozen segments: each registers its final counts (every column padded to
the row count, as its file holds it) when it freezes, and a loaded one in its `init`.
Schema never calls a segment. It monitors each and subtracts its counts when the process
stops, which is why deletion and expiry must stop the process, and a table is forgotten
with its last frozen segment. `Guardian.Storage.schema/1` adds the counts of the table's
writable segments on top (skipping one deleted or stopped while it reads; one that does
not answer within 5 s fails the lookup rather than dropping its columns), and
`Guardian.Storage.table_names/0` likewise lists tables with frozen or writable segments.
There is no persistent catalog. Both list the writable segments before reading Schema,
and a segment registers with Schema before it leaves MutableSegments, so a segment
freezing during a lookup is counted twice rather than missed: normally for a moment,
but until its next append if the appender that filled it died before rotating it. A writable
segment's own counts stop at the last row that had each key, so its counts change
slightly when it freezes. Across machines, `Guardian.Cluster.Metadata`
adds every node's schemas together (section 7).

### 4.6 Retention

`Guardian.Storage.SegmentExpiration` runs at boot and every 10 minutes. It lists the segment directory
and deletes every segment file whose ID timestamp is more than 15 days old, loaded or
not: the file is removed and any segment process serving it stopped. A file being
written has a temporary name, which it ignores. A loaded segment whose file was removed
by hand is not on that list, so it keeps serving past retention until the next restart. Age comes from the segment ID, that is from when the segment
was created, not from event timestamps. Expiry logs nothing. Retention is global and the 15 days is a
constant in code. There is no other deletion path through the product; operators can
call `Guardian.Storage.delete_table/1` and `Guardian.Storage.delete_segment/1` from the remote console.

### 4.7 Memory

Memory on a machine is roughly:

1. Writable segments: one per active table, up to the 64 MiB packed budget each, and
   mutable columns can hold about twice their packed size.
2. Segments being persisted: native and packed columns at once, for the moment of the
   write; the garbage collection after the swap releases both.
3. Persisted segments: page cache for the mapped files, which the kernel can evict, plus
   a small process per file.
4. Queries: rows in flight, GROUP BY state, sort buffers, and results, bounded only
   partly (section 5.7).
5. Counter storage: resident ephemeral rows with an asynchronously enforced budget
   (temporary overshoot possible), plus mailbox/temporary copies outside it (section 3.5).

Nothing bounds the number of active tables or keys per segment, so memory is the effective limit. An
out-of-memory kill skips the graceful shutdown and loses every unpersisted event on
the machine.

## 5. Query engine

```text
SQL text
  -> Guardian.AST.Parser (tokenizer, recursive descent)          lib/guardian/ast
  -> Guardian.Query.Resolver (SHOW/DESC, LET, columns, SELECT *)  SELECT * uses Guardian.Cluster.Metadata
  -> Guardian.Query.Planner (list of plan steps)
  -> Guardian.Query.run: Guardian.Query.DistributedStream over every node, Guardian.Query.Evaluation per segment
  -> rows (lists of values), with the labels Guardian.Query.Resolver.resolve/1 gave
```

### 5.1 Parsing

`Guardian.AST.Tokenizer` and `Guardian.AST.Parser` are hand-written: a tokenizer and a recursive-descent
parser producing structs, one module per node type under `lib/guardian/ast/node/`. Each node
module implements the `Guardian.AST.Node` behaviour: it can print itself back as source
(`to_source/1`) and be traversed (`traverse/4`, through `Guardian.AST.Node.traverse_fields/5`
for nodes with children); column
labels are the source text of each select expression, which is why round-trip printing
matters (a label from `INTERVAL n WEEK` that cannot be re-parsed is one gap). Function and aggregate names are
checked against their registries during parsing, so an unknown function is a parse
error. Errors carry "Expected X, got Y" messages. See `lib/guardian/ast/AGENTS.md`.

Why hand-written: the language is small, error messages matter to agents that read
them, and the same structs serve parsing, printing, and evaluation.

### 5.2 Resolution

`Guardian.Query.Resolver.resolve/1` turns source text into executable SELECT statements:

1. `SHOW TABLES` and `DESC t` become SELECTs on the virtual `schema` table.
2. `LET name = expr;` substitutions are applied to the statements after them.
3. `SELECT *` expands to the table's columns across all machines. Column names are
   not otherwise touched: evaluation matches them exactly as written.

It returns each statement paired with its column labels, taken from the statement
before LET substitution: an alias where one is given, else the expression as
written. Only `SELECT *` needs schemas, and only the tables it reads are looked up
(`Guardian.Cluster.Metadata`); that lookup is the one step before execution that talks
to other machines (section 7). Other statements resolve without leaving the node.

### 5.3 Planning

`Guardian.Query.Planner.query_plan/1` rewrites a SELECT into an ordered list of steps by peeling
clauses off from the outside in (`Guardian.Query.Executor` runs them):

1. `{:from, table, conditions}`: list segments on every node, skipping those whose
   ranges rule out the WHERE (below), or `{:from, nil}`, a one-row column snapshot
   for SELECT without FROM. The virtual schema table is one column snapshot, with no
   conditions and its WHERE left as written.
2. `{:select_where, exprs, where}` or `{:select, exprs}` and `{:where, expr}`:
   evaluate expressions per segment, filtering by the WHERE column.
3. `{:group_by, keys, aggregates}`: aggregate. A select list that mixes aggregates
   with other expressions, and HAVING, are planned as a first aggregation, then
   `{:reassemble_segments, ...}` packing its output into column snapshots, then a
   second SELECT over those. An aggregate without GROUP BY groups by a constant and
   adds a `{:default, row}` step, so an empty table still returns one row.
4. `{:limit, n}`, or with ORDER BY the combined `{:order_by_limit, directions, n}`.
   A statement without LIMIT is planned with `LIMIT 10000`
   (`Guardian.Query.Limits.max_result_rows/0`), at the top only, so every top-level
   plan ends in one of these and HAVING's inner statements aren't limited. ORDER BY's expressions
   are selected ahead of the statement's own, so these steps carry only each key's
   direction (`:asc` or `:desc`) and the integer limit.

There is no cost model and no index. The one way a plan reads less than the whole
table is segment pruning (`Guardian.Query.Pruning`): each AND-ed conjunct of a stored
table's WHERE that compares a column with a constant (`<`, `<=`, `>`, `>=` either way
round, or BETWEEN) becomes a condition carried by the FROM step. Before reading a
segment, the worker asks the segment its range of each named column
(`Guardian.Storage.segment_range/2`, through `Guardian.Query.Evaluation.may_match?/2`)
and skips it when some condition can hold for none of its rows. A comparison is true
only for two numbers or two strings, so a number bound is checked against the
segment's number range and a string bound against its string range; a column the
segment lacks has neither and rules it out. Only persisted segments know their range;
a writable or not-yet-written segment answers `:unknown` and is always read. A
persisted segment computes a column's range (two NIF scans of that column,
`Column.min_max_number/1` and `min_max_string/1`) the first time it is asked and keeps
it in its state for its life; its string bounds are sub-binaries of the mapped
column, so a long value is not copied. A column the segment lacks is answered without
being remembered, so queries naming arbitrary columns don't grow its state. Nothing
is stored in the file, and nothing is computed at load. Each node skips its own segments, in the FROM worker that would read them.

A condition's constant is any expression without a column, an aggregate, `random()`
or `generate_uuid()`, so `date_sub(now(), INTERVAL 1 HOUR)` qualifies. The planner
evaluates it once and puts the value in the WHERE in its place, so rows are filtered
with exactly the bound segments were skipped with: `now()` read per row would move
past it during the query. That is the only constant folding on the query path (the
test helper `Guardian.Test.ConstantFolding` folds more, to cross-check evaluation);
other constants are evaluated per segment as constant columns, which is cheap. A
bound that evaluates to something other than a number or string (null, a boolean, a
list) is left as written and gives no condition.

### 5.4 Distributed execution

`Guardian.Query.run/1` executes the plan (through `Guardian.Query.Executor`) with `Guardian.Query.DistributedStream`
(`lib/guardian/query/distributed_stream.ex`, vendored from the `distributed_stream` 0.1.4 Hex
package). Its moduledoc is the contract (API, failure
model, exit reasons) and `lib/guardian/query/distributed_stream/AGENTS.md` holds the protocol's
editing rules.
DistributedStream builds a pipeline of stages; each stage is a set of worker processes
spread over nodes by a fan-out function, and a router process per stage on the
coordinating node spawns workers on demand and tracks when they finish. Workers send
rows downstream in chunks: a chunk is sent once it reaches about 1,000 serialized bytes
(a single row can exceed that), with a ready-for-input handshake, so a slow consumer
holds back producers.

How Guardian's plan maps onto stages:

1. FROM fans out one worker per connected node. That worker lists the node's own
   segments for the table, skips those the WHERE's conditions rule out (5.3), and, in
   the same stage, evaluates the SELECT and WHERE
   expressions against each segment in turn. Data never leaves the node it is stored
   on; only result rows travel. Each node scans with a single worker per query.
2. GROUP BY repartitions: each row is sent to one of the cluster's aggregation
   partitions (up to two per node), chosen by rendezvous hashing on the group key
   (`Guardian.Rendezvous`, highest 32-bit phash2 score, ties broken by partition), so all
   rows of one group meet in one process. Each partition
   aggregates into an ETS table with the aggregation's `start`, `merge`, and `finish`
   functions (`lib/guardian/aggregation/AGENTS.md`; merge must be associative because partial
   results combine across segments and nodes).
3. ORDER BY ... LIMIT n (n is 10,000 when the query names none) sorts and truncates
   to n on each worker, then merges on the coordinator as the rows arrive, holding
   about n rows plus one chunk. For an input that isn't a FROM scan or a GROUP BY
   (no FROM, the `schema` table, HAVING's second half) that is one extra fan-out.
   LIMIT without ORDER BY stops the stream after n rows: the first n to arrive.
4. Results are gathered on the coordinator and returned as a list.

Process structure and failure handling:

1. `Guardian.Query.run/1` runs the query in its own process, which traps exits and is the
   pipeline's consumer. It links one router per stage and a final router (which
   names the consumer as the last stage's receiver). Routers trap exits and start
   their workers with `Node.spawn_link/2`, so every worker's exit reason reaches its
   router; the first router also starts the initial worker (the process that reads
   the first stage's input). A linked watcher monitors the caller and the query
   process: the caller's death ends the query, and the watcher exits with the query
   process.
2. Any abnormal exit (a worker that crashes, a lost node's `:noconnection`) makes its
   router exit with that reason; the consumer then stops the rest of the pipeline and
   the query raises a `Guardian.Query.Error`. Exit signals interrupt even a worker blocked in a
   call, so nothing is left running. A worker reports to its router that it finished
   before exiting, so one that ends normally without finishing fails the query too.
3. Edges carry their own checks, because a connection between two worker nodes can
   drop and reconnect without breaking any link (all links run through the
   coordinator). A sender asks the stage's router for its receiver and blocks on the
   reply, so the router records every edge; once the upstream stage is done, the
   router tells each worker exactly which senders to wait for. Each sender ends each
   edge with a marker carrying its chunk count, and both ends monitor each other (the
   first chunk on an edge is acknowledged before the sender goes on, so the receiver
   is already monitoring it if it dies). A missing chunk, a missing marker, or a peer
   that went down while still needed fails the query. Every protocol message carries
   its pipeline's reference, so pipelines that share a process (nested pipelines) never
   mix their messages.
4. No stage wait, and no segment read from a query (5.7), has a timeout: a slow stage
   or segment is waited for, up to the query time limit. An early LIMIT stops the
   pipeline with `{:shutdown, :halted}` exit signals before the rows are returned.
   Stages must read all their input: a worker whose input stream did not reach its
   end fails the query with `worker_finished_early`.
5. Expression evaluation in workers runs under `Guardian.Query.WorkerErrors.guard/2`, which
   reports the first exception to a collector, skips the worker's remaining work, and
   raises it once the stream ends. Workers then never crash on expression errors, so
   no crash report carries row values into the log. GROUP BY's aggregate steps (start,
   merge, finish) are guarded per element the same way. A report waits for the
   collector's acknowledgement with no timeout, and a collector that is gone when the
   query asks for its first error fails the query, so a lost report is never success.
   HAVING's reassembly is not guarded; a crash there fails the query and is logged.
6. GROUP BY's partitions and ORDER BY ... LIMIT's workers go only to the nodes in
   `Guardian.Cluster.connected_nodes/0` (DistributedStream's `partitions/1`), so a peer
   that is still starting or has begun to stop gets no work it would take down with it.
   Among those, a node that times out or fails the partition lookup (a 5-second
   multicall) gets no partitions; its rows hash to the others' partitions, so nothing
   is lost.
7. The query process and every worker, including the initial worker, put this node's
   heap limit on themselves as they start (`Guardian.Query.Limits.limit_heap/0`, section 5.7);
   routers do not. A process the limit kills exits `:killed`, which fails the query
   like any other abnormal exit, with a message that hedges about the cause.

Why DistributedStream: it gives a lazy, backpressured, multi-node pipeline with little
code, and it keeps computation next to the data. The published `distributed_stream`
package's failure model (unlinked workers, timeouts read as completion) silently
truncated results; Guardian's vendored copy replaces it and has diverged from it.

### 5.5 Evaluation

`Guardian.Query.Evaluation` evaluates an AST expression against a context: a segment snapshot,
an event map, or nothing (constants). For a segment it produces a whole column (or a
constant with a row count, `Guardian.Query.ColumnOrConstant`), so `a + b` is one NIF call over
two columns. A snapshot names a segment by ID with a row count fixed when the query
listed it; the worker looks the segment up locally, so rows appended after that are not
seen. Query temporaries (the one row of a SELECT without FROM, the `schema` table, and
reassembled GROUP BY output) are snapshots that hold their columns instead: a map from
key to packed binary, with no process behind it, freed when the last stage drops it.

1. Operators are AST node modules that carry their own evaluation
   (`lib/guardian/ast/node/operators/`).
2. Scalar functions are modules registered by name and arity in `Guardian.Query.Function`; each
   has a scalar `eval/N`, which `Guardian.AST.Node.FunctionCall` maps over the argument columns,
   and only the few that need more (short circuits, literal compilation, NIF paths)
   define their own columnar `eval2/2`. Most return null on wrong-type input instead
   of failing (`lib/guardian/query/function/AGENTS.md`).
3. Aggregates are registered in `Guardian.Aggregation` and planned, not evaluated as functions.
4. Regular expressions compile once per evaluation (per segment), not per row, when
   the pattern is a literal (section 5.6).
5. Column metadata enables short cuts: an all-true or all-false WHERE column skips
   filtering, and `if` and `coalesce` skip branches that cannot be taken.

`Guardian.Query.NativeDispatch.evaluate/3,4` owns scalar/native selection for
arithmetic, boolean operations, `to_boolean` and `to_string`. Callers identify the
operation and supply its scalar callback. Constants use scalar evaluation; native
arithmetic over columns falls back to scalar evaluation for timestamp/seconds
metadata, and native string conversion applies only to strings/nulls. AND/OR keep
lazy right-operand evaluation in their nodes. The policy is its own module on top of
`Guardian.Query.ColumnOrConstant`, which keeps only operand representation and
mapping. NativeDispatch keeps its native helpers private and depends on neither
the AST operator nor the scalar function modules.

`Guardian.Timestamp` layers raw date/time reading, canonical field reading and
strict calendar parsing, and owns bounded epoch arithmetic for date addition and
subtraction; each caller keeps its own acceptance rules and null results.

### 5.6 Regular expressions

`Guardian.Query.Regex` is the one place query patterns are compiled and run, on Erlang's `:re`
(PCRE2): the parser validates `RLIKE` and `replace` patterns with it, and evaluation
compiles them again, once per evaluation. Compiled patterns are never put in the AST,
which travels between nodes. (`Guardian.Query.URL` runs `URI.parse/1`'s own fixed
patterns directly, without UTF-8 mode, to find a URL's port; no user pattern goes there.)
Patterns compile in UTF-8 mode without `ucp`, so values
match by character while `\w`, `\d` and `\b` stay ASCII by default (inline `(*UCP)`
changes that). A value that is not valid UTF-8 makes `:re.run` raise; only that call
is rescued, and the value gives null. Every run passes `match_limit` (1,000,000, per
start position) and `match_limit_recursion` (10,000, a depth limit under PCRE2), and
hitting either gives null for that value (`RLIKE`, `NOT RLIKE` and `replace` alike). A pattern may have at most 32 capturing groups:
PCRE2's backtracking frames live in native memory, outside the heap limit, and grow
with the group count, so the cap and the depth limit together bound a run's memory
(security.md 5.2 item 1). `:re` yields to the scheduler during long matches, and the
30-second query limit bounds total CPU.

`replace` takes the offsets of every non-overlapping match (`:global`, with PCRE's
empty-match rules), gives null for a match that starts or ends inside a UTF-8
character (only `\C` can do that), and then appends the untouched slices and the
literal replacement to one binary, stopping once it reaches the 64 KiB string cap
(`Guardian.Query.Text`).
`:re` builds the whole offset list on the calling process's heap, about two matches
per character at worst. A value up to 16 KiB is replaced in the calling process (at
most about 33,000 matches, measured at 10 to 20 MB of process memory). A larger value
is replaced in a helper process spawned with its own `max_heap_size`, the query heap
limit, so the offsets are bounded.
A helper killed by its cap, or dying any other way, gives null for that value;
anything the helper raises is raised again in the caller. Measured with `x*`,
256 MiB allows about 600,000 matches on one value and 64 MiB about 200,000. The
helper is monitored, not linked, since a link would carry its heap kill to the
caller; its first act is to start a watcher that kills it when the caller dies (a
query stopped at its time limit), so no helper outlives its query. The helper's heap
is on top of its caller's, so a worker's peak can roughly double during a replace.

Streaming the matches instead (one `:re.run` per match, from an offset) keeps no list
but is quadratic: PCRE checks the subject's UTF-8 from the offset to the end on every
call, and `:re` cannot skip the check (40 KB of empty matches took a second).

Guardian used Hyperscan until the hyperscan 0.1.5 NIF's `replace` was found to abort
the VM whenever a pattern's matches grew or overlapped, as `[0-9]+` on "123" does (it
asserted on Hyperscan reporting every match end). `:re` is about 3 to 10 times slower
for `RLIKE`: roughly 2.5 to 10 µs a row for an 89-byte string, against under 1.2 µs.

### 5.7 Query limits

A query returns at most 10,000 rows (`Guardian.Query.Limits.max_result_rows/0`): the
parser refuses a larger `LIMIT`, and the planner gives a statement without one `LIMIT
10000` (5.3). Nothing is counted while the query runs, and nothing counts result bytes:
a result of large values is bounded only by the heap limit below, which doesn't count
shared binaries, so 10,000 rows of large strings are held whole, copied into the MCP
handler and encoded as JSON (several times the response's size at the peak). Strings
that functions build are cut to 64 KiB (`Guardian.Query.Text`), never refused. A query
may run for 30 seconds: `Guardian.Query.run/1` then kills its process, whose links stop
every router and worker on every machine, and raises. Exceeding the time limit raises
`Guardian.Query.Error`, which the MCP `query` tool reports with its message.

Each process a query runs in also carries a heap limit: `Guardian.Query.Limits.limit_heap/0`
sets `max_heap_size` (`kill: true`, `error_logger: false`,
`include_shared_binaries: false`) to a fixed 256 MiB on the query process and on
every DistributedStream worker, on whichever node it runs; routers are not limited.
The test environment sets it to 16 MiB once, in `config/config.exs`, through the
`query_max_heap_mb` application environment value (each node reads its own; a peer
VM loads no Mix config, so it has 256), and no test changes it. A
`:killed` exit from a pipeline or the query process becomes the `Guardian.Query.Error` "a query
process was killed; it may have exceeded its 256 MiB heap limit; narrow the query with
WHERE, LIMIT or fewer groups" (`Guardian.Query.Failure`). The reason
cannot prove a heap kill, so the message hedges. Shared binaries are left out because
a worker holds references to whole mapped segment files, which would otherwise count
again in every process. In a rolling deploy from a release without the limit, queries
can fail until every node runs the new one, since workers call
`Guardian.Query.Limits.limit_heap/0` on whichever node they start (section 7).

Queries read segments by ID through `Guardian.Storage.segment_row_count/1` and
`Guardian.Storage.get_column/2`, which resolve the ID on every call and use Segment's monitored
readers with no timeout: a slow segment is waited for, and one that is deleted,
expires, crashes, or sits on a node that disconnects fails the query at once with
"segment `id` became unavailable during the query". An ID names one process for the
segment's whole life, so there is no retry (section 4.2). Storage's own callers use the
same readers with a 5 s timeout. `append` keeps its own timeout.

These catch accidents, not abuse. The time limit bounds how long a query runs, not how
much memory it takes first. The heap limit bounds each process's own heap, not the
query: GROUP BY state lives in ETS, column data in NIF native memory, shared binaries
are not counted, the check runs at garbage collection so a process can overshoot, and
a query's many processes can each reach the limit. There is no limit on concurrent
queries; a GROUP BY over millions of keys or many concurrent heavy queries can exhaust
memory on every machine at once (security.md section 5.2).

## 6. Interfaces

Authentication, CORS, and what each surface reveals without a key are in
[security.md section 4](security.md#4-b2-api-keys). Product behavior is spec section 4.

### 6.1 HTTP server and routing

Bandit serves HTTP on `GUARDIAN_PORT` (default 8080, in development too; an OS-chosen
port in tests). `Guardian.Web.MainRouter` answers `GET /health`, forwards `/api/json` and `/mcp`,
and answers 404 otherwise. Guardian speaks plain HTTP; TLS is the job of whatever sits
in front of it (on Fly, Fly's edge).

### 6.2 JSON API

`Guardian.Web.JsonApi` is a Plug router for ingestion only; queries and rules are MCP
only (6.3). Plug order is the important part: CORS (which answers preflights), then
the key check (`Guardian.Web.Auth.check_conn/2`, which notes where the key came from
and which key it was), then body parsing (JSON only, 8 MB limit), then routing, then
`Guardian.Web.Logger`, then the handler. Checking the key before reading the body
means an anonymous client cannot make the server parse anything. The key check asks
for `:ingest` access only for `POST /send_events` and `:full` for every other path
and method, so the insert-only ingest key gets 403 anywhere else; a route added later
is full-access unless it opts in.

1. `/send_events`, the only route, calls `Guardian.Web.Ingest.send_events/1`, shared
   with MCP, so both interfaces validate requests and shape results identically. Any
   other path is 404 with a full-access key (the former `/query` included). The JSON
   router's `Plug.ErrorHandler` gives failures their response bodies and reraises:
   body and query-string failures keep their 400, 413 or 415, and anything else is a
   bare 500. Bandit then logs a 5xx with the full exception and closes the connection
   (on HTTP/2, just the stream); Bandit's own transport errors pass through untouched.
2. `Guardian.Web.Logger` writes a `web_requests` row before the handler and a `web_responses`
   row before the response is sent, for authenticated requests only. Both carry
   `auth_key`, `ingest` or `admin`, from the key check, never the key.

### 6.3 MCP

The MCP endpoint uses the Anubis library, pinned at 2.2.0 (reasons in
[dependency pins](#104-dependency-pins)), over Streamable HTTP, offering only protocol
version 2025-03-26. Each session is its own process, and each request runs in its own
task (Anubis's per-session scheduler), so sessions never wait for each other; requests
within one session run one at a time. `Guardian.Web.MCP.Router` runs these plugs before
handing the request to Anubis's transport:

1. The key check (`Guardian.Web.Auth.check_conn/2` with `:full`), on every request,
   so an MCP session carries no authority of its own and the insert-only ingest key
   gets 403. The key is read only from the `x-api-key` header, and the header is
   dropped once checked, so Anubis never holds or logs it.
2. A 404 with JSON-RPC code -32001 for an unknown or expired `mcp-session-id` (Anubis's
   own 404 has a different body).
3. A 405 for `GET`, so Guardian never opens a server-push stream and every result
   comes back in its POST response.
4. For `POST`, reading the body (8 MB limit, else 413) and decoding it as one JSON
   object that is a valid JSON-RPC message, else 400 with a JSON-RPC error (`-32700`
   for undecodable JSON, `-32600` otherwise), logged nowhere. The decoded map goes to
   Anubis as `body_params`, which makes Anubis skip its own decoding (it reads without
   a size limit).
5. The same 404 for any POST other than initialize or `server/discover` that names no
   session. A session-less `server/discover`, the probe newer clients send before
   `initialize`, gets 200 with JSON-RPC error -32601, so the client falls back to
   `initialize`.
6. Dropping the `MCP-Protocol-Version` header, which Anubis would otherwise check
   against the one version Guardian serves.
7. Replacing an Accept header that allows `application/json` with just that, so Anubis
   answers inline JSON rather than an SSE-framed body.

Steps 2 and 4 to 7 keep the wire what Anubis 0.16 produced and depend on Anubis
behavior (`lib/guardian/web/mcp/AGENTS.md`); recheck them on any upgrade.

When a call outlasts Anubis's call timeout or its session exits mid-call,
Anubis logs the call's exit reason at error (`session_call_failed`), which holds the
message and the request's headers, minus the key. Guardian does not rewrite it.

`Guardian.Web.MCP.Server` defines the `query`, `send_events` and rule tools and the
`guardian://query-language` resource, which serves `lib/guardian/web/mcp/query_language.md`. A
test fails if a registered function or aggregate is missing from that file.
It registers them on the session's frame before every request (`init/2` runs only on
`notifications/initialized`), strips the `$schema` key Anubis adds to tool schemas, and
dispatches `send_events` itself so mixed batches reach Engine unchanged. `write_rule`
and `delete_rule` are the one place a busy rule write lock is retried: after 0.5, 1
and 1.5 s, then the tool error says something else is editing the rules.

For a session whose client declared the MCP Apps extension
(`io.modelcontextprotocol/ui` with `text/html;profile=mcp-app`), the server also
registers the `ui://guardian/query-results` resource, adds `_meta.ui.resourceUri` to
the `query` tool and `_meta.ui.visibility: ["model"]` to every tool, and each query result gets `_meta["guardian/html"]`, a table
`Guardian.Web.MCP.ResultsView` renders on the server (at most 300 rows and 100 KiB of
row markup). The resource is a static page whose one inline script, allowed by hash
in its own CSP, swaps that HTML in when the host passes it the result
([security section 4.7](security.md#47-the-query-results-view)). Other sessions see
none of it.

A slow query holds up only later requests in its own session, for up to the 30-second
query time limit (5.7) plus, for a `SELECT *`, the schema lookup that resolves the
query before it (up to 60 seconds per table when a machine reports ready and then
stops answering). The router gives Anubis a 60-second call timeout, above the query's
limit plus an ordinary resolution, so a query that runs out its time answers with its
own error; Anubis's timeout, reached by a request queued behind another or a slow
lookup, abandons the caller's wait without stopping the request. A client that
cancels the request (`notifications/cancelled`) or deletes its session stops it: Anubis kills the request's
task, and `Guardian.Query` kills a query whose caller dies. `send_events` runs in a
`Guardian.Detached` worker, so its batch always completes, and rule writes complete
inside `Guardian.Rules.Server`. Parse-error and query recording stay asynchronous, so a
stalled Storage write never holds up a call.

### 6.4 Remote console

The release's remote IEx shell attaches to a running node with full VM access (spec
section 4.4). Operators can call `Guardian.Query.execute/1` directly for labels and rows;
these queries are not recorded in `queries` or `query_parse_errors`.

### 6.5 Built-in tables

Guardian observes itself by writing ordinary tables through `Guardian.Engine.log_event/2`
(section 3), so the same query language, retention, and fan-out apply to them (spec section
8 lists their fields):

1. `system_stats`: `Guardian.SystemStats` ticks once a second on a monotonic schedule and
   writes Erlang VM counters, plus `open_fd_count` (entries of `/proc/self/fd` or
   `/dev/fd`), `rss_bytes` (`VmRSS` in `/proc/self/status`, Linux only) and
   Storage's `native_counts/0` (atomic reads of the mmap and column NIFs' live
   counters). Each operating-system read is non-raising and gives nil when unavailable.
   These are how resource leaks are watched: the suite has no VM-wide resource-count
   assertions. A failed write is skipped (warned once, until a write succeeds) rather
   than crashing it every second. Each row's `host` is the
   machine's hostname (on Fly.io, its machine ID), which tells a cluster's machines
   apart when their hostnames differ; rows carry no Erlang node name.
2. `web_requests` and `web_responses`: `Guardian.Web.Logger`, synchronously in the request. A
   failed write is logged by kind and does not fail the request.
3. `query_parse_errors`: `Guardian.Web.Query.execute/3` takes the `Guardian.AST.ParseError`
   that `Guardian.Query.execute/1` returns,
   builds a bounded row in the request process, and casts it to the
   `Guardian.Web.QueryParseErrors` GenServer unless that GenServer's mailbox already holds about
   100 rows (a best-effort check by the sender); the GenServer applies the hourly
   per-machine cap (60), by the hour of the request's parse failure (an hour that only
   moves forward, so a late row from an earlier hour counts against the current one),
   and writes the row. A failed write or row build is logged by kind and does not
   affect the response. The bounds (spec section 8) keep a flood of bad queries from
   growing the table or delaying responses.
4. `queries`: `Guardian.Web.Query.execute/3` times every query and sees every outcome (a
   result, an error result, or a raise, exit or throw, which it reraises unchanged
   with `:erlang.raise/3`), builds a bounded row in the request process and casts it
   to the `Guardian.Web.QueryLog` GenServer, which writes it through `Guardian.Engine.try_log_event/2`.
   It runs only on the machine that received the request, which coordinates the
   query; peers run plan steps and schema lookups through `Guardian.Query` internals, never
   through `Guardian.Web.Query`, so each query is one row. Writing is an ingest, never a query,
   so there is no recursion. No rate cap; when the GenServer's mailbox already holds
   1,000 rows (a best-effort check by the sender) the row is dropped and counted in an
   atomic the GenServer owns (`:persistent_term`, keyed by its name), which the next
   written row reports as `dropped_before`; the first drop of a backlog logs once, and
   the GenServer re-arms that log once its mailbox falls to half the cap.
   Building, handing off and writing never raise into the request, and failures are
   logged by kind only. Request headers are never recorded: the caller fields are
   `interface` (always `mcp` now; older rows may say `http`), `remote_ip` and MCP
   client info. `query_parse_errors` is conceptually
   redundant with it (TODO.md `drop-query-parse-errors`).

## 7. Clustering

Every node is a distributed Erlang node. `rel/env.sh.eex` names it in one of three
modes, and `DNSCluster` (the `dns_cluster` library, started by `Guardian.Application` through
`Guardian.Cluster.discovery_child_spec/2`) finds peers when a discovery name is set:

1. Single node (neither `GUARDIAN_NODE_HOST` nor `FLY_PRIVATE_IP` set): the short name
   `guardian@localhost`, with `ERL_EPMD_ADDRESS=127.0.0.1` and
   `-kernel inet_dist_use_interface {127,0,0,1}`, so epmd and distribution listen on
   loopback only. `bin/guardian remote` and `rpc` work on the machine itself; nothing
   else can reach distribution. There is no discovery and no cookie is required.
   Development and tests also run as single nodes.
2. A cluster on any machines (`GUARDIAN_NODE_HOST=<address>`): the long name
   `guardian@<address>`, with IPv6 distribution (`-proto_dist inet6_tcp`) when the
   address contains `:`. `RELEASE_COOKIE` is required. With `DNS_CLUSTER_QUERY` set to
   a name that resolves to every peer's IP (a Kubernetes headless service, a Docker
   network alias), DNSCluster polls it every 5 seconds and connects to
   `guardian@<each IP>`, asking for AAAA records for an IPv6 node and A records for an
   IPv4 one. Because a peer answers only to its exact name, at boot
   `Guardian.Cluster.discovery_child_spec/2` refuses to start a node whose host is not an IP
   literal, is loopback, or is not written exactly as `:inet.ntoa/1` writes it (for
   example `2001:db8::1`, not the expanded form). Without `DNS_CLUSTER_QUERY` the node
   is a standalone long-named node: it discovers nothing but listens for distribution
   on all interfaces.
3. Fly, the preset of mode 2 (`FLY_PRIVATE_IP` set): the node host defaults to the
   machine's private IPv6 address, so the node is `guardian@<private IPv6>`, and
   `DNS_CLUSTER_QUERY` defaults to `<app>.internal`, whose AAAA records list the app's
   machines. `RELEASE_COOKIE` is required. An operator-set `GUARDIAN_NODE_HOST` or
   `DNS_CLUSTER_QUERY` wins over these defaults. The basename is fixed (not Fly's
   app-plus-image-ref template), so old and new releases stay connected during a
   rolling deploy.

Whichever the mode, the cookie reaches the VM through a private file and never its
command line (security architecture 6.1.5). `rel/env.sh.eex` writes it for commands that
use distribution, to `<RELEASE_TMP>/cookie/.erlang.cookie` for the server and to
`~/.guardian-cookie-<uid>/.erlang.cookie` for `remote`, `rpc`, `stop`, `restart` and `pid`
(in `RELEASE_TMP` if the user doesn't own `HOME`; with neither owned, they refuse, and
setting `HOME` to a directory the user owns is the way out). It sets `HOME` to that
directory for the rest of the release command, so for the VM. Operating-system processes
the VM starts inherit that `HOME`; Guardian starts none. In a remote console, `~/.iex.exs`, `~/.erlang` and shell history therefore
live in the cookie directory. OTP reads the file only as printable ASCII and drops
trailing line endings. Any other cookie fails at boot with "Bad characters in cookie".

`GUARDIAN_DIST_PORT` optionally pins the distribution listen port (besides epmd's
4369), so a firewall can name it. It applies to the server's `start` and `daemon`
commands only, not to `remote` or `rpc` clients, which would otherwise try to listen
on the same port.

What clustering is used for:

1. Queries: FROM fans out to `Guardian.Cluster.connected_nodes/0`, and GROUP BY partitions span
   the same nodes (section 5.4). `connected_nodes/0` is this node plus each peer in
   `Node.list/0` whose `Guardian.Storage.ready?/0` answers `true`: distribution starts
   before Guardian's applications, so a booting peer is connected while it is still
   loading segments, and asking it would fail every query, so a peer that answers
   `false` (or disconnects before answering) is left out. A peer that doesn't answer
   within 5 seconds, or whose check fails, raises `Guardian.Query.Error` ("Temporarily
   unavailable ... try again shortly") rather than being left out, so a stalled peer
   fails the query or lookup instead of shortening its answer. GROUP BY partitions and
   ORDER BY ... LIMIT workers go to the nodes this same rule picks, so none runs on a
   starting or stopping node. FROM and the partition lookup ask separately, so their
   sets can differ for a moment; that splits no group (one aggregation uses one fixed
   partition set) and loses no rows, and a peer that misses either check fails the
   query.
2. Metadata: `Guardian.Cluster.Metadata` calls every connected node with `:erpc.multicall`
   (60-second timeout) for its local schemas and adds them. If any node fails or times
   out, the lookup raises `Guardian.Query.Error` rather than return partial metadata.

What clustering is not:

1. Not replication. Each node stores only the events it received; whatever routes
   requests (on Fly, Fly's proxy) decides which node that is. Losing a node's disk
   loses its events.
2. Not membership. There is no member list, quorum, or failure detector beyond Erlang
   distribution itself. A node that is disconnected or still starting when a query
   starts is simply not asked, so its rows are missing without warning (spec section
   10).
3. Not versioned. Nodes call each other's functions and send closures, so during a
   rolling deploy a query spanning old and new releases can fail with a code mismatch.

Why: the product needs queries to cover all data, not high availability, and Erlang
distribution gives remote calls and process spawning for free. The cost is that a
machine's data is exactly as available as that machine. Who may join, why the cookie
is the whole authentication, and what a self-hosted cluster must keep private is
[security.md section 6](security.md#6-b4-machine-to-machine-clustering).

A cluster of one has no peers to find, which is normal. Multi-node behavior is tested
with local peer nodes (section 11); a two-machine Fly deployment has also been run by
hand, with nodes joining, ingestion landing on both, exact cluster-wide results and
metadata through either machine, and a rolling deploy with no failed or lost ingest
requests.

## 8. Durability and availability, end to end

1. Accepted, not durable: an acknowledged event is in a writable segment in memory.
2. Persisting: within one hour (or at 16,384 rows or 64 MiB), the segment freezes and
   writes its own file at once; a segment whose write fails crashes and its rows are
   lost. The file is fsynced, the directory entry is not (section 4.3).
3. Graceful stop: on SIGTERM the HTTP listener stops, then every segment stops at once,
   each writing its file if it has unwritten rows (90 s budget each), about 90 s in all
   at worst. A crash of Storage's segment registries or their supervisor does the same
   before reloading from disk (section 2.1). Whatever stops the VM must wait longer
   than that before killing it:
   on Fly, the Fly guide's 150-second `kill_timeout`, which must stay above the budgets
   plus the tunnel connector's drain (10 seconds, 20 at worst).
4. Crash: a VM crash or out-of-memory kill loses everything not yet written: normally
   about the last hour of each table on that machine. A host crash or power loss can
   also lose recently written files, since their directory entries are not fsynced.
5. Retention: 15 days from segment creation, then deleted. On Fly, the volume is
   snapshotted daily and 14 snapshots are kept; elsewhere, backups are the operator's.
   Restoring is an operator procedure, and restored files load at the next restart. Restore a file by writing it under a temporary name
   and renaming it into place: overwriting a mapped file in place can crash the VM.
6. Availability: at startup a machine serves nothing until all its segments are
   loaded. After startup, `Guardian.Application` is `:one_for_one`, so if the Storage subtree crashes
   and restarts, the HTTP listener keeps running and requests that need Storage fail;
   `GET /health` answers 503 until Storage has restarted and reloaded, so a health
   check (Fly's, or a load balancer's) reports the machine unhealthy meanwhile. With
   one machine, every deploy and restart is a short outage for writes and reads;
   producers are expected to retry. With several machines, a proxy that follows the
   health check (Fly's does, once the Fly guide's Scaling section adds one) routes
   writes to the others meanwhile, and queries leave out the machine until its Storage
   is ready (section 7).

### Module namespace and restart compatibility

All Guardian-owned modules and protocols live under `Guardian.*`, including
`Guardian.Web.*` and the generated per-table `Guardian.Rules.Compiled.*` modules. External
protocol implementations retain their protocol prefix (for example,
`Enumerable.Guardian.Query.DistributedStream`). Native NIF entry points use the
same Guardian module names. The Mix application and configuration namespace remain
`:guardian`; environment variables, release/node names and disk paths are unchanged.

The transition from unprefixed names requires full release restarts, not a hot-code
upgrade. Segment files contain packed values without module names, and rule files
contain source text plus a JSON write lock. All structs, compiled rule plans, counters,
named ETS tables and persistent terms are VM-local and rebuilt at startup. Existing
files need no migration. Every cluster node must run the same build before
distributed operations can work reliably. See
[the compatibility audit](../changes/guardian-namespace.md).

## 9. Configuration

Configuration is deliberately small. Secrets and deployment values come from the
environment at boot (`config/runtime.exs` and `rel/env.sh.eex`); everything else is a
code default.

Environment variables:

| Variable | Read by | Meaning |
| --- | --- | --- |
| `GUARDIAN_ADMIN_API_KEY` | `config/runtime.exs` | The full-access key (MCP and `send_events`). At least 32 bytes. Required in a release; a dev Mix run without it generates and prints a random one. |
| `GUARDIAN_INGEST_API_KEY` | `config/runtime.exs` | Optional insert-only key, accepted only by `POST /api/json/send_events`. At least 32 bytes when set, and different from the admin key; boot errors name the variable, never the value. |
| `GUARDIAN_API_KEY` | `config/runtime.exs` | Removed; not read as a key. Without the admin key its presence makes the boot error name the two replacements; set alongside the admin key, it is ignored. |
| `GUARDIAN_PORT` | `config/runtime.exs`, `bin/fly-start` | HTTP port, 1 to 65535. Default 8080. Tests use an OS-chosen port. |
| `GUARDIAN_COUNTER_MEMORY_MB` | `config/runtime.exs` | Positive integer MiB for the asynchronous resident counter memory target (3.5), default 64; empty/invalid refuses startup. |
| `GUARDIAN_DATA_DIR` | `config/runtime.exs` (prod) | Data directory; segments go in `segments/` under it. Default `/root/data`; `/data` in the image and on Fly. Must be writable, and on Fly must be a mounted volume, or boot fails. |
| `GUARDIAN_MUTABLE_SEGMENT_MAX_AGE_MS` | `config/runtime.exs` | Writable segment age before it persists. Default 3,600,000. |
| `GUARDIAN_NODE_HOST` | `rel/env.sh.eex` | This node's address; setting it makes the node `guardian@<address>`, a cluster member (section 7). Wins over `FLY_PRIVATE_IP`. |
| `DNS_CLUSTER_QUERY` | `rel/env.sh.eex`, `config/runtime.exs` | Discovery name resolving to every peer's IP. Defaults to `<app>.internal` on Fly; unset elsewhere means no discovery. |
| `RELEASE_COOKIE` | `rel/env.sh.eex`, the release | Erlang cookie, printable ASCII. Required with `GUARDIAN_NODE_HOST` or on Fly; must match on every node. |
| `GUARDIAN_DIST_PORT` | `rel/env.sh.eex` | Pins the server's distribution listen port, 1 to 65535. Unset means a random port. |
| `FLY_PRIVATE_IP`, `FLY_APP_NAME` | `rel/env.sh.eex`, `config/runtime.exs` | Set by Fly. Their presence selects the Fly preset (section 7) and the volume check. |
| `GUARDIAN_RULES_DIR` | `Guardian.Rules.Config` | The local rule folder (`Guardian.ObjectStore.Local`). Default `<data dir>/rules`; the data folder, a folder containing it, or one inside `segments` refuses startup. |
| `GUARDIAN_RULES_S3_BUCKET`, `_ENDPOINT`, `_ACCESS_KEY_ID`, `_SECRET_ACCESS_KEY`, `_REGION`, `_PREFIX` | `Guardian.Rules.Config` | An S3-compatible rule store instead of the folder (3.4). The first four together or none; region defaults to `auto`. Read at boot by Guardian.Rules.Server, not `config/runtime.exs`, so the secret never enters application config. |
| `TUNNEL_TOKEN` | `bin/fly-start` | Optional. Starts the cloudflared connector (10.1); Guardian's own process never sees it. |
| `GUARDIAN_TUNNEL` | `bin/fly-start` | `off` keeps the connector from starting even with `TUNNEL_TOKEN` set (the token is still kept from Guardian), for a machine that should take no tunnel traffic. Any other value, or unset, leaves it on. |

Application environment (`:guardian`), with code defaults; deployments set none of
these except through the variables above:

| Key | Default | Used by |
| --- | --- | --- |
| `ingest_api_key`, `admin_api_key` (each nil when unset), `http_port`, `data_dir`, `dns_cluster_query`, `mutable_segment_max_age_ms` | from the variables above | as above |
| `query_time_limit_ms` | 30,000 | `Guardian.Query.run/1` (`Guardian.Query.Limits`) |
| `counter_memory_budget_bytes` | 64 MiB, overridden by `GUARDIAN_COUNTER_MEMORY_MB` | `Guardian.Counters.Store`: asynchronous resident counter memory target (3.5); a non-positive or non-integer value refuses startup |
| `query_parse_errors_per_hour` | 60 | `Guardian.Web.QueryParseErrors` (tests raise it) |

Constants in code that act like configuration: segment capacity 16,384 rows and 64 MiB
budget and the 90 s shutdown budget (`Guardian.Storage.Segment`), 15-day retention
(`Guardian.Storage.SegmentExpiration`), the 64-byte table name and 250-byte key limits (`Guardian.Engine`,
`Guardian.Storage.Value`), the 32-byte key minimum (`config/runtime.exs`), the once-a-minute
query-key log line (`Guardian.Web.Auth`), the regular expression match and depth limits
(`Guardian.Query.Regex`), and DistributedStream's 1,000-byte chunks.

Logging: production logs at `info`, set in `config/config.exs` because that file is
compiled into the release (security.md section 8 explains why the level matters).
Tests log at `warning`.

## 10. Deployment and operations

Procedures are in the guides under `docs/guides/`; this section explains how the pieces fit. Guardian is
one release, built into one Docker image, that runs as a single node or as a cluster
(section 7). Fly.io is the best-supported deployment: in the Fly guide, `fly launch`
writes a deployment's `fly.toml`, and on a Fly machine the cluster settings
need no configuration beyond the cookie.

### 10.1 Build

The `Dockerfile` is a two-stage build. The builder (the hexpm Elixir/OTP
image at the versions the `ELIXIR_VERSION` and `OTP_VERSION` build args pin, Debian
trixie) installs a C toolchain, fetches and compiles production dependencies (cached
separately from source), writes the git commit into `priv/commit` for
`Guardian.Build.commit/0`, and builds the release. The runner image is plain Debian
with only the runtime libraries, the release, and a pinned and checksummed cloudflared
binary for the target architecture (one `FROM scratch` stage per architecture,
selected by `TARGETARCH`). Its CMD is `bin/fly-start`, which starts Guardian (it
works the same off Fly). When
`TUNNEL_TOKEN` is set (and `GUARDIAN_TUNNEL` is not `off`), it also runs a cloudflared
connector beside Guardian: an outbound Cloudflare Tunnel, so the operator's Cloudflare
Workers can reach Guardian through a Workers VPC binding instead of the public edge
(security.md B1b). It unsets the token before starting Guardian, and the connector
stays in that script rather than `rel/env.sh.eex`, which runs for every `bin/guardian`
command (`remote`, `rpc`) and would start more connectors.

Cloudflare sends a tunnel request to one of the tunnel's connectors, not to a healthy
origin, so the script keeps the connector serving only while Guardian does. Without a
connector it simply `exec`s `guardian start`. With one, it stays in front of Guardian:

1. It starts Guardian, then the connector only once a socket is listening on
   Guardian's port (read from `/proc/net/tcp` and `tcp6`; the image has no HTTP
   client). The listener opens only after every segment has loaded (section 2.1).
2. On SIGTERM or SIGINT it stops the connector first, which drains in-flight requests
   for up to its 10-second `--grace-period` and disconnects; then it sends Guardian
   SIGTERM and exits with Guardian's status.
3. If Guardian exits on its own, it stops the connector and exits with Guardian's
   status, so Fly's restart policy sees it. A connector that exits is started again
   after 5 seconds; a stop during that pause starts no new one.

A request longer than the drain can still be cut off, a connector still draining after
20 seconds is killed so Guardian's own shutdown isn't held up, and a crash skips the
drain. That a drained connector's new requests go to another machine's connector
follows from Cloudflare's replica routing; it has not yet been observed on a
multi-machine deploy.

The image runs as root, because Fly volumes mount
root-owned and each Fly Machine is a VM whose only workload is Guardian.

Architectures (the one statement of them; other docs point here): the image is built
and run on linux/amd64, which Fly builds. `docker build` targets the host's own
architecture, nothing in the build is x86-only, and the image fetches cloudflared for
its target architecture, so linux/arm64 should build, but it has never been built or
tested (TODO.md arm64-image).

### 10.2 Fly configuration

The Fly guide (`docs/guides/fly.md`) has `fly launch` write a deployment's own
`fly.toml` (which git ignores; no deployment's configuration is tracked), creates the
volume with `fly volumes create`, and has the reader add by hand the one setting
flyctl has no command for, the stop signal and timeout. Everything else is flyctl's
and Fly's defaults. The operational decisions:

1. One HTTP service on internal port 8080, HTTPS forced at the edge (`fly launch`'s
   default). The guide sets no concurrency limits.
2. Machines never auto-stop (`--auto-stop off`), because a stopped machine's events
   vanish from queries.
3. A volume `guardian_data` at `/data` (10 GB, 14 daily snapshots kept). The image
   sets `GUARDIAN_DATA_DIR=/data`, so the configuration sets no Guardian setting.
4. `SIGTERM` with a 150-second `kill_timeout`, so the connector's drain and the
   shutdown persist can both finish. Fly's default, SIGINT and 5 seconds, would lose
   the in-memory segments on every deploy.
5. One machine (`fly deploy` creates one for a group with a volume), and no health
   check. No release command, since any machine running the image joins the cluster.
6. Before scaling out, the guide's Scaling section adds a health check on
   `GET /health` and a rolling `[deploy]` with `max_unavailable = 1`, because a volume
   attaches to one machine. Its 15-minute `wait_timeout` covers a slow boot: the
   server answers only after loading every segment, which can take longer than Fly's
   check grace period allows (capped at 1 minute).
7. VM size `shared-cpu-1x` with 1 GB, `fly launch`'s default; `fly deploy` keeps the
   current machine count. Memory changes go through `[[vm]]` in `fly.toml`, since a
   deploy resets what `fly scale memory` set.
8. Fly's default restart policy, which restarts a machine whose process exits with an
   error.

### 10.3 Operating

1. Deploys: `fly deploy` from the checkout builds remotely and replaces machines in
   place. A configuration kept outside the checkout is passed with `-c` (its `[build]`
   section names no Dockerfile, since flyctl resolves that path against the
   configuration's directory). A failed
   deploy stops without rollback; roll back by redeploying the
   previous image. Elsewhere, replace the container or release and restart it; the
   stop must allow the shutdown budget (section 8).
2. Secrets: set a key, the cookie, or the optional tunnel token in the environment
   and restart (on Fly, `fly secrets set`, which restarts the machine). Each key
   rotates independently. Rolling back to a release from before the admin and ingest
   keys refuses every caller, since those releases know only `GUARDIAN_API_KEY`,
   which current releases no longer read.
3. Observing: the built-in tables (`system_stats`, `web_requests`, `web_responses`,
   `query_parse_errors`, `queries`) and stdout (on Fly, `fly logs` and `fly status`). Nothing
   alerts. Text logs cover lifecycle only (starting, listening, started, stopping,
   stopped) and problems to fix; CONTRIBUTING.md's "Logging" section has the rules.
4. Remote console: `bin/guardian remote` on the node (on Fly,
   `fly ssh console --pty -C "/app/bin/guardian remote"`; in Docker, `docker exec`)
   for direct IEx queries and Storage internals.
5. Scaling: on Fly, `fly scale count` adds a machine with its own volume; scaling
   down detaches a volume and its events drop out of queries. Elsewhere, start another
   node with its own data directory and the cluster settings (section 7).

### 10.4 Dependency pins

`mix.lock` pins the full resolved graph. Dependency passes take every dependency
(Hex packages, Elixir, Erlang/OTP, the Debian base and cloudflared) to its newest
release once that release has been public for about a week or two, majors included,
and absorb routine behavior changes with tests. A dependency is held back only for a
concrete reason, listed here and rechecked every pass:

1. `anubis_mcp` is pinned at exactly 2.2.0. Guardian's MCP router and server keep the
   wire Anubis 0.16 produced by adjusting 2.x behavior and using some of its internals
   (the session registry, the default request dispatch, the field DSL's schema form;
   section 6.3 and `lib/guardian/web/mcp/AGENTS.md`). An upgrade needs those rechecked
   and the MCP wire compared before and after.
2. `peri` is transitive, at 0.11.3: Anubis 2.2.0, still its latest release, requires
   `~> 0.11.2`, so peri 0.12 waits for an Anubis release that accepts it rather than
   running Anubis on a version it doesn't declare.
3. Elixir 1.21: as of December 5, 2026 only release candidates exist. The image
   stays on the newest stable Elixir 1.20 patch.

Known gaps in taken versions, also rechecked every pass:

1. The image's OTP 29 patch embeds PCRE2 10.47, older than the 10.48 its OTP 28 build had
   ([otp-29](../changes/otp-29.md)). `RLIKE` and `replace` patterns run on it; move on
   when an OTP 29 patch ships PCRE2 10.48 or later.
2. The Debian base predates Debian's OpenSSL fix in DSA-6682-1 (December 4, 2026),
   whose issues Guardian doesn't reach
   ([dep-pass-2026-12-05](../changes/dep-pass-2026-12-05.md)); take it with the next
   base image.

Standing constraints:

1. `hypex` (`~> 2.1`) computes `count_distinct` sketches, which TRACK counters share
   between nodes. Guardian's state keeps hypex 1.x's shape, so nodes on either side of
   that upgrade merge each other's ([hypex-2](../changes/hypex-2.md)). A test pins the
   registers, a merge and the estimates to the values hypex 1.1.1 produced, so a hypex
   upgrade that changes them fails it.
2. The mmap NIF (`src/mmap.c`, `Guardian.Storage.Mmap`) and DistributedStream
   (`Guardian.Query.DistributedStream`) are vendored, with Guardian's own fixes, and are outside
   Hex updates. Do not reintroduce the `mmap` or `distributed_stream` Hex packages.
3. `req` (`~> 0.7`) is the object store's S3 client (`Guardian.ObjectStore.S3`), for its SigV4 signing; its HTTP
   stack (Finch, Mint) was already in the graph through Anubis.
4. No system library is linked. Hyperscan and libjq were dropped so the build needs
   only a C toolchain; don't add a dependency that needs a system library without
   weighing the install cost.

The image's exact Elixir and OTP versions are the `ELIXIR_VERSION` and `OTP_VERSION`
build args in the `Dockerfile`, their one home; other docs point there rather than repeat
them. See the [development guide](../guides/development.md) for the local Homebrew
toolchain.

## 11. Testing

Tests run locally at commit time, with no hosted CI: the pre-commit hook
(`bin/pre-commit`) runs the checks listed in the
[development guide](../guides/development.md#checks), the default suite among them
(`mix test`, without the `:large`, `:cluster` and `:lifecycle` tests). Modules run
`async: true` unless they truly can't (CONTRIBUTING.md, "Test isolation").
About 150 test files cover:

1. Units per subsystem: tokenizer and parser round trips, every operator, function,
   and aggregation, the column NIF (including golden outputs in
   `test/fixtures/column_nif_outputs.etf`), the segment file format (golden file
   `test/fixtures/segment_file.seg`), flattening, segments (persisting, and writing
   the file at a shutdown stop), the segment registries, mmap, regular expressions (semantics, UTF-8, the backtracking limit),
   query limits (including the heap limit, on one node and on a peer that follows its
   own setting), and worker errors.
2. Concurrency: column release, counts during ingest, and a segment column race run in
   a child VM (`test/fixtures/segment_column_race.exs`). Segment retirement,
   persistence timing, a registry crash's restart and the query time limit's
   enforcement on one node are checked by hand when a change touches them
   (`docs/changes/async-default-tests.md`). The `:lifecycle` suite stops Storage on a
   peer and restarts it on the same data (rows still in memory, and rows a segment
   persisted while running, each come back once), checks that a stopping machine refuses
   new queries, and holds the Rules.Server startup tests (invalid rules at boot, invalid
   settings, retrying a failing store, boot and reload publishing the same result) and
   the Publisher tests, which must stop the server.
3. Interfaces: the JSON API through `Plug.Test` connections against the real router
   stack, the query runner by calling `Guardian.Web.Query.execute/3` directly, and the
   MCP endpoint end to end through a real MCP client (`Guardian.Test.MCPClient`
   in `libtest/guardian/test/`, an Anubis client started by `Guardian.Test.MCPClient.start/0`,
   using the admin key) against the
   test listener on an OS-chosen port, and raw requests through the router
   (`Guardian.Test.MCPHTTP`) that pin the wire: sessions, the 404 and 405 rules,
   inline JSON for a client that also accepts SSE, tool schemas, authentication with each key,
   a key in the URL refused, and sessions running concurrently. Each test's MCP client
   is its own, so MCP tests run async. What the built-in request and query tables
   record is not tested.
4. Clustering: `Guardian.Test.Cluster` (in `libtest/guardian/test/`) starts peer BEAM nodes on the same host,
   each running only Storage in its own data directory, and connects them, so schema
   merging, GROUP BY merging of groups split across nodes, node failures, a peer whose
   Storage has not started, and errors on a peer are tested with real distribution.
   Tests with peers run `async: false`, since every query fans out to them, and are
   tagged `:cluster`: the default `mix test` excludes them; run
   `mix test --include cluster --include lifecycle` before every deploy.
   DistributedStream's failure protocol is tested (`test/guardian/query/distributed_stream/`)
   on one node (crashes, halts, nested pipelines, a forged marker, workers that exit
   early) and on three (two peers whose connection to each other drops
   mid-pipeline); stage functions that must run on peers live in
   `libtest/guardian/test/distributed_stream_stages.ex`, because test modules are not loaded
   there.
5. Rules: the parser, whole-set validation, semantics through real ingestion, the
   server (repair, activation, swapping a table's module, the too-recent refusal), and a peer cluster sharing the rule
   folder; the folder store and the key lock have their own tests, and the lock is raced and held
   across peers. Tests use one rule store, the folder in the run's fresh data directory,
   and each its own tables. S3 mode has no automated test: when `ObjectStore` changes, an
   agent checks it by hand (CONTRIBUTING.md). `Guardian.Test.Rules` plants files in the
   folder and restarts the shared Guardian.Rules.Server for the lifecycle suite.
6. Configuration and deployment: `config/runtime.exs` and the production config are
   evaluated in tests, as are the release environment script's three naming modes and
   `GUARDIAN_DIST_PORT`, and `Guardian.Cluster.discovery_child_spec/2`'s record types and
   boot-time name check.

Rules: tests use no external services; each `mix test` run stores segments in a fresh
directory under the system temp directory (set in `config/config.exs`, removed when
the run's VM exits, once Guardian has stopped), so no run sees tables an earlier run
left; `:large` tests (gigabytes of memory) are excluded by default. `Guardian.Query.EvaluationTestCase` is the helper for function
tests. Shared infrastructure lives under `Guardian.Test.*` in `libtest/guardian/test/`:
`Guardian.Test.Query` resolves and runs SQL (`resolve_sql/1`, `run_sql/1`) and scopes
query time limits (`with_time_limit/2`, serial tests only). `Guardian.Test.Polling`
holds `eventually/2`.
`Guardian.Test.Segments` appends nested rows (`segment_append/2`), writes
segment files (`write_segment_file/2`), and persists a table's segments and waits for
them (`await_persisted/1`).
Callers isolate observed processes, files, segments and tables; tests don't suspend
or restart shared Storage processes. `Guardian.Test.Aggregation` supplies
pure representative aggregate arguments. The counter test family lives under
`Guardian.Test.Counters`: the module itself sets up a store and event options for
counter execution and rules tests;
`Guardian.Test.Counters.ProbeStore` is a scripted counter store and the mailbox batch
adapter for probes; `Guardian.Test.Counters.Backend` is the test build's Transport
backend.
`Guardian.Test.Web.QueryBackend` is the test build's `Guardian.Query` for
`Guardian.Web.Query`, passing through unless a test asks for an exit or throw. The JSON
and MCP clients, DistributedStream peer stages and the engine's
raising key also live under `Guardian.Test.*`. `Guardian.Query.EvaluationTestCase`
and the test-only query function `Guardian.Query.Function.TestRaise` keep their homes
beside the query code they test.
`Guardian.Test.Cluster.data_root/0` gives a peer a fresh data directory, and
`stop_storage/1` stops a peer's Storage as a server shutdown would, so a test can
restart a peer on the same data.
`Guardian.Test.Cluster.single_peer/0` shares a single Storage peer's setup and cleanup
across query and Rules tests, preserving the calling setup's test or module lifetime.
Its `await_query_node/1` startup barrier waits for Storage readiness and a GROUP BY
partition lookup; GROUP BY's executor and routing tests share
`Guardian.Query.Executor.group_by_partitions/0`.
`Guardian.Test.Env` (in `libtest/guardian/test/`) puts `:guardian` application env for an
`async: false` test, on this node or on named peers, and restores it when the test or a
block ends; `Guardian.Test.Query.with_time_limit/2` delegates to it.
`Guardian.Test.Polling` is the one polling helper (`eventually/3`, `value/3`,
`assert_eventually/3`), `Guardian.Test.Tables.unique_table/1` the one unique table name,
and `Guardian.Test.Cluster.bare_peer/1` starts a Storage-less peer with its cleanup.
`Guardian.Test.WorkBounds` measures caller reductions for synchronous CPU guards, with
bounds calibrated against representative regressions rather than host-dependent
elapsed time (see [unit-test work bounds](../changes/unit-test-work-bounds.md)).
`Guardian.Test.Rules.restart_server/2` stops the test server before restoring
the previous store and extra settings through `Guardian.Test.Env`. It restarts a previously
running server, leaving a previous failed start stopped until its outer cleanup
restores the original working configuration.
`Guardian.Test.Rules.compile_module/2` asserts successful compilation and
registers module deletion and soft purge on exit; tests compiling distinct probe
modules can use it asynchronously without touching the shared Rules server. Its
`stop_server/0` and `restart_server/0` helpers change shared Rules state and require
serial tests.
Tests do not use `:global` names: `Guardian.Query.DistributedStream.ClusterTest`
suspends `:global` and checks on teardown that it still registers names. A bare
`assert_receive` waits up to 5 s
(`assert_receive_timeout` in `test/test_helper.exs`), not ExUnit's 100 ms, so tests
need no explicit timeout to wait on another process under load.

Gaps: there is no load or soak test, no automated test of a multi-machine query
against a real deployment (Fly's has been checked by hand, section 7), no test that
runs a cluster from the release with DNS discovery outside Fly, no crash-recovery test
(VM killed with unpersisted data), and peers in multi-node tests run no Web or
Guardian.SystemStats. There are no benchmarks in the tree.

## 12. Known limits

The limits named above, in one place:

1. Storage: corrupt column data aborts the VM (4.3).
2. Storage: a segment whose file can't be written loses its rows (4.3).
3. Storage: a crashed segment is not restarted; a persisted one's rows are missing until
   the next restart (4.2).
4. Storage: a schema lookup can count a freezing segment twice for a moment (4.5).
5. Storage: no bound on tables or keys per segment (4.7).
6. Ingest: some event shapes are slow to flatten, and events flatten twice (3.3).
7. Query: no bound on a query's total memory (the heap limit is per process) and no
   concurrency limit (5.7).
8. MCP: one slow MCP call delays later calls in the same session (6.3).
9. Parser: a label from `INTERVAL n WEEK` cannot be re-parsed (5.1).

Design limits: one writable segment per table bounds per-table ingest rate (3.2); one
scan worker per node per query (5.4); no replication (7); no directory fsync (4.3);
synchronous request logging (3.3).

## 13. How this was checked

Written from the code: `lib/guardian/application.ex`, every module under `lib/guardian/storage/`,
`lib/guardian/engine.ex`, `lib/guardian/query.ex` and `lib/guardian/query/`, `lib/guardian/web/` and `lib/guardian/web/mcp/`,
`lib/guardian/cluster.ex` and `lib/guardian/cluster/`, `src/*.c` (headers and setup paths of `mmap.c`), `config/`, `rel/`, `bin/fly-start`, `Dockerfile`,
`docs/guides/fly.md`'s Fly configuration, `Makefile`, and the test helpers.

When a change alters a structure described here (the supervision tree, the segment
lifecycle or file format, the query pipeline, the interfaces' plug order, clustering,
configuration, or deployment), update the matching section in the same change.
