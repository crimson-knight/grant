# Large Tables & High-Scale Queries

This is the playbook for operating Grant against a single very large — often
multi-tenant — table: hundreds of millions to billions of rows, live and test
data mixed, where naive `WHERE` / `IN` / pagination falls off a cliff.

It is written for two audiences:

1. You are **adopting Amber onto an existing large database** and need Grant to
   behave well from day one.
2. You started small and are **growing into** a large table and want to get
   ahead of the cliff.

The features compose. Apply them roughly in this order:

1. **Tenant scoping** — never scan the whole table when you meant one tenant.
2. **Keyset batching** — iterate large result sets in bounded memory.
3. **Index hints + safe fallback** — nudge the planner when it picks wrong.
4. **`IN`-list chunking** — stay under the driver's bind-parameter cap.
5. **Result streaming** — single forward pass without materializing the Array.

Each section says **what to expect**, **how to read `EXPLAIN`**, and **which
composite index to add**.

---

## 1. Tenant scoping (start here)

On a billion-row shared table the single most important rule is: *never issue a
query without the tenant filter.* An accidental full scan is the footgun.

Declare the model multi-tenant and Grant installs a `default_scope` that filters
by the current tenant and **raises if no tenant is set** — so a forgotten filter
fails loudly instead of scanning the table.

```crystal
class Todo < Grant::Base
  column id : Int64, primary: true
  column tenant_id : Int64
  column done : Bool = false
  column created_at : Time

  multitenant :tenant_id
end
```

Set the current tenant with a fiber-local context (mirrors Grant's sharding
context — safe across concurrent fibers/requests):

```crystal
Grant::Tenant.with(current_tenant_id) do
  Todo.where(done: false).find_each { |t| ... }   # => WHERE tenant_id = ? AND done = ?
end
```

- `Grant::Tenant.with(id) { ... }` — set the tenant for the block (fiber-local).
- `Grant::Tenant.current` — the current tenant, or `nil`.
- `Grant::Tenant.current!` — the current tenant, raising `Grant::NoTenantError`
  if unset (this is what the default scope calls).

The default scope is part of the model relation, so class-level and chained
queries keep it through filters, ordering, projections, joins, calculations,
existence checks, `first`/`last`/`take`, and batch or streamed iteration. Bulk
updates and deletes (`update_all`, `delete_all`, `destroy_all`, `touch_all`,
`delete_by`, `destroy_by`, and `clear`) use the same scope. These calls also raise
`Grant::NoTenantError` when no tenant is set, including `count`, `exists?`, and
empty bulk inserts/upserts. `insert_all` and `upsert_all` fill a missing tenant
column on every row and reject an explicit tenant that differs from the current
one.

New records inherit the current tenant when their tenant column is `nil`:

```crystal
Grant::Tenant.with(current_tenant_id) do
  todo = Todo.create!(done: false, created_at: Time.utc)
  todo.tenant_id # => current_tenant_id
end
```

An explicitly supplied tenant value is retained when it matches the current
tenant. Saving a record assigned to another tenant raises
`Grant::TenantMismatchError`. Use `unscoped` only for an intentional cross-tenant
write.

### Bypassing the scope (deliberately)

Admin / cross-tenant jobs use `unscoped`, which skips the default scope and does
**not** require a tenant:

```crystal
Todo.unscoped.where(done: true).count

Todo.unscoped do |query|
  query.where(done: true).update_all(done: false)
end

# The block form also permits explicit class-level operations inside the block.
Todo.unscoped { Todo.count }
```

> **Danger:** `unscoped` removes the guard rail. On a large table an unscoped
> query is a full scan. Reach for it only for genuine cross-tenant work, and
> pair it with `LIMIT` / batching.

Raw `exec`, `query`, and `scalar` calls cannot represent a model's default
scope. On a scoped model, call them inside `Model.unscoped { ... }` for a
deliberate raw-SQL bypass. `raw_all` remains scope-aware.

### What to expect / EXPLAIN / index

Every query under `Grant::Tenant.with` gains `WHERE tenant_id = ?`. For this to
be fast, the tenant column must lead a composite index that also covers your
common filters and sort:

```sql
CREATE INDEX idx_todos_tenant_created ON todos (tenant_id, created_at);
```

`EXPLAIN` should show an **index scan / range scan on `idx_todos_tenant_created`**
(Postgres: `Index Scan using idx_todos_tenant_created`; MySQL: `type: ref`,
`key: idx_todos_tenant_created`; SQLite: `SEARCH todos USING INDEX ...`). If you
see a **Seq Scan / `type: ALL` / `SCAN todos`**, the index is missing or the
leading column isn't `tenant_id`.

---

## 2. Keyset batching (bounded memory, resumable)

For iterating a large tenant's rows, use keyset (cursor) batching — already built
into Grant via `in_batches` / `find_each` / `find_in_batches`. These page on the
primary key (`WHERE pk > last_seen`), **not** `OFFSET`, so they stay O(batch)
no matter how deep you go.

```crystal
Grant::Tenant.with(t) do
  Todo.where(done: false).find_each(batch_size: 1000) do |todo|
    process(todo)
  end
end
```

### What to expect / EXPLAIN / index

Each batch is one indexed range query (`pk > ? LIMIT n`). Avoid `OFFSET`
pagination at depth: `OFFSET 1_000_000` makes the database walk and discard a
million rows per page — an O(n²) cliff over a full pass. `EXPLAIN` an `OFFSET`
query at depth shows a large `rows`/cost; the keyset query stays flat.

Keyset batching needs the primary key (or your cursor column) indexed — it
already is for the PK. If you batch with a custom `start`/`finish` window on
another column, index that column (ideally trailing `tenant_id`).

---

## 3. Index hints with safe fallback

Sometimes the planner picks the wrong index (stale statistics, skewed data,
mixed live+test rows). Grant lets you hint — and, crucially, **degrade safely**
when the hint can't be honored, because a hint changes the *plan*, never the
*results*.

```crystal
Todo.where(tenant_id: t).use_index("idx_todos_tenant_created").to_a
Todo.where(...).force_index("idx_todos_tenant_created")
Todo.where(...).ignore_index("idx_bad")              # MySQL only
```

Rendering is per-adapter (virtual dispatch — no hard-coded adapter checks):

| Adapter   | `use_index`        | `force_index`      | `ignore_index` |
|-----------|--------------------|--------------------|----------------|
| MySQL     | `USE INDEX (...)`  | `FORCE INDEX (...)`| `IGNORE INDEX (...)` |
| SQLite    | `INDEXED BY x`     | `INDEXED BY x`     | (degrades)     |
| Postgres  | (degrades)         | (degrades)         | (degrades)     |

PostgreSQL has no core planner-hint syntax. If you truly need it, the
`pg_hint_plan` extension exists, but Grant does **not** depend on it — the
safe-fallback path covers Postgres by degrading.

### The safe fallback — `Grant.settings.index_hint_mode`

When the adapter can't honor a hint, or the named index doesn't exist (Grant
catches the adapter's "no such index" error), behavior is controlled by:

- `:warn` (**default**) — log a warning and **re-run the query without the
  hint**. The query always succeeds and returns identical results.
- `:strict` — raise `Grant::UnsupportedIndexHintError` (unsupported kind/adapter)
  or surface the DB error (missing index). For environments that want hints
  guaranteed.
- `:ignore` — silently drop the unsupported hint (no warning).

```crystal
Grant.settings.index_hint_mode = :strict   # fail loudly in CI/staging
```

This is the "safe way to fail from optimized query patterns": you can sprinkle
hints for performance and trust that a typo'd or dropped index can never break
production — it just falls back to the planner's default.

### A partial index on SQLite

SQLite uses a partial index only when the query proves the index's `WHERE`, and
refuses a hint to any other one with `no query solution`, in every
`index_hint_mode`. Repeat the index's condition in the query:

```crystal
# CREATE INDEX idx_open ON todos (due_on) WHERE priority > 5
Todo.where("priority > ?", 5).use_index("idx_open") # refused: the bound value is no proof
Todo.where("priority > 5").use_index("idx_open")    # uses the index
```

Two rules help: any comparison except `IS` and `IS NOT` proves
`column IS NOT NULL`, and an `OR` needs the proof on both sides. Grant's own
engine refuses the same hints in the common cases. It still runs some that
SQLite refuses, among them a hint inside a view, and then reads the table
without the index.

### What to expect / EXPLAIN / index

Hints only matter if the index exists. Add the composite index first (§1), then
hint toward it only if `EXPLAIN` shows the planner ignoring it. Compare
`EXPLAIN` with and without the hint: identical row output, (hopefully) a cheaper
plan with it. If the plans are identical, the hint isn't helping — remove it.

---

## 4. Large-`IN`-list chunking

`where(col: array)` with a huge array (e.g. one million ids) would emit a single
`IN (?, ?, ... ×1M)` and blow the driver's bind-parameter cap
(SQLite's `SQLITE_MAX_VARIABLE_NUMBER`, etc.). Grant transparently splits it, or
on PostgreSQL sends it as one array.

When an IN list exceeds `Grant.settings.in_clause_limit` (default **1000**),
Grant removes repeated input values, and what the query asks for decides how the
remaining values are sent. A per-query override of the limit takes precedence.

- **Independent reads** partition the values into predicates of at most that size
  and run one statement per partition. A numeric order and
  a page of `offset(10).limit(5)` require up to 15 rows from each partition.
  Grant sorts the candidates, skips ten once and returns up to five. A
  projected record still contains only the requested fields. The same page
  applies to `ids`, `pluck`, `pluck_as` and `count`. Unordered reads can stop
  as soon as the page fills. Supply an explicit unique final ordering column
  for deterministic pages.
- **Database-wide operations** run one statement over the whole list. This
  keeps adapter value conversion, text collation, grouped projections, computed
  expressions, overlapping conditions and `DISTINCT` under the database's own
  rules. The callers are: reads, `count`, `sum`, `avg`, `min`, `max`, `ids` and
  `pluck` over a text, UUID, timestamp or other non-integer key list (or a query
  with `OR` branches); a read or `pluck` ordered by a column that is not a
  number, such as `created_at`, integer keys included; any grouped, `HAVING` or
  `DISTINCT` read, integer keys included; association preloads over such keys;
  and `update_all(name: value)` over such keys. The statement has the list in one
  of two forms:
  - **One array**, `"id" = ANY($1)`: on PostgreSQL, a list of integers, texts or
    UUIDs for a column that holds one such value, as its model declares it. That
    is an integer, `String`, `UUID` or enum column, an encrypted attribute of the
    model you query, or a `Grant::Decimal128` or `Grant::Money` column, whose list
    Grant has written as exact text. The array is one bind, so the list can have
    any length.
  - **One bind for each value**, in the same partitions, combined with
    parenthesized `OR`: every list on SQLite and MySQL. On PostgreSQL, a list of
    times, floats, booleans or `BigDecimal`s; a list of decimals for a column you
    name with its table (`"items.price"`); and any list for an array column, for an
    encrypted attribute of a joined table, for a column with a converter of your
    own, or for a joined table that Grant knows no model of.

  The total binds in that statement, including surrounding conditions and the
  `SET` values of an `update_all`, must fit the adapter's `bulk_bind_limit`
  (32,767 on PostgreSQL). A larger total raises `ArgumentError` before execution.
  For larger inputs, load the keys into a table and join it.
- **Writes** (`update_all(name: value)` and `delete_all`) use a single
  transaction and return the sum of the affected rows. `delete_all` always runs
  one `DELETE` per partition, whatever the key type, so it has no bind ceiling:
  together the partitions match exactly the rows the whole list matches, and a
  row two partitions match is deleted and counted once. An `update_all` with a
  SQL fragment, such as `update_all("score = score + 1")`, sends the list as it
  is: one statement with one bind for each value.

Override the chunk size per query, or globally:

```crystal
Todo.where(id: huge_id_array).in_chunks(of: 500).to_a
Grant.settings.in_clause_limit = 2000
```

Grant logs at **debug** (`grant.query`) which way an oversized list goes, with its
column and its number of values:

```
IN-list chunking engaged for Todo.id: 10000 values in chunks of 500
IN list taken as one array for Todo.id: 10000 values in one bind
```

### Caveats

- The global chunk size is checked when a positive IN predicate needs it.
  Zero or a negative size raises `ArgumentError`. The per-query size uses
  `UInt32` from 1 through 2,147,483,647. A signed `Int32` input is
  validated before conversion. Grant checks [limit and offset](querying.md#limit)
  when you set them, including on chunked reads.
- Use column orders for independent reads. Grant rejects raw ORDER expressions
  it cannot merge. Numeric keys retain their native precision. NULL placement
  follows the adapter default unless the query specifies `nulls:`.
- Only the first oversized positive IN list is partitioned or sent as one array.
  Other conditions remain in place, with one bind for each value. `NOT IN` uses a
  single predicate.
- A sharded model runs `count`, `sum`, `avg`, `min` and `max` this way on each
  shard, and `ids`, `pluck_as` and `update_all(name: value)` on the active one.
  Its reads and `pluck` send a list as it is, with one bind for each value.

### What to expect / EXPLAIN / index

Use `EXPLAIN` on the actual partition statements. Ensure
the `IN` column is indexed (often the primary key, already indexed). The
in-memory merge for `order` is the price of correctness across chunks; if you
can express the filter as a range (`BETWEEN`) instead of a giant `IN`, prefer the
range — it's one indexed query with no merge.

---

## 5. Result streaming

For a single, unbounded forward pass over a very large result set — where even
batching's per-batch Array is too much, or you simply want to pipe rows straight
through — stream them one at a time off the live `DB::ResultSet`:

```crystal
Grant::Tenant.with(t) do
  Todo.where(done: false).each_streamed do |todo|   # hydrated one row at a time
    export(todo)
  end
end

# Class-level form respects the model's current scope (incl. multitenant):
Todo.each_streamed { |t| ... }
```

Grant hydrates one record per row and never builds the full `Array`. Index-hint
safe fallback still applies.

### Streaming vs. `in_batches`

| Use **`each_streamed`** when…            | Use **`in_batches` / `find_each`** when…       |
|------------------------------------------|------------------------------------------------|
| Single forward pass, read-only           | You're writing as you go (long-running updates) |
| Unbounded, fire-and-forget               | You need it resumable / restartable             |
| Minimal memory, no per-batch overhead    | You want a bounded transaction per batch        |
| You don't need eager-loaded associations | You need `includes`/`preload` associations      |

`each_streamed` holds one database connection open for the duration of
iteration. For very long passes prefer `in_batches`, which checks out a
connection per batch and is safe to interleave with writes.

### Adapter caveats

Streaming relies on the driver yielding rows lazily from the result set. Some
client/driver combinations **buffer the whole result set** on the client before
yielding the first row (notably classic MySQL client buffering) — in that case
memory is not actually bounded. Where true server-side cursors matter, prefer
keyset `in_batches`, which is bounded regardless of driver buffering.

---

## Putting it together

The canonical answer to *"how do I pull just that tenant's rows from a massive
table, fast?"*:

```crystal
# 1. tenant column + composite index: (tenant_id, created_at)
# 2. scope to the tenant   3. batch by keyset   4. (optionally) hint the index
Grant::Tenant.with(tenant_id) do
  Todo.where(done: false)
    .use_index("idx_todos_tenant_created")   # degrades safely if absent
    .find_each(batch_size: 1000) do |todo|
      process(todo)
    end
end
```

| Setting                          | Default | Purpose                                   |
|----------------------------------|---------|-------------------------------------------|
| `Grant.settings.index_hint_mode` | `:warn` | How unsupported/missing hints behave      |
| `Grant.settings.in_clause_limit` | `1000`  | `IN`-list size before chunking engages    |

For benchmark numbers (keyset vs OFFSET, hinted vs un-hinted, chunked `IN`,
streaming memory profile) see `bench/RESULTS.md`.
