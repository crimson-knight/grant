# Changelog

## Unreleased

- #522: **Grant's own SQLite engine follows SQLite 3.55.0 instead of 3.51.0.** This concerns apps with
  `Grant.settings.sqlite_engine = :grant`, as new Amber apps have. Apps on `:libsqlite3` get the answers of the
  library they link, as before. `sqlite_version()` answers `3.55.0`. The file format is the same, so no database
  needs a conversion. #386, #393, #423 and #427, where SQLite 3.51.0 and Grant gave different answers, are now
  the same in both.
  - **Before you upgrade, look for these in your app:**
    - **A decimal number turned into text shows all its digits.** `0.1 + 0.2` as text was `0.3` and is
      `0.30000000000000004`; `1/3.0` ends in `33332` with 17 digits; `1e15` was `1.0e+15` and is
      `1000000000000000.0`. This holds for `||`, `CAST(x AS TEXT)`, a REAL stored in a TEXT column, `quote()` and
      JSON. The text now reads back as the same number. Use `round(x, 2)` or `printf('%.2f', x)` where a person
      reads it, and compare numbers as numbers: a stored `'0.3'` is no longer equal to the text of `0.1 + 0.2`.
      `Model.sum` on a decimal column still gives `60.09` (see #683).
    - **`PRAGMA foreign_keys = -1` and `= 4294967296` switch the keys off**, and `PRAGMA synchronous = 7` and `= 256`
      switch syncing off. They meant on, and the safest level, before. Write `ON`, `OFF` and the level's name.
    - **An index or a stored generated column over such a text was computed in the old form.** Until it is rebuilt,
      a lookup through the index can miss rows, and `PRAGMA integrity_check` reports `row 1 missing from index ...`.
      Run `REINDEX index_name` once for an index on an expression or a `VIRTUAL` column that turns a REAL into
      text. A `STORED` column of that kind keeps the old text until its row is updated:
      `UPDATE prices SET amount = amount` computes it again.
    - **JSON from a subquery is text.** `json_object('posts', (SELECT json_group_array(title) FROM posts))` now
      holds a quoted string. Write `json((SELECT ...))` around the subquery to get the array. The same holds for
      `json_array`, `json_set` and the other JSON functions.
    - **`UNION` with `UNION ALL` or with `LIMIT` and no `ORDER BY` can give other rows or another order.**
      `SELECT 3 UNION SELECT 1 LIMIT 1` gave 1 and gives 3. Add the `ORDER BY` you mean.
    - **After "string or blob too big", a one-row INSERT leaves no transaction open.** The rows written before
      it in the transaction are undone, and `COMMIT` answers `cannot commit - no transaction is active`.
    - **A `DEFAULT` with a fraction in a TEXT column reads the same in every row.** After
      `ADD COLUMN price TEXT DEFAULT 1.50`, the older rows read `1.50` and the newer ones `1.5`. Now all read
      `1.5`. Write `DEFAULT '1.50'` to keep the zero.
    - **Migrations that name a column `rowid`, `oid` or `_rowid_`, or rename or drop such a column, are refused**
      in a table with a rowid (`cannot rename to rowid alias: rowid`). So is renaming a column that a view or
      trigger joins with `USING` (`cannot rename id because it appears in a USING clause of VIEW v`).
  - **Queries with other answers:**
    - `EXISTS (SELECT DISTINCT y ... LIMIT 1 OFFSET 1)` counts the distinct rows, so it is false when all are equal.
    - `x NOT IN (SELECT a ...)` over a column with a NULL and a descending index is NULL, and no longer 1. An
      integer past 2^53 is compared exactly with the REAL values of an `IN (SELECT ...)`.
    - In a view or subquery that joins an INTEGER and a REAL arm with `UNION ALL`, the integer reads as a REAL.
    - `excluded.column` in an upsert has the type and collation of its column, so a `NOCASE` column compares without
      regard to case there.
    - A subquery in `RETURNING` that reads the written table, also from inside another query, is computed again for
      each row.
    - `CAST('Inf' AS REAL)` is infinity and was 0.0. `-0.0` stays a REAL in an INTEGER or NUMERIC column.
      `round(0.49999999999999994)` is 0.0. `substr(x'', 1)` is an empty blob and was NULL.
    - Dates: `24:00:00` is the start of the next day, and `+24:00:00` adds a day. A time shift with a time zone
      (`'-18:27+00:30'`) is NULL. `'start of month'` after `'floor'` starts from the floored date.
    - `json('0x10000000000000000')` is `1.8446744073709552e+19`, and an empty `jsonb_group_array()` is the blob
      `0B`.
    - `sum()` and `+` over the text `'Inf'` give infinity.
  - **Writes that keep or undo other rows:**
    - A DELETE, UPDATE or INSERT that fails inside a trigger or a foreign key action is undone whole. Before, its
      first part could stay, and `COMMIT` was then refused.
    - `INSERT ... ON CONFLICT(b) DO NOTHING` on a table with a `REPLACE` key beside an `IGNORE` key skips the new
      row and keeps every other row. Before, an `ON DELETE RESTRICT` child made it fail.
    - `last_insert_rowid()` counts a row whose write found the database full.
    - A process that stops during a COMMIT of C SQLite over several files leaves them all old or all new for Grant
      as well: it reads the super-journal.
    - `VACUUM temp INTO 'file'` writes a readable file.
  - **Accepted now:**
    - `ORDER BY` and `GROUP BY` of a subquery may use columns of the outer query (`no such column` before).
    - `ADD COLUMN` takes a constant in parentheses: `DEFAULT (7)`, `(-7)` and `(NULL)`.
    - Date modifiers `'end of day'`, `'end of month'`, `'end of year'` and `'weekday -3'`; `printf('%j', x)` and
      `'%J'` for JSON text; the unquoted JSON5 keys `true`, `null` and `Infinity`.
    - `PRAGMA foreign_keys = '3x'` reads its number and switches the keys on. `PRAGMA busy_timeout = '12ms'` is 12,
      and a text without a number keeps the timeout as it is.
    - `REINDEX name` rebuilds the table and the index that have this name.
  - **Refused now:**
    - A type that does not fit in `ADD COLUMN` of a STRICT table: `type mismatch on DEFAULT`.
    - Queries nested so deep that their expressions pass 1,000 levels, more than 1,000 generated columns that read one
      another (`generated columns nested too deep`), and trigger programs of more than 65,000 steps.
    - `CREATE INDEX` and `ADD COLUMN` on a table that an unfinished `RETURNING` statement still writes:
      `database table is locked`.
    - `concat()`, `concat_ws()` and `printf()` past the length limit: `string or blob too big`, where they gave NULL
      or 0 before.
    - A damaged page whose free space cannot be right is refused before a write changes it.
  - **Messages:** `too many levels of trigger recursion` is now `triggers nested too deep`. When two foreign keys
    of a statement do not match their parents, the error names an immediate one before a deferred one.

## 0.32.6 (2026-12-28)

Minimum Crystal: 1.19.0

- #653: **PostgreSQL schema tenancy: a `save` inside `Grant::SchemaTenant.with` kept its row when a callback
  raised** (or raised `Grant::Transaction::Rollback`), with everything the callbacks had written. The `BEGIN` of
  the save was never sent there. A refused save now stores nothing, as outside the block. Saves inside a
  `Model.transaction { }` were not affected.
  - **What to check in your app:** tenant tables may hold rows whose save raised in a callback.
  - A failed statement in a nested `SchemaTenant.with` inside a transaction now raises its own error, and the
    outer block goes on after the rollback. Before, PostgreSQL's "current transaction is aborted" came in its
    place.
  - A `save` in the block whose callback rescues a failed statement now stores nothing, as outside the block:
    it answers `false`, or raises `Grant::Transaction::AbortedError` when no later statement runs before the
    `COMMIT`. In a callback of a model `Note`, run a statement that may fail in
    `Note.transaction(requires_new: true) { ... }`, with the `rescue` around that block.
- **PostgreSQL schema tenancy: at the end of a transaction or savepoint, the connection has the path of the
  `Grant::SchemaTenant.with` block that uses it**, also when the block that began it is another one. A
  connection goes back to the pool with the default path.
  - **What can change for your app:** `commit` and `rollback` of a transaction that began before the tenant's
    block raise `Grant::Transaction::TenantBlockOpenError` inside it. End it after the block, or begin it inside.
  - A `begin_transaction` handle that is still open at the end of the block keeps its connection until it is
    ended. A `BEGIN` sent as SQL text and still open there is rolled back, and the block raises
    `Grant::SchemaTenantResetError`.
    See [Transactions opened by hand](docs/schema_tenancy.md#transactions-opened-by-hand).
- #683: **`sum` of a decimal column is the exact total again with C SQLite 3.53 and newer.** SQLite keeps a
  decimal as a binary number and began to write such numbers with up to 17 digits, so 10.10 + 19.99 + 30.00
  read as 60.089999999999996. Grant now reads the sum of a decimal column at 15 digits, which is what a
  SQLite decimal holds: plain, per group, as `BigDecimal`, and over the chunks of a long `IN` list.
  - **Who is affected:** apps on Grant 0.23.4 to 0.32.5 that use SQLite through the C library, version 3.53
    or newer, and call `sum` on a decimal column. The stored amounts are right; only the computed total is off.
    PostgreSQL, MySQL, older SQLite versions and Grant's own SQLite engine are not affected.
  - **What to do:** a total that your app saved from such a `sum` keeps its extra digits; compute it again.
  - **Still open, on PostgreSQL (#681):** `min`, `max`, `pluck`, `pick` and `group` by a decimal column raise
    `DB::ColumnTypeMismatchError`, as in 0.32.5. Reading the records, `sum`, `avg` and `order` work there.
- #554: **A new record stores the primary key it is given beside an enum value or an association object.**
  `create!(id: 41_i64)` stored 41, but `create!(id: 41_i64, status: Status::Closed)` dropped the key and the
  database handed out another one; the same held in `new`, `create` and their `Hash` and block forms.
  - **Check first: a `Hash` from a request that you merge with an enum value or a record now also stores its
    `id`.** Take `id` out of it before the merge. Parsed JSON or YAML and form data that you pass on as they
    are behave as before.
  - **These calls saved a row under a new key and are refused now**, beside an enum value or a record: a key
    that is taken; a key that does not convert, such as `"id" => ""` from an empty form field, or `41` for an
    `Int64` key; and `create(other.to_h)` for a model with an enum column, because the copy brings the key of
    the stored row. Leave the key out of these.
  - On PostgreSQL a given key does not move the sequence; see
    [A primary key you give](docs/crud.md#a-primary-key-you-give). `update` and `assign_attributes` of a saved
    record behave as before.
- #595: **Foreign key checks could stay off.** After `return` or `break` out of a
  `disable_referential_integrity` block, the checks were not switched on again: on SQLite and PostgreSQL
  until the open transaction ended, on MySQL for that connection, which went back to the pool. They are now
  switched on again, once, on every way out of the block.
  - One case remains, a fault in Crystal 1.22.3: inside another `disable_referential_integrity` block, leave
    the inner one with `next`. After `break` or `return` it can skip its switch, which the block around it,
    on the same connection, then makes at its own end.
  - **What can change for your app:** when the switch back fails at a `return` or `break`, its error is
    raised there, as after a block that reaches its end.
- #391: **Grant's SQLite engine now rolls back the transaction when a simple
  INSERT runs out of AUTOINCREMENT keys.** Previously, a later COMMIT could
  save earlier writes that SQLite discards. When SQLite gives the statement
  its own journal, only that statement is undone. Both paths still report
  `database or disk is full` (13). Direct callers of `Database#next_rowid`
  now receive `Grant::SQLiteEngine::DatabaseFull` at this limit, instead of
  `SQLError` with a floor and `LimitExceeded` without one. See [SQLite transaction recovery](docs/getting-started/database-setup.md#when-an-autoincrement-table-is-full).
- #583: **Grant's SQLite engine no longer removes the log of a database that took the place of its own**, on macOS and
  Linux. When another file stood at the database's path, `close` deleted the `-wal` and `-shm` files by that path, and
  rows another program had saved to the new file were lost. It now asks first, as C SQLite does, and leaves both files.
  - **What can change for your app:** a moved connection refuses to leave WAL mode or start a rollback journal,
    including for a backup or restore. It reports "attempt to write a readonly database" (extended code 1032,
    `SQLiteEngine::DatabaseMoved` in the engine). An empty database can still write its first table if a file
    stands at the original path, even a zero-byte file. Reads, WAL writes and checkpoints continue as before.
    Close the connection and reopen the path to use the replacement.
  - Windows is as before.
- #500, #507: **A SQLite table lost its triggers when a migration rebuilt it**, without an error. `change_column`,
  `change_column_default`, `remove_column`, `add_foreign_key` and every other call that rebuilds the table now
  keep its triggers, with the same text and in the same order. The same calls failed on a table that a view reads
  (`error in view v: no such table`); they work now, and the view stays. A rebuild outside a migration also puts
  `PRAGMA foreign_keys` back to what it was; until now it was always on afterward.
  On Grant's SQLite engine, `ALTER TABLE ... RENAME TO` with `PRAGMA legacy_alter_table` on now leaves views, the
  bodies of triggers and, with foreign keys off, `REFERENCES` as they are, as C SQLite does.
  With the setting on or off, it now renames the table in a trigger `ON main.posts` too, and in a table's own `CHECK` or
  index that writes `posts.column`; with the setting on, the latter stops the rename, as in C SQLite.
  - **What can change for your app:** a trigger or view that cannot work on the new table, for example because it
    names the removed column, stops the change with `Grant::Schema::InvalidDefinition`. The error names it, and
    nothing is changed. See
    [Triggers and views](docs/migrations.md#triggers-and-views-when-grant-rebuilds-a-sqlite-table).
  - **What can change for your app:** a connection with foreign keys off keeps them off after such a change. Run
    `PRAGMA foreign_keys = ON` yourself if your code relied on the change to switch them on.
  - **What to check in your app:** a trigger that an earlier migration removed this way does not come back by
    itself. Compare `SELECT name, tbl_name FROM sqlite_schema WHERE type = 'trigger'` with the triggers you
    created, and create the missing ones again.
- A MySQL schema load whose block raised reports that error also when the foreign key checks cannot be
  switched on again. Before, the error of the switch took its place.
- #668: An installed copy of Grant leaves out the folders that only its own development needs, such as `spec` and
  `docs`, once your Minecart reads `.minecart-exclude`. Older clients go on installing every file.
- Grant now uses [Beryl 0.2.14](https://github.com/amberframework/beryl/releases/tag/v0.2.14).
  Applications that pin Beryl directly should select the same version.
  The MySQL development driver is [0.22.2](https://github.com/crimson-knight/crystal-mysql/pull/24).
  The install checks use Agent Crystal 1.22.3-incremental-12 and Minecart 2025.11.25.14.

- #581: **Opening the same SQLite file after a crash could show uncommitted rows.**
  With a rollback journal, a program using Grant's SQLite engine could look like a
  live writer while it was starting recovery. Another program, including one using
  C SQLite, could then read a partly written file. Now one program restores the
  journal. A competing statement waits up to `busy_timeout` or returns
  `database is locked` (code 5). It can retry on the same connection.
- #617: Grant's own SQLite engine now syncs the folder of a `-wal` file at the first sync of that file,
  as C SQLite does. Before, a power cut could leave a new `-wal` file without its name, and with it
  lose every COMMIT stored there since it was created, also with `synchronous = FULL`. A folder that
  cannot be opened or synced is passed over. `synchronous = OFF` syncs neither. On Windows nothing changes.
- #606: **A SELECT left open across ROLLBACK could return changes that were undone.**
  Grant's SQLite engine now scans a table or index backward when it supplies the requested
  order. After rollback the scan continues from its last key in the restored data.
  A query that already sorted all its rows keeps those results, as in C SQLite.
- #172: **Background health checks can be turned off**, for an app with a local SQLite file or one whose
  servers are watched by another tool. `Grant.settings.health_checks_enabled = false` turns them off for
  every connection established after it (one with a `url_provider` reads the setting when it is first
  used), and `health_check: false` on `establish_connection`, or in the hash
  of `establish_connections`, for one connection. Both are on by default. `verify!` and the pool reaper work
  as before. See [Background health checks](docs/connection_pooling.md#background-health-checks). Thanks to
  @renich.
- `Grant::ConnectionRegistry.establish_connections` raises `Grant::DatabaseConfigurationError` for a value of
  the wrong type and establishes none of the hash's connections.
  - **What can change for your app:** such a value, for example `pool: {max_pool_size: "25"}`, was ignored
    until now, and the default was used. The error names the database and the key. A `nil` still counts as
    left out. A wrong or `nil` `adapter:` raised `TypeCastError` before when another entry had a right one,
    and did not compile when none had; both raise the new error now.
- #633: **A PostgreSQL decimal column could lose digits when it was read.** With 5, 6 or 7 decimal places (or any
  number above 4 that is not a multiple of 4), `0.1234` in a `NUMERIC(20,6)` column read as `0.12`, in `BigDecimal`,
  `Grant::Decimal128` and `Grant::Money` columns and in raw query results (`exec_query`, `select_value`). The stored
  value was right, and is now read in full.
  - **What to check in your app:** a number that was read this way and then saved, here or in another column,
    may be stored shortened.
- #238: `limit` and `offset` take a whole number, or text of decimal digits,
  from 0 through `Int64::MAX`. Anything else raises `ArgumentError` when the
  relation is built, and a loaded relation keeps its rows. An offset without a
  limit now works on SQLite and MySQL, in an association's scope too.
  - **What can change for your app:** a negative limit or offset and a float
    now raise. Before, SQLite read `limit(-1)` as "no limit", and `limit(2.7)`
    became 2. A number past `Int64::MAX` raises `ArgumentError`, no longer
    `OverflowError`. `first`, `take` and `last` raise `ArgumentError` for a
    negative count on every relation.
- #237: A query over several shards that orders by numbers, decimals, times or
  booleans returns the page that one table would return: `nulls:` and the
  database's own place for NULL are followed, `limit` and `offset` also hold for
  `count`, `exists?` and `last`, and rows that tie keep the order of the shards.
  Text is merged byte by byte, as before, so a page ordered by text matches one
  table only under a binary collation (see `docs/SHARDING.md`).
  - **What can change for your app:** over several shards, `order` with an SQL
    expression raises `Grant::Sharding::ScatterAggregateError` for records,
    `pluck` and `last`. So does a `distinct` query for records that is ordered by
    a column it does not select, or that has a `limit` or `offset` and does not
    select the shard key. `find_each`, `find_in_batches` and `sole` set a limit
    themselves, so they refuse such a `distinct` query too. Order by columns, and
    select those columns and the shard key. Without a `limit` or `offset`, a
    `distinct` query still returns a row that two shards hold twice.
- #257: A `merge` that a sharded relation refuses leaves that relation as it was.
- #337, #338: Counter updates take the smallest `Int32` and `Int64` change
  without overflowing, and a typed sum over a list cut into several statements
  returns every `Int64` total.
- #315: Mass assignment (`new`, `create`, `update`, `assign_attributes`) leaves a
  column alone when its input does not convert. Before, the column could take the
  value of the column before it, and a nilable column could lose the value it
  held. A column without a numericality validator now always gives the
  conversion's own message (`Invalid Int32: "abc"`); after a column of another
  type it was `Expected ... to be ... but got ...`.
- #309, #313, #328, #329: `RangeResolver` and `TimeRangeResolver` refuse an empty
  list of ranges, and `RangeResolver` also a range that starts after it ends or
  mixes text with integers. A key goes only to ranges of its own type; before,
  a text key could go to some shard of integer ranges.
  - **What can change for your app:** such ranges raise `ArgumentError` at
    startup, and such a key raises `ShardNotFoundError` when a record is saved.
    That includes integer keys against bounds written as text (`min: "1", max:
    "1000"`), which worked until now: write the bounds as `1_i64` and
    `1000_i64`. A query by such a key asks every shard.
- #325, #326, #331, #332: Query limits are checked before any SQL runs:
  every batch argument on a `none` relation, the names in `cursor:`, and an
  `in_clause_limit` below 1 for lists of key tuples. `second`, `third` and the
  other ordinal finders return nil past the largest offset instead of failing.
  - **What can change for your app:** the batch methods and `destroy_all` on a
    `none` relation raise `ArgumentError` for a raw ORDER BY such as
    `order("lower(name)")`, as they do on any other relation. Before, they did
    nothing.
- #330: Integer text too large for an integer column is reported as
  `:out_of_range`, also past `Int64`. Before, it was `:not_an_integer` or
  `:not_a_number`.
- #333: A test fixture whose id is not an `Int64` or a `UUID` is named with its
  file and label.
- #447: JSON from a scalar subquery stays JSON on Grant's SQLite engine.
  `json_set(doc, '$.tags', (SELECT json_group_array(name) FROM tags ...))`
  stored `{"tags":"[\"a\",\"b\"]"}`, a text in place of the array, with no
  error; it now stores `{"tags":["a","b"]}`. The same holds for JSON that
  passes through `nullif`, `min`, `max`, unary `+` or `CAST(... AS TEXT)`.
  - **As C SQLite does it:** a subquery with an aggregate and no GROUP BY,
    whatever else it holds; one that reads a single table without ORDER BY or
    GROUP BY; one without a FROM; and UNION ALL of these.
  - **Still text, as in 0.32.2:** a value from a subquery whose rows are sorted,
    joined or grouped, such as the latest comment by
    `ORDER BY created DESC LIMIT 1`. C gives JSON or text there, depending on
    the plan it picks.
  - **Also still text:** a value read from a table that has an index with an
    expression, a VIRTUAL column or a function in its WHERE, and these forms
    inside such an index or a VIRTUAL column (#538). No index needs a
    `REINDEX` for this change.
  - **To get JSON in every case**, put `json()` around the subquery:
    `json_object('last', json((SELECT ... ORDER BY created DESC LIMIT 1)))`.
    The value must be valid JSON.
  - Rows written earlier keep the text. Find them with
    `json_type(doc, '$.tags') = 'text'` and, where the text was meant as JSON,
    run `UPDATE posts SET doc = json_set(doc, '$.tags', json(doc ->> '$.tags'))`
    on those rows.
  - A STORED column that uses one of these forms keeps the text until its row
    is updated: `UPDATE posts SET doc = doc`, naming the column it reads,
    refreshes all. If the column is UNIQUE, do this before the app writes to
    the table: until then a duplicate of an old row is accepted, and the
    `UPDATE` then stops with "UNIQUE constraint failed". Delete one row of the
    pair and run it again.
  - A CHECK written around the old text refuses new rows, and updates of the
    columns it reads.
- #584: **A write refused because of one SQLite file kept the others locked.** On Grant's own SQLite engine, with a
  second file attached, a single write, `BEGIN IMMEDIATE` or `BEGIN EXCLUSIVE` that failed with `database is locked`
  because the attached file was busy left the main file locked. Other programs could not write to it until the same
  connection wrote again or closed. Now the refused statement gives back every lock it took, as the C library does.
  Inside a transaction the locks still belong to the transaction and stay until it ends.
  - **What can change for your app:** `busy_timeout` now also counts for an attached file: a write waits for it
    instead of failing at once, unless the transaction or another open statement has already read or written.
    `BEGIN EXCLUSIVE` now locks attached files as fully as the main one: with a rollback journal (not in WAL mode),
    it is refused while another program reads one of them, and keeps readers out while it is open. A `BEGIN IMMEDIATE`
    or `BEGIN EXCLUSIVE` that waited while another program changed the schema now succeeds. It failed with `database
    schema has changed` before.
- #513: **A transaction over two SQLite files could lose half of its changes.** On Grant's own SQLite engine,
  a COMMIT that changed the main file and an attached one stored the main file first. When another program
  was reading the attached file, COMMIT answered `database is locked`; a second COMMIT then reported success
  without the attached file's changes, and a ROLLBACK kept the main file's. Now COMMIT waits for the readers
  of every changed file, for one `busy_timeout` in all, before it writes any of them (in WAL mode there is
  nothing to wait for). Refused, it changes no file, and the next COMMIT or ROLLBACK acts on all of them. A
  single statement that changes both files, through a trigger, does the same. Attached files in WAL mode were
  not affected.
  - **What can change for your app:** after a COMMIT that fails because a file cannot be written (a full disk,
    `disk I/O error`), the transaction is over and undone, as with the C library. It stayed open before.
    `Model.transaction` needs no change. Code that sends `COMMIT` itself gets `cannot rollback - no
    transaction is active` from a ROLLBACK after such an error, and can start the next transaction at once.
    With two files in WAL mode whose second one cannot be written, the first one's change stays stored
    (#515), so running the whole transaction again applies that change twice.
  - One case remains: a crash or a storage error in the last step of a COMMIT over several files (#515).
- #580: **When storage refused a rollback, the refused rows could still be stored.** On Grant's own SQLite
  engine, a full or failing disk can refuse a COMMIT and then the rollback that undoes it. The transaction
  then stayed open: a second COMMIT could store the refused rows, over two files only the second file's, and
  other connections stayed locked out. Now the transaction is over, as with the C library: the refused rows
  are gone, another COMMIT answers `cannot commit - no transaction is active`, and other connections can
  read and write. The rollback journal stays beside the file, and the next access, here or in another
  program, rolls it back.
  - **What can change for your app:** a ROLLBACK that storage refuses answers with success now, and closing
    a connection no longer raises for it. While a SELECT on the main file is open, reading and writing that
    file give the storage error, such as `disk I/O error`, until the SELECT ends.
  - A rollback that storage refuses in WAL mode still raises and leaves the transaction open; a second
    ROLLBACK ends it.
- #373: **On SQLite, a query sent again after a schema change in the same transaction could use the old
  table.** On Grant's own SQLite engine this took a transaction, such as a migration, that ran a query, changed
  the schema and ran the same query again on that connection. Until COMMIT the query kept its old plan:
  `SELECT *` left out a new column or showed a renamed one under its old name, and after a table was dropped
  and created again it could return rows of another table, or "database disk image is malformed" for a sound
  file. A query first sent after the change kept the undone columns after ROLLBACK or ROLLBACK TO. Each query
  is now prepared again before its first step when its connection changed main, TEMP or an attached file. Once
  main gets a table with the name of an attached file's table, a query that gives the name alone reads the one
  in main, also inside the transaction; `aux.name` goes on naming the attached one. You need no change in your
  app.
- #550: On Grant's SQLite engine, restoring a backup into an open database
  (`Connection#dump`) no longer leaves other connections with the old contents.
  With a rollback journal, a connection that stayed open could keep its old
  pages, and its next write put old rows back over the restored ones, with no
  error and a clean `integrity_check`. In every journal mode, a statement
  prepared before the restore could use another table or column. The restored
  file now counts on from its own change counter and schema cookie, as in C. A
  restore into a connection that has a SELECT open between two rows is now
  refused with "destination database is in use", as in C; before, it went ahead. A connection that
  has the restored file attached (`ATTACH`) is not covered: it can still answer
  old rows or write into the wrong table (#489), and a statement can fail after
  `DETACH` and `ATTACH` (#505).
- #592: **On PostgreSQL a transaction could report success and store nothing.** When a statement failed inside
  a transaction and the app rescued its error, PostgreSQL had already given up the transaction, but the block
  (or `commit` on a manual transaction) returned normally and `after_commit` callbacks ran. It now rolls back,
  runs the `after_rollback` callbacks and raises the new `Grant::Transaction::AbortedError`. A `save` whose own
  callback rescues a failed statement raises it as well, and so do a `destroy` of a record with a
  `dependent: :destroy` association whose callback does that, and a transaction or a `destroy_all` in which
  `destroy` returned `false` because the database refused a statement. To keep the other work, run a statement
  that may fail in `transaction(requires_new: true)` and rescue its error outside that block. SQLite is
  unchanged; for a deadlock on MySQL see #627.
- #627: **On MySQL a transaction that rescued a deadlock went on without a transaction.** MySQL rolls back the
  whole transaction at a deadlock, savepoints included. A block that rescued the error stored each later
  statement on its own, lost the earlier ones and reported success. Now every further statement of that
  transaction raises `Grant::StatementInvalid` and is not sent, and the end of the block (or `commit` on a
  manual transaction) runs the `after_rollback` callbacks and raises `Grant::Transaction::AbortedError`. A lock
  wait timeout (error 1205) and a full lock table (error 1206) do the same when the server rolled the
  transaction back; for the timeout that takes `innodb_rollback_on_timeout=ON`.
  Let the error leave the outermost block, then run the whole block again. See
  [Deadlocks](docs/LOCKING_AND_TRANSACTIONS.md#deadlocks).
  - **What can change for your app:** a deadlock inside `requires_new`, `save`, `update!`, `create!` or
    `destroy!` now arrives as `Grant::Deadlocked`. Before, it was `Grant::StatementInvalid` with "SAVEPOINT does
    not exist", or `Grant::RecordNotDestroyed`. `destroy` inside a transaction raises it instead of returning
    `false`. PostgreSQL and SQLite are unchanged.
- #643: **A rollback to a savepoint could keep changes in one SQLite file.** On Grant's own SQLite engine, with a
  second file attached, a write inside a savepoint could be refused with `database is locked` because the attached
  file was busy. The transaction stayed open, but `ROLLBACK TO` then kept what the later writes had changed, and
  COMMIT stored it. Now `ROLLBACK TO` gives every file what it held when the savepoint was opened, as the C library
  does. It also keeps the lock of every file: before, with a rollback journal, it gave up the lock of a file whose
  first write came after the savepoint, and another program could take that file.
  - **What can change for your app:** a nested `Model.transaction(requires_new: true)` that rolls back after such a
    refused write now undoes all of its changes. Code that sends its own `SAVEPOINT` and `ROLLBACK TO` gets the same.
    Apps that use one SQLite file were not affected.
- #603: **A steady stream of readers could keep a writer waiting for good.** On Grant's own SQLite engine, with
  a rollback journal, a COMMIT that found readers answered `database is locked`, and new readers of its own
  process could still start. Now it keeps new readers out, as the C library does: those that are there finish,
  and the COMMIT goes through once the last one has ended. ROLLBACK, or closing the connection, lets new
  readers in. On macOS and Linux another program that is reading can still start more readers, as with the C
  library.
  `BEGIN EXCLUSIVE` keeps new readers out in the same way while it waits, and beside an open SELECT of its own
  connection it now waits up to `busy_timeout` instead of failing at once. Files in WAL mode, the default for
  a connection of an app, behave as before.
  - **What can change for your app:** a query that starts while a COMMIT waits for readers now waits too, up to
    its `busy_timeout` (5 seconds by default), and then fails with `database is locked`. Code that sends
    `COMMIT` itself and gets `database is locked` must send COMMIT again or ROLLBACK; until then it keeps new
    readers out. `Model.transaction` sends that ROLLBACK itself. A transaction that changes more pages than its
    cache holds while others read keeps new readers out from then on, until it ends, even before its COMMIT.
- #299, #301, #311, #327: Connection settings that cannot work are refused when
  they are set. `pool_size` below 1, a negative `initial_pool_size` and a
  negative `statement_limit` raise `ArgumentError`. Before, a pool of 0 had no
  cap, a negative one never connected, and a negative `statement_limit` left the
  statement cache without a bound. A negative `max_pool_size` or
  `initial_pool_size` in a connection URL now falls back to Grant's default.
  Replica weights may add up to more than `Int32::MAX`.
  - **What can change for your app:** these settings stop it at startup now, with
    a message that names the setting: `pool_size: 0`, also for an in-memory
    database, where it had no effect; `max_pool_size: 0` in the `pool:` of
    `establish_connections`; `initial_pool_size: -1`, which opened no connection
    up front; and a negative `statement_limit`. In a database file, `pool: 0` or
    a negative `pool:` raises `Grant::DatabaseConfigurationError` with the name
    of the entry. Give a real pool size, `initial_pool_size: 0` to open none up
    front, or `statement_limit: 0` to turn the cache off.
  - `initial_pool_size=-1` in a URL opened no connection up front; now it opens
    Grant's default of 2. Write `initial_pool_size=0` to open none.
- #310: A refused list of encryption keys leaves the keys in use as they were.
  Before, the older keys were already replaced.
- #621: **Closing a connection pool now closes every connection in it.** Of the connections in a pool, every
  other one stayed open on the server, or kept its SQLite file open: of 4, only 2 were closed. This
  happened in every Grant release up to 0.32.5, on SQLite, PostgreSQL and MySQL, whenever a pool held 2
  connections or more at that moment:
  - `disconnect!` and `reconnect!` on an adapter or a `Grant::ConnectionPool`, and `disconnect!` on a model;
  - `Grant::ConnectionRegistry.remove_connection`, `disconnect_all!` and `clear_all`, `remove_connection` on
    a model, and `establish_connection` for a connection that exists already;
  - `close` on a `DB::Database` your app opened itself. This one is crystal-db's, also in 0.15.0.
- **What can change for your app:** a connection that is in use while its pool is closed now finishes its work,
  also an open transaction, and closes when it is released. Before, the first, third and fifth connection of
  the pool were closed at once, also in the middle of a transaction, and the others stayed open. To
  end work that hangs, close its connection yourself; closing the pool leaves it open.
- Code that waits for a connection of a full pool gets a new one as soon as the pool is closed. Before, it
  could wait until the checkout timeout although there was room. After any of the calls above except `close`
  on your own `DB::Database`, that connection closes when it is released; your own `DB::Database` keeps it for
  later use.
- When closing one connection raises, the others are now closed first, and then the first error is raised.
  Before, the error ended the close and the rest stayed open.
- #185: **A replaced or removed connection stays closed when a health check was at work.** The check opened
  the old pool again, and nothing closed it. This holds for `establish_connection` over an existing
  connection, `remove_connection` and `clear_all`. See
  [Inspecting and tearing down](docs/connection_pooling.md#inspecting-and-tearing-down). Thanks to @renich.
  - **What can change for your app:** when closing the old pool raises, these three methods log a warning
    that names the connection, and go on. Before, they raised the error although the registry had already
    changed, and `clear_all` left the pools after that one open. `disconnect!` and `disconnect_all!` still
    raise it.

## 0.32.5 (2026-12-25)

This release repairs `return` and `break` in transaction blocks, which could lose saved rows on every
database (#589), lets PostgreSQL take lists of any length in more queries (#552), and works with
crystal-mysql 0.22.1.

**On MySQL, update Grant to 0.32.5 before crystal-mysql to 0.22.1, or both together.** An older Grant with
crystal-mysql 0.22.1 raises a plain `Grant::StatementInvalid` for a duplicate key, a deadlock and every
other MySQL error it used to tell apart, so a `rescue Grant::RecordNotUnique` is no longer reached.

Minimum Crystal: 1.19.0

- #589: **Saved rows could be lost after `return` or `break`.** Leaving a `transaction` or `with_lock`
  block with `return` or `break` left the transaction open: nothing was committed, later saves on the same
  fiber went into that transaction as well, and all of them were undone when its connection closed. Leaving
  the block this way now commits, runs the `after_commit` callbacks and gives the connection back, the
  same as reaching the end of the block or leaving it with `next`. crystal-db's own `transaction` and Active
  Record since 7.1 do the same. An exception still rolls back, also one raised by an `ensure` in the block
  after `return` or `break`. To leave early and undo the work, raise `Grant::Transaction::Rollback.new`.
  One case remains, a fault in Crystal 1.22.3, for a block that holds a transaction, a savepoint, a
  connection or an advisory lock (`transaction`, `with_lock`, `savepoint`, `with_connection`,
  `with_advisory_lock`, `SchemaTenant.with`). Inside another such block, also with a loop or a yielding
  method in between, leave the inner one with `next`. After `break` or `return` it can stay open: later saves
  on that fiber are then lost, or its connection or lock stays taken.
- A single block (not one inside another) left with `return` or `break` gives its connection back once, also when an `after_commit` callback
  or an `ensure` further out raises. It was given back twice, so two fibers could share one connection. The
  same repair is in `with_connection`, `Grant::AdvisoryLock.synchronize`, `Grant::SchemaTenant.with` and the
  SQLite table rebuild of a schema change.
- After `return` or `break`, a failed COMMIT or RELEASE SAVEPOINT reaches the caller also when a `rescue` in
  the block takes the error. After a failed COMMIT that `rescue`, and any `ensure` in the block, runs outside
  the transaction.
- `Grant::Transaction::Rollback` raised by an `after_commit` callback reaches the caller after `return` or
  `break` too, as it does at the end of the block.
- Leave a `disable_referential_integrity` block with `next`, not `return` or `break`: after those the checks
  stay off, on SQLite and PostgreSQL until the open transaction ends, on MySQL for that connection.
- An `ensure` in a method with nested transaction blocks could run too early, before the code after the
  outer block, and then a second time. It now runs once, at the end.
- When COMMIT or RELEASE SAVEPOINT fails and the rollback after it fails too, the caller now gets the first
  error, and the second one is logged. `after_rollback` callbacks after an exception now run once the
  connection is back in the pool, like `after_commit` callbacks.
- #552: On PostgreSQL, a long list of integers, texts or UUIDs that has to stay
  in one statement now travels as one array, `"id" = ANY($1)`, and so does a list
  for a `Grant::Decimal128` or `Grant::Money` column, exactly. Reads ordered by a
  column that is not a number (`where(id: ids).order(created_at: :desc)`),
  grouped and `DISTINCT` reads, `count`, `sum`, `avg`, `min`, `max`, `pluck`,
  `update_all(name: value)` and preloads over text or UUID keys work with a list
  of any length. Since 0.32.0 they raised `ArgumentError` above 32,767 values.
  SQLite and MySQL keep their limits. So does PostgreSQL for a list of times,
  floats, booleans or `BigDecimal`s, for a list of decimals over a column you name
  with its table (`"items.price"`), and for any list over an array column, over an
  encrypted attribute of a joined table, over a column with a converter of your
  own, or over a joined table without a model. A sharded model does the same on
  its PostgreSQL shards, where its `ids` raised a syntax error for a list above
  `Grant.settings.in_clause_limit`.
  - **What can change for your app:** a `rescue ArgumentError` around such a query
    is no longer reached on PostgreSQL.
- **crystal-mysql 0.22.1.** Its server messages start with their number (`Error 1062: Duplicate entry ...`),
  and Grant now goes by that number: `Grant::RecordNotUnique`, `InvalidForeignKey`, `NotNullViolation`,
  `ValueTooLong`, `Deadlocked`, `LockWaitTimeout`, `StatementTimeout`, `QueryCanceled`, `ReadOnlyError` and
  `NoDatabaseError`, also on a server that answers in another language. With crystal-mysql 0.22.0 they work as
  before. Grant's CI runs with 0.22.1 only; the error translation with 0.22.0 was tested by hand.
  - **What can change for your app with crystal-mysql 0.22.1:** an error's `message` has the number in front.
    A query that the server ends partway through its rows now raises, where the read waited forever.
    A row whose first byte is `0xFE` is read as data, where it ended the results early, so a query may now
    return rows that 0.22.0 dropped.

## 0.32.4 (2026-12-23)

This release repairs a fault that can damage a SQLite file and lose saved rows when two programs share it
through Grant's own SQLite engine (#571). It also fixes faults in foreign keys on that engine, which could
store a row without its parent, or change references when a table is dropped, without an error. Apps on
PostgreSQL or MySQL, and SQLite files that only programs with the C SQLite library use, are not affected,
apart from the WAL-reset bug below, which C SQLite has itself: update libsqlite3 to 3.51.3 or later for
that one.
0.32.3 was never published.
In this text, "C" is the original SQLite library, which is written
in C. The release notes on GitHub list what to check before the upgrade, and the known bugs with a way
around each.

Minimum Crystal: 1.19.0

- #571: **Saved rows could be lost and the database file damaged** when two or
  more connections or programs used one SQLite file through Grant's own engine.
  Several processes of one app count as several programs (Amber starts them when
  `server.process_count` is above 1). So do several threads of one program, built
  with `-Dpreview_mt` or, from Crystal 1.21 on, using a parallel
  `Fiber::ExecutionContext`. By the code, 0.27.0 through 0.32.2 have the fault. This release ends the causes
  found below. **Stop every program that uses the file, move them all to this
  release, and only then start them again:** an older version beside it can still
  damage the file. Check each database file with the `PRAGMA integrity_check` of
  the `sqlite3` program. Rows lost before do not come back, and `ok` does not
  prove that every row is there, so compare with what your app knows as well.
  - In WAL mode, a connection that opened while another one was closing and one was
    rebuilding the log's index could go on without the log. Its rows went into the
    database file behind the log's back, the log then hid them, and the next
    checkpoint copied over them. Rows went missing, an index no longer matched its
    table, or the file could no longer be opened at all. Such a connection could also
    miss rows that others had saved. Now a connection asks at every read whether the
    database has a log and stays with it, as C SQLite does, and a write that would go
    around a log is refused before it changes anything.
  - Opening a file that another connection had created a moment before could empty
    it: the database, its `-wal` file or a journal. The engine now opens a file in one
    step that creates it or leaves its content alone.
  - After a read that was refused with "database is locked", or a write that could not
    map the log's index, a connection could go on with old rows and write over a row
    another one had saved. It now reads the database again.
  - In WAL mode, when a write in a transaction found that another connection had saved
    and then could not read the first page again, the connection took the database for
    empty: `CREATE TABLE` and COMMIT in that transaction replaced the whole database.
    It now reads the page again, and makes a first page only in a file that is empty.
  - In WAL mode, a write whose rows were saved answered with an error when the automatic
    checkpoint after it failed, for example on a full disk, so an app that tried again
    saved them twice. It now answers that they are saved.
  - These entries name the storage errors they repair, and no others. On a disk that is
    full or failing, other faults may be left: keep a backup on another disk.
  - In WAL mode, when one connection checkpointed at the moment another started the log
    over, later checkpoints could leave out part of the new log, and rows were lost. It
    takes a very rare moment. C SQLite has the same fault through 3.51.2
    ([the WAL-reset bug](https://sqlite.org/wal.html#walresetbug)). Grant now has the
    check C got in 3.51.3. A program with an older libsqlite3 on the same file can still
    cause it.
  - In WAL mode, a program built with several threads could crash with "Invalid memory
    access", or read a wrong value from the log's index, once the log grew long (about
    12,000 pages): one connection read the list of the index's mapped parts while
    another one, on another thread, made that list longer.
    Each connection now keeps a list of its own.
  - On macOS and Linux, a database opened through a symbolic link to the file kept
    its `-wal` and `-journal` files beside the link, so a program that opened the
    file itself did not see them, and rows were lost. Both now lie beside the file,
    as with C SQLite. On Windows neither Grant nor C SQLite follows the link: open
    the database by the same path in every program there.
    **If an older version left such a file beside a link,** Grant refuses to open the
    database, names both files and says how to bring the rows over. A program that is
    started with the path of the file itself cannot see that leftover: look for
    `-wal` and `-journal` files beside your links before you update.
  - An app that opened the database file by itself while it also had it open through
    Grant, for example to copy it for a backup, lost its locks on the file without
    notice (a rule of POSIX, so on macOS and Linux). A second Grant program that closed
    then deleted the log under the app, and rows were lost. In this and later versions a
    closing connection also asks for the lock on the `-shm` file, as C SQLite does since
    3.51.0, and leaves the log to the app. An older version of Grant beside it, or a
    program with an older libsqlite3, still takes the log away.
    Grant's own `restore_from_file` no longer drops the app's locks. Still, do
    not copy or open the file of a running app: a plain copy can hold half a
    transaction, and with `journal_mode=delete` it lets another program write in the
    middle of the app's transaction, as with C SQLite.
    A file with two names (a hard link) stays unsafe in every journal mode, as in
    0.32.2: use one path for it in every program.
  - Closing a connection releases its lock also when the last copy of the log into
    the file fails. Before, every other program got "database is locked" until this
    one ended.
  - A connection that is refused because `journal_mode=delete` in its URL meets a file
    that another connection has open, because the disk is full, or because the folder
    takes no new file, now lets go of the file. It kept its lock, so an
    app could shut itself out until it was restarted. The error also says why:
    `Could not connect to ...: database is locked`.
  - **What can change for your app after a file error:** a statement on Grant's engine
    that meets a full disk, a failed read or write, a file that takes no writes or one
    that cannot be opened now fails with the code and message C SQLite gives
    (`database or disk is full`, `disk I/O error`, `attempt to write a readonly
    database`, `unable to open database file`).
    Code that uses `DB` directly gets a `Grant::SQLite3::Exception`, where it got an
    `IO::Error` or a `File::Error`. Through a model or the adapter, an app got the same
    two inside a transaction, and `Grant::ConnectionFailed` outside one. It now gets
    `Grant::StatementInvalid` for the first two, `Grant::Transaction::ReadOnlyError`
    for the third and `Grant::NoDatabaseError` for the fourth, and a plain read is not
    tried a second time. If your app rescues the old class, change its rescue.
    One error differs from C: when the log's index cannot be mapped or extended, the
    code is 1, where C gives 10.
  - A program that keeps one connection open while others open and close no longer
    collects open files until it gets "Too many open files".
  - #361: Closing a connection also closes the files it had attached with `ATTACH`,
    and an `ATTACH` that is refused closes its file at once.
- #497, #355: `DROP TABLE` of a table that refers to itself now reads each row
  again before it deletes it, as C SQLite does. Previously, when such a table was
  rebuilt by hand in a transaction with `foreign_keys` ON (new table, copy,
  `DROP`, rename), a reference that the `DROP` had set to NULL could hide another
  row that still waited for its parent, and COMMIT succeeded. Now COMMIT is
  refused while a row waits, as in C. The `DROP` itself still sets references to
  NULL or deletes rows, copied ones too, and COMMIT succeeds when no row waits:
  turn the keys off before `BEGIN`. And `DROP TABLE` could fail with a false
  `database disk image is malformed` when the key has `ON DELETE CASCADE`; the
  file was sound. Now it runs, and with the keys on it deletes the copied rows of
  such a rebuild too, as in C.
- #353, #465, #355: `DROP TABLE` with `foreign_keys` ON now fires the triggers of
  the rows its foreign key actions delete or update in other tables, as C SQLite
  does. It fired none. So a child table's trigger that raises, or that names a
  missing table, can now refuse the `DROP`, and then nothing is dropped. (If no
  child row refers to the table, a trigger that names a missing table still does
  not refuse it, where C does: #465 stays open for that.) The
  triggers of the dropped table itself still do not fire for the rows `DROP TABLE`
  deletes. A `Grant::Schema` migration runs with the keys off, so nothing changes
  there. The keys can be on in a migration with `disable_ddl_transaction!`, or in
  one that `bin/micrate` runs with `foreign_keys` in its `DATABASE_URL`.
- #491, #413: With `foreign_keys` on, Grant's SQLite engine no longer
  stores a new row without its parent because an old one was repaired in the same
  statement or transaction. It used to keep a sum of violations, as C SQLite
  does, and each repaired row hid a new one. Now it remembers the rows
  themselves and looks up their parents when the statement or the transaction
  ends. The same goes for a DELETE that fails halfway through its `ON DELETE
  CASCADE` with a runtime error in a trigger, inside a transaction (#490, still
  open): it can keep what it had done, as in C, but COMMIT is now refused while
  that leaves a row without its parent. Roll back after such an error.
  - **What can change for your app:** a COMMIT that only repaired old rows now
    succeeds, where 0.32.2 refused it. A DELETE or UPDATE of a parent finds its
    children by the same rule as an INSERT finds the parent. If the two columns
    have different types, it can therefore act on other children than C does. So
    it can for a child written as `REFERENCES p`, without a column, if the index
    of p's primary key has another collation than its column, as in
    `CREATE TABLE p(a TEXT, PRIMARY KEY(a COLLATE NOCASE))`. If only that index
    ignores case, a row can now name its own key in another case. An `ON UPDATE` action compares
    the old and the new key by the collation of the key's index as well. If only
    the parent's column ignores case, changing the case of a key now runs the
    action, where C stores a row without its parent.
  - **If your file already holds rows without a parent**, four changes to them
    are now refused, by the statement or by COMMIT, where 0.32.2 could accept
    them beside another row that waits or was repaired: to insert the missing
    parent and delete it again; to delete such a row and insert it again; the
    same through `INSERT OR REPLACE`, or through an `UPDATE OR REPLACE` of
    another row that takes its place; and to give it another missing reference.
    An UPDATE that writes back the same missing reference is accepted now, where
    0.32.2 refused it. `PRAGMA foreign_key_check` lists these rows of the main
    file.
  - **If you rebuild a table by hand in a transaction with `foreign_keys` on** (new
    table, copy, `DROP`, rename) while its child rows wait for COMMIT, COMMIT can
    now be refused where 0.32.2 accepted it: the RENAME by itself gives the
    waiting rows no parent. Turn the keys off before `BEGIN`; the release
    notes describe a safe way.
  - **Memory:** rows that wait for their parent until COMMIT (`DEFERRABLE
    INITIALLY DEFERRED`, or `PRAGMA defer_foreign_keys = ON`) now take memory,
    once for each foreign key. In our Linux test, a million of them took about
    60 MB more, inserted 1,000 at a time, and about 200 MB more as one statement or
    after a SAVEPOINT. Long keys take more. Load parents before their children to
    avoid it.
  - **While checks are put off** (keys that are `INITIALLY DEFERRED`, or `PRAGMA
    defer_foreign_keys = ON`), for keys with the default `NO ACTION`:
    - You can drop a parent table and then its child table in one transaction.
      0.32.2 failed with `no such table`.
    - After a rebuild by hand, COMMIT succeeds once no row waits any more: each one
      was deleted, or its reference was set to NULL or to a parent that exists. C
      and 0.32.2 refuse that.
    - After `PRAGMA defer_foreign_keys = OFF`, COMMIT is refused only for a row that
      this transaction left without its parent, also one that was there before.
      A row that had no parent before the transaction, and that it left as it
      was, no longer counts; in 0.32.2 it could.
    - The RELEASE of the SAVEPOINT that began a transaction makes the same check as
      COMMIT.
  - **Counts:** if a new row waits for its parent and an old row without one was
    deleted in the same transaction, `DROP TABLE` of a table with a deferred key,
    to which no table refers, now counts its rows. In the example of #382, section
    9.10, `changes()` is 2 and `total_changes()` is 7. In 0.32.2 and C they are 0
    and 5.

## 0.32.2 (2026-12-22)

This release fixes faults in Grant's own SQLite engine that could lose rows, store duplicate rows
or store wrong values. **If your app uses SQLite through Grant's engine, upgrade now, and check your
database files before the app starts again.** In this text, "C" is the original SQLite library, which
is written in C.

**Who is affected:** apps that `require "grant/adapter/sqlite/grant_engine"`. New SQLite apps made
by amber_cli 2.0.19 to 2.0.28 do, in `config/database.cr`. Apps on the C SQLite library
(`require "grant/adapter/sqlite"`), PostgreSQL or MySQL are not affected.

### What to do

1. **Stop the app and copy each database file**, with any `-wal` and `-journal` file beside it. Copy
   the files into an empty folder and keep their names, because `app.db-wal` belongs to `app.db` by its
   name. Without its `-wal` file, a copy can lack your latest rows and still pass every check. Keep
   the original, and do every later step on the copy in that folder.
2. Move to Grant 0.32.2: pin it, run `minecart update grant` and build the app, but do not start it.
3. Check the copy with the `sqlite3` program. Here the folder is `check`:

   ```sh
   ls -l check/app.db && sqlite3 check/app.db "PRAGMA integrity_check(1000000); PRAGMA foreign_key_check;"
   ```

   Keep the number: without it the check stops after 100 lines and can leave out the one that matters.
   Use that program, because Grant's own `PRAGMA integrity_check` misses some of this damage
   (#384, still open). A clean check does not prove that no row was lost.
4. If the check printed anything but `ok`, use the tested repair steps in
   [Check and repair a SQLite file](docs/migration/check-and-repair-sqlite-files.md). The
   [release notes](https://github.com/crimson-knight/grant/releases/tag/v0.32.2) have them too. Do that
   before you run `REINDEX`, which can erase the last trace of a lost row.
   - A line such as `settings|20|teams|0` counts too, even below an `ok`: row 20 of `settings` has no
     parent in `teams`. Repair every such row before the app starts (section 6), because a new one can
     hide behind it (#491). If you repair with foreign keys on, do it by itself, not in a transaction
     that also stores other rows.
5. Look for an index written as `ON users('email')`, with the column in single quotes. It needs
   `REINDEX` before the app starts on the new version. Grant's `add_index :users, :email` never
   writes one; your own SQL can.
   - Until you do, 0.32.2 can miss rows when it searches through that index, without an error. In our
     test on a file from 0.32.1, a SELECT and an UPDATE by email found no row, a list sorted by email
     showed the word `email` in every row, and a DELETE failed with "database disk image is
     malformed".
   - Run `REINDEX` with 0.32.2 or the `sqlite3` program. In 0.27.0 through 0.32.1 it does nothing and
     gives no error.
   - An old index on a column that does not exist, such as `ON users('zz')`, needs `DROP INDEX`. Until
     then `REINDEX` and every write to that table fail with "no such column: zz".
6. For each file: move the original away together with its old `-wal`, `-shm` and `-journal` files, put the
   checked copy in its place, with any `-wal` file beside it, and start the app. An old `-wal` file
   left there would be read into the new file.

**An exception to step 3:** for an index made by `add_index :users, "email COLLATE NOCASE"`, the
`sqlite3` program reports errors such as `row 1 missing from index idx_email`. Your rows are not
damaged. Do not run the `sqlite3` program's `REINDEX` on such a file while Grant uses it: a DELETE
in Grant can then fail with "database disk image is malformed". This is still open
(#455).

### Lost or duplicated rows

Check every file that Grant's engine wrote with 0.27.0, its first release, through 0.32.1.

- **Lost rows (#351), in 0.27.0 through 0.32.1:** a DELETE inside a transaction that failed with
  `datatype mismatch`, because a child table has an `ON DELETE SET NULL` key on its
  `INTEGER PRIMARY KEY`, still deleted the parent row, and COMMIT kept the loss.
- **Duplicate or overwritten rows (#352), in 0.27.0 through 0.32.1:** `INSERT OR REPLACE` or
  `UPDATE OR REPLACE` stored two rows with one key, or wrote over another row, when a delete trigger
  or foreign key action set off by the replaced row wrote to the same table.

### Wrong values

- **Index on a quoted column (#428), in 0.27.0 through 0.32.1:** `CREATE INDEX i ON users('email')`
  indexed the word `email` instead of the column. With a UNIQUE index, `INSERT OR REPLACE` deleted an
  unrelated row and `INSERT OR IGNORE` dropped the new one.
- **Upserts that read the new key (#390), in 0.27.0 through 0.32.1:** `DO UPDATE SET b = excluded.id`
  stored the existing row's key. Rows stored that way keep the wrong value, and no check finds them,
  so compare them with their source. This covers `excluded.<key>` and `excluded.rowid`.
- **Subqueries in a write (#392):** an upsert, or an UPDATE of a table with a trigger or a foreign
  key action, could miss rows its own statement had just written, and store a wrong value.
- **Upserts with several ON CONFLICT clauses (#444):** the wrong clause could run.
- **Recursive queries (#402):** a recursive CTE that reads the row around it reused the first row's
  result for every row.
- **Aggregates in a SET list (#411):** `SET b = (SELECT sum(t.a) FROM u)` stored one wrong value. It is
  now refused, as in C SQLite.

### Fixed as well

- **Rows without a parent (#421, #422), in 0.32.1:** with `foreign_keys` on, a REPLACE, also one
  declared in the table as `ON CONFLICT REPLACE`, could store a row whose parent does not exist. It is
  now refused. The check in step 3 lists such rows that are already in your file, and the repair steps
  show how to keep them.
- **Foreign keys:** #375 (`RAISE(IGNORE)` in a child's trigger ended the whole action), #383 (a DELETE
  whose trigger rewrites the row passed the check), #381 (a statement that ended with FAIL could
  commit violations), and #155, #253, #255, #259, #260, #264 to #268, #273, #274, #275 and #350.
- **Queries:** #412 (a subquery's ORDER BY, GROUP BY and LIMIT accepted the outer query's columns)
  and #425 (EXISTS with an aggregate in its ORDER BY was refused). `printf()` and `format()` work
  now (#235).
- **A SELECT read row by row** while its own connection writes to the table goes on as in C. A query
  that sorts or groups first still returns the rows from before the write (#374).
- **File layout:** #159, #160, #166, #220, #225, #226, #227, #228, #250 and #254 give the same bytes
  as C SQLite, and `REINDEX` rebuilds indexes; in 0.32.1 and earlier it did nothing.
- **Our own tests:** #354 and #377.

### Before you upgrade

These can change what a working app does:

- A REPLACE whose trigger or foreign key action puts a conflicting row back now fails with
  `UNIQUE constraint failed`, where it used to store the duplicate.
- `excluded.name = 'abc'` in an upsert no longer uses the column's NOCASE collation, as in C.
- More statements that break a foreign key are refused with `FOREIGN KEY constraint failed`. Most of
  them C refuses too; "Differences from C SQLite" below names examples of the others. A foreign key
  without a matching parent key fails when the statement is prepared.
- A statement waits for a lock for one `busy_timeout` per step, where it could wait about three (#216).
- DROP TABLE and DROP INDEX are refused with "database table is locked" while the same connection
  still has a SELECT open. Read or close the result set first.
- `PRAGMA query_only`, `max_page_count`, `secure_delete` and `case_sensitive_like` now take effect.
- On macOS the engine starts with upstream SQLite's defaults, not Apple's: a smaller page cache, and
  no `F_FULLFSYNC` at checkpoints. `PRAGMA checkpoint_fullfsync = ON` turns that sync on.
- For every database: `in_chunks(of:)` no longer takes an `Int64`; pass a `UInt32` or an `Int32`.
  A join you asked for yourself now stays after `unscope(:eager_load)`, so such a query can return
  an owner more than once; add `distinct` to keep one (#236).
- Inside a transaction, a plain INSERT, a DELETE and an UPDATE of a UNIQUE column take about 13 to
  16% longer than in 0.32.1, less than half a millionth of a second per row (#472). An `INSERT OR
  REPLACE` into a table that refers to itself with `ON DELETE SET NULL` takes about 30% longer, 0.6
  millionths, mostly because Grant now looks up the parent. Replacing rows of a table that another
  table refers to takes about 36% longer, 1.6 millionths, because Grant now checks the keys again
  (#352). An UPDATE of a plain column is about 31% faster and an upsert about 47%. An INSERT with
  its own COMMIT takes as long as before.
- An `UPDATE OR REPLACE` that sets a referenced key of a row without a parent, or sets that row's
  own foreign key to a value without a parent, in a table that refers to itself with `ON DELETE SET
  NULL`, is now refused, as the plain UPDATE already was (#382).
- A REAL column that refers to a TEXT column now looks for the parent `'5.0'` when it holds 5, as C does
  (#503). 0.32.1 looked for `'5'` and stored such a row, although it has no parent; it is now refused.
  The check in step 3 lists the rows that are already in your file. Give both columns the same type.
  That also avoids `ON DELETE` and `ON UPDATE` actions between such columns, which can still differ from
  C (#413).
- Under `ON DELETE RESTRICT`, a REPLACE that removes a parent row together with the row that refers to it
  can now be refused, as in C; 0.32.1 accepted it in some cases. With the default, `NO ACTION`, it is still
  accepted.
- Under `ON DELETE RESTRICT`, an INSERT with an upsert clause that conflicts with one key declared
  `ON CONFLICT REPLACE` and another declared `ON CONFLICT IGNORE` can now be refused, as in C, where 0.32.1
  skipped the row. With `PRAGMA recursive_triggers = ON`, the same goes for a REPLACE when a `BEFORE DELETE`
  trigger with `RAISE(IGNORE)` keeps another row that it would remove.

### Known bugs, with a way around each

They are in this release and planned for a later one.

**The safe way to change a table or an index.** Use it to rebuild or rename anything, to drop a column and to repair an index,
by hand or with a migration tool, in the main file or in one that your app attaches.

1. Stop every program that uses the file, and copy it as in step 1 of "What to do".
2. Open the copy by itself, not attached, on a new connection without TEMP tables; point a migration tool's
   database URL at it. The SQL in the entries below looks only at the main file.
3. Turn the foreign keys off with `PRAGMA foreign_keys = OFF` before `BEGIN`; after it, the PRAGMA does nothing. A
   `Grant::Schema` migration and the SQL files it runs do this for you, except without a transaction
   (`disable_ddl_transaction!`, `-- +micrate NoTransaction`). For `bin/micrate`, leave `foreign_keys` out of its
   `DATABASE_URL` (#501).
4. Make the change, and create again each index and trigger that it removed.
5. Close the connection and open the copy by itself again. Compare the rows of every table and `SELECT name, sql FROM
   sqlite_schema` with the original. Run `PRAGMA foreign_key_check`: each line is a row without its parent. It gives no
   error, so a migration does not stop for it.

**If a step fails, or you find a line or a difference that you did not intend, throw the copy away. The original is
unchanged.** Otherwise put the copy in place as in step 6 there.

- **Nested JSON from a subquery is stored as quoted text (#447).** Where the value is always JSON,
  wrap it in `json(...)`:
  `json_set(doc, '$.tags', json((SELECT json_group_array(name) FROM tags)))`.
- **`rename_column` can break a view or change what it reads (#448).** It also renames another table's
  column of the same name, or the table itself: `SELECT status FROM status` becomes
  `SELECT state FROM state`. Rename in the safe way. Drop each view that has changed, and create it and its triggers again
  from their old SQL, with only the intended names changed.
- **`rename_column` can change more than the column, without an error (#450, #474, #519).** In CHECKs, defaults in
  parentheses, generated columns, views, and partial and expression indexes, it also changes:

  - text in single quotes that equals the old name: with `CHECK(channel IN ('email', 'sms'))`,
    `rename_column(:t, :email, :mail)` makes it `channel IN ("mail", 'sms')`, which compares with the column `mail`;
  - a table's name, an operator or a type that equals the old name, such as `status.b` in a table `status` with a
    column `status`;
  - text in double quotes that equals the **new** name: `WHERE kind <> "mail"` then means the new column, and a UNIQUE
    index covers other rows. This one is on both SQLite adapters, the others on Grant's own engine.

  After that, writes to the table can fail, or C cannot open the file. Before a
  rename, look for both names, here `email` and `mail`:

  ```sql
  SELECT name, sql FROM sqlite_schema WHERE sql LIKE '%email%' OR sql LIKE '%"mail"%';
  ```

  If the SQL shows one of them in such a place, postpone the rename until this is fixed.
- **Dropping a column that another column's CHECK uses**
  ([#473](https://github.com/crimson-knight/grant/issues/473)). This is in 0.32.1 through this release. With
  `b INT CHECK(b > a)`, Grant's own SQLite engine lets you drop `a`: with
  `ALTER TABLE t DROP COLUMN a`, or with `remove_column` while the table is empty. After that, INSERTs
  into the table and UPDATEs of its rows fail with `no such column: a`, and the `sqlite3` program cannot
  open the file. Before you drop a column, look for its name in the CHECKs of the table's other columns, and postpone
  the drop if it is there. If it is dropped already, add it back in Grant with `add_column :t, :a, :integer`; its old
  values are only in a backup.
- **`remove_column` on SQLite also drops a CHECK or an index that holds the column's name only as text**
  ([#475](https://github.com/crimson-knight/grant/issues/475)). This is on both SQLite adapters, and
  there is no error. In a table with `CONSTRAINT ck CHECK(channel IN ('email', 'sms'))`,
  `remove_column :t, :email` drops that CHECK, and the table then accepts any `channel`. An index such
  as `ON t(channel) WHERE channel <> 'email'` goes too. A CHECK written on a column itself stays. The comparison in the
  safe way shows what is gone. To put the CHECK back, correct the rows that it refuses,
  `SELECT * FROM t WHERE NOT (channel IN ('email', 'sms'))`, and run
  `add_check_constraint :t, "channel IN ('email', 'sms')", name: "ck"`. That rebuilds the table, so create its triggers
  again after it. Run the index's old SQL again.
- **`rename_table` leaves the old name in a constraint, partial index or trigger that names its table
  (#430).** C SQLite then cannot open the file. After `check_constraint("orders.a < orders.b")` or
  `where: "orders.b > 0"`, inserts into the renamed table fail as well. A trigger made with `execute`
  as `ON main.orders` goes on working in Grant. Before the rename, leave the name out: `a < b`,
  `b > 0`, `ON orders`.
- **An UPDATE that reads rows it has just changed can store other values than C (#379).** This is a SET
  list with a subquery over the same table, or an `UPDATE OR REPLACE` that moves keys. Run one
  UPDATE per row, in key order, in one transaction.
- **An index on `"email COLLATE NOCASE"` sorts by case (#455).** For a new index, run your own SQL
  with `execute`: `CREATE UNIQUE INDEX idx_email ON users("email" COLLATE NOCASE)`. Leave an
  existing index as it is.
- **A rename or a schema dump can change an index, without an error (#457, #476, #477).** `rename_index` makes the index again
  without its COLLATE and DESC, and can lose it if a column's name needs quotes. `rename_table` and `rename_column` do the
  same to an index that has Grant's default name. A schema dump leaves out the COLLATE of indexes and columns. A UNIQUE
  index can then accept `Bob@x` beside `BOB@x`. Rename in the safe way. If an index is missing or has changed, run
  `DROP INDEX IF EXISTS` for it and then its old SQL, with only the intended names changed. In place of a schema dump, use
  the SQL structure file (`Grant::Schema.format = :sql`).
- **If another program made your database with UTF-16 text, open it with Grant only through the adapter
  on the C library** (`require "grant/adapter/sqlite"`), or after moving the data into a UTF-8 file
  ([#469](https://github.com/crimson-knight/grant/issues/469)). On Grant's own engine, in 0.32.1 and
  this release, searches and writes that look rows up by text can miss rows or pick the wrong ones,
  without an error, and an index on an expression over binary data can be damaged. Files that Grant
  creates are always UTF-8. To check, run `PRAGMA encoding` in the `sqlite3` program, because Grant's
  own PRAGMA always answers UTF-8:

  ```sh
  ls -l check/app.db && sqlite3 check/app.db "PRAGMA encoding;"
  ```

  `UTF-16le` and `UTF-16be` are the affected ones. If you move the data, compare every row: the
  `sqlite3` program's `.dump` leaves out `PRAGMA user_version`, and changed the number `1e300` in our
  test.
- **If your file already holds rows without their parent, 0.32.2 can accept a change that leaves another
  one, in some cases where 0.32.1 refused (#491).** This can happen when a statement or transaction
  repairs or deletes such a row, or gives it a parent. C does the same. 0.32.2 can also refuse a COMMIT
  that is right, as C does, when the transaction adds a second row with the same missing parent and then
  that parent; 0.32.1 accepted that. So repair such rows before the app starts. The check in step 3
  lists them.
- **Turn `foreign_keys` off when you rebuild a table with your own SQL.** That means: create a new
  table, copy the rows, DROP the old table, rename. With the keys on, the DROP also acts on every row
  that refers to the table: `ON DELETE SET NULL` sets those references to NULL and `ON DELETE CASCADE`
  deletes those rows, without an error. The copied rows are included if the table refers to itself. C
  SQLite does the same, but refuses the COMMIT in some of these cases where Grant accepts it (#497).
  0.32.2 refuses the COMMIT of some rebuilds that 0.32.1 accepted, as C does: in some of them 0.32.1 had
  set references to NULL, in others the rows were right. The DROP also
  removes the table's indexes and triggers. Rebuild in the safe way.
- **On SQLite, `change_column`, `remove_column`, `change_column_default`, `add_foreign_key` and other
  changes for which Grant rebuilds the table lose the table's triggers, without an error (#500).**
  0.32.1 does the same, on both SQLite engines. Save their SQL first, with `SELECT sql FROM sqlite_schema WHERE type =
  'trigger' AND tbl_name = 'posts' COLLATE NOCASE`. Make the change in the safe way, and create them again there. Beside a
  TEMP table of the same name, a new trigger is gone after the connection closes (#466).
- **An attached database file (`ATTACH`) that another connection changes can give old rows (#498) or
  take a wrong write (#489), without an error.** 0.32.1 does the same. After another connection has
  written to the file, a SELECT on it can return the old rows. After another connection has changed the
  file's tables or indexes, a statement you have run before can write to another table, delete its rows,
  or damage an index. The main database file is not affected. So open such a file in a connection of its
  own instead of attaching it. If you must attach it, put every read and write of it in a transaction
  that starts with `BEGIN IMMEDIATE`; a plain `BEGIN` is not enough. The end of a transaction over several
  files can store only the main file (#513).
  The end is COMMIT, END, or RELEASE of the savepoint that began the transaction; a single statement that changes several
  files through a TEMP trigger counts too. **After an error there, repeat nothing:** a second COMMIT can answer with
  success while the other files' changes are lost, and a second run changes the main file twice. Run ROLLBACK; the answer
  `cannot rollback - no transaction is active` is harmless. Then compare every file you changed on new connections, and
  correct them by hand. Do not rely on `DETACH` and a new
  `ATTACH`: a SELECT you have run before can then fail with `Bad file descriptor` (#505).

### Differences from C SQLite

- In a few rare cases Grant differs on purpose, mostly to keep a row that C loses. They are listed
  in #382.
- With `foreign_keys` on, Grant refuses some statements and COMMITs that C accepts and that would
  leave a row without its parent: an `INSERT OR REPLACE` or `UPDATE OR REPLACE` under an
  `ON DELETE SET NULL` key, and a COMMIT after `PRAGMA defer_foreign_keys = OFF`. Where C refuses a
  row that is its own parent through its column's type or collation, such as `'5'` under 5, Grant
  accepts it. #382 has a script for each. #490 and #491 list cases that both
  still accept; 0.32.1 refused some of those in #491.
- A few rare subqueries that aggregate over the row being written are refused with "misuse of
  aggregate" where C answers. Nothing is stored. #459 has an example under "Known differences".

Dependencies and the minimum Crystal version are unchanged.
- Under a REAL parent key, Grant accepts an integer above 2^53 that only rounds to the parent's value; C
  refuses it. 0.32.1 does the same (#504).

### Every change

- #421, #422: With `foreign_keys` on, an `INSERT OR REPLACE` or `UPDATE OR
  REPLACE` no longer stores a row without its parent. Grant's SQLite engine now
  looks up the parent of every row it writes. After `PRAGMA defer_foreign_keys =
  OFF`, a COMMIT is refused only when a row has no parent, so a table rebuild
  with `RENAME TO` commits when every row has one; 0.32.1 refused it. #414, #471
  and the row without a parent in #488 were found and fixed before this release.
  For the script of #488, 0.32.1 reported "database disk image is malformed" on a
  sound file; it now succeeds.

- #502: In a `WITHOUT ROWID` table, a row that is its own parent through a REAL
  key with a whole number can now be deleted; 0.32.1 refused it.

- #503: A REAL column that refers to a TEXT column now looks up the whole number
  5 as `'5.0'`, as C does. 0.32.1 looked up `'5'`, so it could store a row
  without a parent and refuse a valid one.

- #411: Grant's SQLite engine now refuses an aggregate of the write itself in
  the SET list of an UPDATE or an upsert and in RETURNING, with C SQLite
  3.51.0's "misuse of aggregate" errors. Previously `UPDATE t SET b = (SELECT
  sum(t.a) FROM u)` stored one sum in one row, left the other rows alone and
  reported success. UPDATE ... FROM keeps its aggregates, as in C. An
  aggregate over the row in a RETURNING subquery now counts the subquery's
  rows.
  Where C folds a view or a FROM subquery into an aggregate subquery, as in
  `(SELECT count(t.a) FROM v GROUP BY s)`, it computes the aggregate there,
  and Grant now does so for every row.
  A result column of a folded subquery that holds such an aggregate is
  refused only when something reads it.

- #425: Grant's SQLite engine no longer computes what an EXISTS selects or
  orders by, as in C SQLite 3.51.0; the names there are still checked. An
  aggregate over an outer row, an overflow or an unknown collation there no
  longer fails the statement.

- #412: Grant's SQLite engine now refuses a column of the outer query in a
  subquery's ORDER BY, GROUP BY, LIMIT or OFFSET with "no such column", as C
  SQLite 3.51.0 does. Such SQL never worked on the C library driver.

- #402: on Grant's SQLite engine, a recursive CTE that reads a row of the query
  around it is now computed for each such row. Previously the first row's
  result was reused for every row, with no error: a SELECT returned wrong
  values, UPDATE and upserts stored them, and DELETE kept rows it should remove.

- #390: on Grant's SQLite engine, `excluded` in an upsert's DO UPDATE now
  holds the whole row that was refused, as in C SQLite 3.51.0. Previously
  `excluded.<key>`, `excluded.rowid`, `excluded._rowid_` and `excluded.oid`
  read the existing row's key, so `SET b = excluded.id` stored a wrong value
  and `SET id = excluded.id` did nothing, with no error. As in C, a value read
  through `excluded` now compares without its column's affinity or collation
  (`excluded.name = 'abc'` ignores a NOCASE column), and after a conflict on
  the rowid it is the value as given, before the column's affinity. An
  unqualified `rowid` in DO UPDATE names the existing row instead of failing
  as ambiguous. An aggregate over `excluded` belongs to the subquery it is
  written in, so `(SELECT sum(excluded.n) FROM u)` adds once per row of `u`
  instead of once. Three results differ from C on purpose (#382): `excluded.x`
  keeps its own type after a comparison with a TEXT or REAL column, where C
  can convert it for the rest of the statement; a REAL column gives a real
  beside a VIRTUAL column, where C can give an integer; and an omitted column's
  DEFAULT reads the same in every row. Upgrade note: rows an earlier version upserted with one of
  these reads can hold the wrong value; `excluded.id` written there equals the
  row's own key at that time.

- #352: Grant's SQLite engine now checks a row's constraints in the order of
  C SQLite 3.51.0's sqlite3GenerateConstraintChecks. When REPLACE deletes a
  row and DELETE triggers or foreign key actions can run, the rowid and
  every key that resolved to REPLACE are checked again, and a key one of
  them put back fails the statement with C's `UNIQUE constraint failed`.
  Previously, `INSERT OR REPLACE`, `UPDATE OR REPLACE` and ON CONFLICT
  REPLACE tables could store two rows with one key. As in C, a trigger or
  action that writes the table while `UPDATE OR REPLACE` deletes a
  conflicting row found by an index fails with `constraint failed`.
  RAISE(IGNORE) in a trigger of that delete no longer loses the new row.
  Index expressions and partial index conditions are now computed among
  these checks as in C, so one that fails (such as `json_extract` of text
  that is no JSON) no longer lets `INSERT OR REPLACE` or `UPDATE OR REPLACE`
  in a transaction lose the row it was replacing. In the rare shapes listed
  in #382 the engine differs from C on purpose: an UPDATE's own key always
  passes, any other row's key is always refused, and a statement that fails
  keeps the rows it would have replaced, as does an INSERT that another
  key's ON CONFLICT IGNORE skips.

- #375: RAISE(IGNORE) in a trigger that a foreign key action fires now ends
  only that child row's work, as in C SQLite. Previously it ended the whole
  action: the other children and child tables kept their old key, and a
  valid DELETE or REPLACE failed with `FOREIGN KEY constraint failed` or
  reported no changes.

- #444: an upsert with several ON CONFLICT clauses now runs the clause C
  SQLite runs when the new row conflicts with more than one key: an
  `INTEGER PRIMARY KEY` is checked in its clause's place. Previously a later
  clause could run instead, and the row was updated with that clause's
  values.

- #383: a DELETE whose BEFORE DELETE trigger rewrites the row now checks
  foreign keys, and runs their actions, with the row as it was before the
  trigger, as C does. Previously a violation the trigger added could be
  counted out again, and the DELETE passed where C reports
  `FOREIGN KEY constraint failed`.

- #351: Grant's SQLite engine now gives a write statement a statement
  journal by C SQLite 3.51.0's rule, read over every trigger and
  foreign key action the statement runs. Before, `ON DELETE SET NULL` on an
  `INTEGER PRIMARY KEY` child failed with `datatype mismatch` as in C, but
  the parent rows the statement had already deleted stayed deleted inside
  an open transaction, and COMMIT made the loss permanent. The other way
  round, a statement whose triggers cannot abort (`OR IGNORE`, `OR FAIL`)
  now keeps the rows it wrote before such a failure, as C does. A DELETE
  counts the functions of the virtual columns C loads into the OLD row for
  its triggers, foreign keys and RETURNING. A statement whose trigger names
  a dropped table, which fails when that trigger fires, now leaves none of
  its rows behind either.

- #392: On Grant's SQLite engine, a subquery that finds rows through an
  index now sees what its own statement wrote before. Before, an upsert, or
  an UPDATE of a table with a trigger or a foreign key action, could miss
  rows, store a wrong value and report success, and a subquery in RETURNING
  could give back wrong values.

- #428: Grant's SQLite engine reads `CREATE INDEX i ON users('email')`, a
  column in single quotes, as an index on the column `email`, as C SQLite
  does. Before, every entry held the word `email`: a UNIQUE index refused
  every row after the first, or let duplicates into a file C made, and a
  DELETE from such a file failed with "database disk image is malformed".
  `ON users('zz')` with no such column made a file C cannot open; it is now
  refused with "no such column: zz". Upgrade note: run `REINDEX` on an index
  that Grant 0.27.0 through 0.32.1 wrote with a column in single quotes
  before the app uses the new version. Run it with 0.32.2 or the `sqlite3`
  program: in 0.27.0 through 0.32.1 REINDEX does nothing and gives no error.
  An old index on a column that does not exist, such as `ON users('zz')`,
  needs `DROP INDEX`: until then REINDEX and every write to that table fail
  with "no such column: zz". Until the REINDEX a SELECT by that column
  can miss rows and an UPDATE or DELETE can fail. `add_index :users, :email`
  writes `"email"`, which was always right. Known issue: an index made by
  `add_index :users, "email COLLATE NOCASE"` still sorts by case (#455).

- #365: `REINDEX` on Grant's SQLite engine works on an index of more
  than one page again. Since #243 it put the index's root page on the free
  list while the index still used it, so it usually failed with "database disk
  image is malformed" (code 11), and it could commit a file that C's
  `PRAGMA integrity_check` rejects. No release has this defect: through
  0.32.1 the engine accepts REINDEX and leaves every index as it is. A file
  that a build of `main` between #243 and this entry ran REINDEX on is worth
  a `PRAGMA integrity_check`.

- #250, #225, #254, #220, #228, #226: Grant's SQLite engine leaves the same
  bytes as C SQLite 3.51.0 after index builds, writes to tables with several
  indexes or WITHOUT ROWID, updates that change a record's size, CREATE TABLE
  with inline constraints, DROP TABLE and DELETE without WHERE.

- A SELECT that waits between two rows while the same connection writes its
  tables goes on as in C when the engine reads the tables row by row: it finds
  its place again and returns the rows the write left. A query that it sorts,
  groups or compounds first still returns the rows from before the write, which
  differs from C (#374). Before, it raised "database disk image is malformed" or returned
  rows from pages the write had changed. While such a SELECT is open, DROP
  TABLE and DROP INDEX are refused with "database table is locked" (code 6),
  and rolling back a schema change ends it with "abort due to ROLLBACK"
  (code 4), both as in C. Upgrade note: read or close a result set before the
  same connection drops a table or an index.

- #270: Grant's SQLite engine now starts every connection with upstream C
  SQLite 3.51.0's defaults on every platform. Previously, new connections
  on macOS used Apple's libsqlite3 defaults. On macOS, `PRAGMA cache_size`
  now reads -2000 (was 2000) and `PRAGMA cache_spill` reads 483 at
  4,096-byte pages (was 20000). This supersedes the change in #234 for
  #232. The default for `PRAGMA checkpoint_fullfsync` is 0 again.
  `PRAGMA secure_delete` reads 0 as before. Defaults on other platforms
  are unchanged. `PRAGMA cache_size = N` now follows C's sqlite3Atoi.
  A value outside the 32-bit range or text without an initial integer
  sets 0, and `1.5` sets 1. Upgrade note: a macOS app that relied
  on checkpoints syncing with `F_FULLFSYNC` runs
  `PRAGMA checkpoint_fullfsync = ON`; one that relied on the larger page
  cache runs `PRAGMA cache_size = 2000` and `PRAGMA cache_spill = 20000`.

- #243: Grant's SQLite engine now enforces `PRAGMA case_sensitive_like`, as
  C SQLite does. While it is on, LIKE and `like()` compare ASCII letters by
  case, including the indexed prefix scan; GLOB is unchanged. Reading the
  PRAGMA now returns no rows, as in C (it is set-only). Its value is read
  as C's sqlite3GetBoolean reads it. Once it has been set to any value,
  LIKE and `like()` count as non-deterministic for the rest of the
  connection, so generated columns, index expressions and partial-index
  WHERE clauses that use them are refused with C's messages. Indexes built
  under the other setting are rebuilt by REINDEX, which now refills every
  index it names as C does, and `PRAGMA integrity_check` checks each
  index entry with its rowid and no longer counts partial-index entries,
  as C 3.51 does. `PRAGMA quick_check` checks only each index's entry
  count, as C's does, and no longer looks up each row's entries. REINDEX
  rebuilds a table's newest index first, as C does. Unlike C, the engine
  still loads an existing schema that uses LIKE in those places after the
  PRAGMA is set (#276).

- #242: Grant's SQLite engine now enforces `PRAGMA query_only`, as C SQLite
  does. While it is on, a statement C codes as a write fails with
  `attempt to write a readonly database` (code 8) and changes nothing:
  INSERT, UPDATE, DELETE, schema changes, `PRAGMA user_version = N`,
  `PRAGMA schema_version = N`, `PRAGMA incremental_vacuum`, `BEGIN
  IMMEDIATE`, ANALYZE, a REINDEX that rebuilds an index, VACUUM of main or
  an attached database, and VACUUM INTO. A statement C compiles to no write
  still succeeds: reads, `CREATE ... IF NOT EXISTS` naming an object that
  exists, `DROP ... IF EXISTS` naming none of that kind, a REINDEX with no
  index to rebuild, and VACUUM of the temp schema. The value is read as
  C's sqlite3GetBoolean reads it, and the PRAGMA reads back 1 or 0.
- Plain `VACUUM` inside a transaction is now refused with `cannot VACUUM
  from within a transaction`, VACUUM of an unknown schema with `unknown
  database NAME`, and REINDEX of a name that is no collation, table, view
  or index with `unable to identify the object to be reindexed`, as in C.
  `VACUUM temp` and `VACUUM temp INTO ...` do nothing, as in C.

- #241: Grant's SQLite engine now enforces `PRAGMA secure_delete`, as C
  SQLite does, byte for byte:
  - `1` zeroes the bytes of every removed cell, the body of every emptied
    page, and every page put on the freelist.
  - `FAST` zeroes removed cells and emptied pages only.
  - `0` zeroes none of them.
  - Setting it without a schema reaches every attached database, a
    database attached later takes main's mode, and each setting returns
    C's row.
  - Its value is read as C's sqlite3GetBoolean reads it: `'0x10'`, `1.5`
    and `'1abc'` turn it on, and `'full'` and `-1` leave it off.
  - The engine's default stays 0, as in upstream SQLite.
  - The last cell of a page now goes back to the page's free space as C
    does it.

- #244: Grant's SQLite engine now enforces `PRAGMA max_page_count`, as C
  SQLite does. A write that needs a page past the limit fails with
  `database or disk is full` (code 13). That rolls back the statement when
  C would give it a statement journal, and otherwise the whole transaction,
  as in C. A limit below the current page count becomes the page count. The
  value is read as C reads it (decimal or `0x` hex; anything else only
  reads the limit), and a schema-qualified PRAGMA sets that database's
  limit, `temp` included before its first table.

- #212 covers each chunked IN caller at the adapter's bind ceiling and one
  past it. `delete_all` over a text, UUID or other non-integer key list
  larger than the ceiling deletes again, one statement per partition, as it
  did before 0.32.0. `update_all` counts its `SET` values toward the
  ceiling, so it raises `ArgumentError` instead of sending the database more
  binds than it accepts. The ceiling error now reads "This chunked IN
  statement needs one database statement and exceeds ...".

- #381: a statement that ends with FAIL outside a transaction no longer commits
  a deferred foreign key violation on Grant's SQLite engine.

- #273, #274, #275, #264, #350: foreign keys on Grant's SQLite engine follow C
  SQLite 3.51.0 in more cases. A child finds its parent in its own schema. DROP
  TABLE of a parent whose child key has no parent key works. RESTRICT waits for
  COMMIT under `PRAGMA defer_foreign_keys`. An action that would write a
  generated column is refused. A NULL exempts a child row only in a column the
  parent key pairs with.

- #155, #253, #255, #259, #260, #265, #266, #267, #268: foreign keys on Grant's
  SQLite engine are checked in C's order. A WITHOUT ROWID table's PRIMARY KEY
  works as a parent key. A foreign key without a parent key fails when the
  statement is prepared. ON UPDATE CASCADE reads the row as it was before its
  triggers, and does not run for a change its collation ignores. Upgrade note:
  UPDATEs that C refuses are now refused with `FOREIGN KEY constraint failed`.

- #216: a statement on Grant's SQLite engine waits for a lock for one
  `busy_timeout` per step, as in C. Before, it could wait about three.

- #235, #252: `printf()` and `format()` work on Grant's SQLite engine, as C
  SQLite 3.51.0 formats them. `sum()`, `total()` and `avg()` whose result is no
  number give NULL.

- #159, #160, #166, #227: Grant's SQLite engine writes an unchanged row, frees
  pages and starts a new file as C does. `PRAGMA page_size` before the first
  table now takes effect.

- #236: for every database, a join or DISTINCT you asked for yourself stays
  after `unscope(:eager_load)` on a merged relation. Upgrade note: such a query
  can return an owner more than once; add `distinct` to keep one.

### Upgrading (#212)

- `in_chunks(of : Int64)`, released in 0.32.0 and called by no caller, is
  removed; `in_chunks(of:)` takes a `UInt32` or an `Int32`. Convert an
  `Int64` size with `to_u32` after checking it is 1 through 2,147,483,647.
- Since 0.32.0, `or!` and `not!` raise `ArgumentError` for an unsupported
  operator, where 0.31.3 raised a plain `Exception`. A `rescue ArgumentError`
  now catches it; a `rescue Exception` still does.

Minimum Crystal: 1.19.0

## 0.32.1 (2026-12-20)

Grant now pins Mica 0.10.6 so that an app can resolve Amber 2.0.0-beta.23,
Grant 0.32.1 and asset_pipeline 0.44.2 together. Beryl stays at 0.2.10.

Update Grant and asset_pipeline together with `minecart update grant asset_pipeline`.
If your app pins Mica directly, set it to 0.10.6 first. See
[Amber #2331](https://github.com/amberframework/amber/issues/2331).

Minimum Crystal: 1.19.0

## 0.32.0 (2026-12-16)

Grant 0.32.0 orders migration versions by the moment they name (#213), fixes
ordered and projected chunked IN reads (#207), and moves to crystal-db 0.15.0
(#196) and Mica 0.10.4. A Micrate `.sql` migration file whose version is not
14 or 17 digits now raises, so this is a minor release. Read "Upgrading"
below.

- #213 orders migration versions by the moment they name. A 14-digit version
  (`YYYYMMDDHHMMSS`) reads as its second with `000` milliseconds, so it
  compares by time with a 17-digit version (`YYYYMMDDHHMMSSmmm`). `migrate`,
  `rollback`, `redo`, `current_version`, `status`, the multi-database skew
  report, the schema loader and the structure dump all use this order. Stored
  versions keep their value. New: `Grant::Schema.version_with_milliseconds`
  and `Grant::Schema.latest_version`.
- #207 fixes ordered and projected chunked IN reads. Offset and limit now
  refer to the merged page. When grouping, collation or duplicate elimination
  requires the database, Grant combines bounded IN predicates in one statement
  and rejects a bind total beyond the adapter ceiling. The global size must be
  positive when used. `in_chunks(of:)` uses `UInt32` and accepts signed
  inputs within 1 through 2,147,483,647. See [large tables](docs/large_tables.md#4-large-in-list-chunking).
- #203 shares more of the code behind generated setters, queries and writes
  across models, so an app that uses Grant compiles in less time and memory.
  The model API is unchanged.

Grant moves to crystal-db 0.15.0 (#196).

- `db` moves from 0.14.0 to 0.15.0. See the
  [crystal-db 0.15.0 changelog](https://github.com/crystal-lang/crystal-db/blob/v0.15.0/CHANGELOG.md).
  crystal-db 0.15 makes `DB::Connection#driver_name` abstract and adds
  `#server_name` and `#server_version`.
- Grant's PostgreSQL driver: `driver_name` is `"postgres"`, `server_name`
  `"PostgreSQL"`, and `server_version` the `server_version` the server
  reports at startup.
- Grant's SQLite driver: `driver_name` is `"sqlite3"`, `server_name`
  `"SQLite"`, and `server_version` what `SELECT sqlite_version()` returns on
  the connection's engine (the linked C library's version, or the version
  Grant's own engine follows). Each engine database answers
  `Engine::Database#sqlite_version`.
- Development dependency crystal-mysql moves to 0.22.0, which implements the
  same three methods for MySQL and MariaDB.

Grant moves to Mica 0.10.4, as Grant 0.31.3 did.

- `mica` moves from 0.10.3 to 0.10.4. Mica 0.10.4 lets `crystal docs` build
  for every program that requires `mica/hpack`, so an app that uses Grant and
  Amber can generate its API docs again, and it adds two HTTP/2 APIs that
  Grant does not use. See the
  [Mica 0.10.4 release notes](https://github.com/amberframework/mica/releases/tag/v0.10.4).

### Upgrading

Run `minecart update grant`.

A Micrate `.sql` migration file whose version is not 14 or 17 digits (for
example `001_init.sql`) now raises `Grant::Schema::InvalidMigration`; rename it
to a 14-digit timestamp before it runs. Two files naming the same moment raise
the same error. Crystal migration classes keep any `migration_version`.

An app that pins crystal-db itself moves that pin to 0.15.0. A MySQL app moves
to crystal-mysql 0.22.0 in the same step; crystal-mysql 0.21.1 asks for
crystal-db 0.14. An app that pins Mica itself moves that pin to 0.10.4.

Minimum Crystal: 1.19.0

## 0.31.3 (2026-12-13)

Grant 0.31.3 moves to Mica 0.10.4. Grant's own code and API are unchanged.
It is cut from 0.31.2, so it carries none of the changes on `main` since then
(crystal-db 0.15 among them).

- `mica` moves from 0.10.3 to 0.10.4. Mica 0.10.4 lets `crystal docs` build
  for every program that requires `mica/hpack`, so an app that uses Grant and
  Amber can generate its API docs again, and it adds two HTTP/2 APIs that
  Grant does not use. See the
  [Mica 0.10.4 release notes](https://github.com/amberframework/mica/releases/tag/v0.10.4).

### Upgrading

Run `minecart update grant`. An app that pins Mica itself moves that pin to
0.10.4.

Minimum Crystal: 1.19.0

## 0.31.2 (2026-12-09)

Grant 0.31.2 moves to Mica 0.10.3. Grant's own code and API are unchanged.

- `mica` moves from 0.10.2 to 0.10.3. Mica 0.10.3 builds the `mica/deflate`
  CRC-32 fold tables without the CRC-32 instructions, so a program that uses
  Grant starts on a baseline ARMv8.0 arm64 processor (one without the optional
  CRC extension) instead of stopping with SIGILL (Mica #52). The tables and the
  speed of CRC-32 `update` are unchanged, so Grant's compressed output is
  unchanged, and arm64 Homebrew bottles that depend on Mica pass their ARMv8.0
  CPU-floor check. See the
  [Mica 0.10.3 release notes](https://github.com/amberframework/mica/releases/tag/v0.10.3).

### Upgrading

Run `minecart update grant`. An app that pins Mica itself moves that pin to
0.10.3.

Minimum Crystal: 1.19.0

## 0.31.1 (2026-12-08)

Grant 0.31.1 moves to Beryl 0.2.10 and Mica 0.10.2, the versions the coming
Amber 2.0.0-beta.20 requires. Grant's own code and API are unchanged.

- `beryl` moves from 0.2.9 to 0.2.10. See the
  [Beryl 0.2.10 release notes](https://github.com/amberframework/beryl/releases/tag/v0.2.10).
- `mica` moves from 0.10.1 to 0.10.2. It changes Mica's HTTP/2 component,
  which Grant does not use.
- Development dependency crystal-mysql moves to 0.21.1, on Beryl 0.2.10.

### Upgrading

Run `minecart update grant`. An app that pins Mica or Beryl itself moves those
pins to 0.10.2 and 0.2.10. Amber 2.0.0-beta.19 pins `mica` 0.10.1 and `beryl`
0.2.9, so an app on that Amber release moves Amber and Grant together, to
2.0.0-beta.20 and 0.31.1. A MySQL app moves to crystal-mysql 0.21.1 in the
same step.

Minimum Crystal: 1.19.0

## 0.31.0 (2026-12-07)

Grant 0.31.0 depends on the Mica and Beryl shards instead of carrying
vendored copies, so `Grant::Mica::…` and `Grant::Beryl::…` become `Mica::…`
and `Beryl::…`. Renaming public constants is a breaking change, so this is a
minor release. Mica moves to 0.10.1 and Beryl to 0.2.9, the versions Amber
v2-dev requires. It also fixes a row-loading bug that dates to Granite
v0.19.0: a stored NULL in a nilable column with a default stopped the load
of that row, and a later save could write wrong values back (#186). Read
"Check your data" below.

### Mica and Beryl are shard dependencies, not vendored copies

- Grant depends on the `mica` (0.10.1) and `beryl` (0.2.9) shards, the
  versions Amber v2-dev requires. The pinned copies under `src/grant/vendor` (Mica's deflate and decimal components as
  `Grant::Mica`, Beryl as `Grant::Beryl`), their manifests, licenses and
  hash-checking specs are removed, so an app that also uses Amber or
  asset_pipeline compiles one Mica and one Beryl.
- Grant requires only the components it uses: `mica/deflate`,
  `mica/decimal` (with its JSON and YAML forms), `beryl/crypto`,
  `beryl/certificates/trust_store` and, for the PostgreSQL driver,
  `beryl/tls`.
- `Grant::Decimal128`, `Grant::Money` and `Grant::Currency` keep their names
  and behavior; they are now aliases of `Mica::Decimal128`, `Mica::Money`
  and `Mica::Currency`. Code that named `Grant::Mica::…` or `Grant::Beryl::…`
  directly names `Mica::…` or `Beryl::…` instead.
- Grant gives `Mica::Money` its JSON and YAML form (an object of the plain
  amount text and the currency code, `{"amount": "12.30", "currency":
  "USD"}`). Mica defines none for `Money`, and `Mica::Money` is now shared
  by the whole app, so requiring grant gives every `Mica::Money` in the app
  this form.
- From Mica 0.4.0 to 0.10.1, `mica/decimal` is unchanged, and
  `mica/deflate` keeps its startup tables (CRC-32 and the fixed Huffman
  codes) in read-only static storage, with the same bytes, so compressed
  output is unchanged.
- From Beryl 0.2.6 to 0.2.9, the PostgreSQL driver's TLS client offers the
  post-quantum hybrid group X25519MLKEM768 first and sends an X25519 share
  beside it, so a PostgreSQL server built on an OpenSSL without ML-KEM still
  completes the handshake in one round trip. Each handshake flight goes out
  in one write, and an idle connection keeps no handshake buffers. ML-DSA,
  ML-KEM-1024 and the CNSA 2.0 profile are new and opt-in; Grant turns none
  of them on.
- Development dependency crystal-mysql moves to 3df54bfa (crystal-mysql#11,
  its Beryl 0.2.9 commit).

### A NULL in a defaulted nilable column no longer cuts the row short (#186)

- Loading a row read its columns in order, and a stored NULL in a nilable
  column with a default (`column x : T? = value`) returned early. That
  column loaded as nil, as it still does, but every column declared after
  it was never read: each came back nil, or its own Crystal default when it
  declares one (a stored `priority` of 9 loaded as the default 5). From
  Grant 0.29.0, the early return also skipped the step that builds Money
  columns, so every `Grant::Money` column of the row loaded nil, wherever
  it is declared. Every column of the row is now read, Money columns
  included (#187).
- The NULL column itself loads nil as before, for plain and converter
  columns alike. The Crystal default applies only when a new record is
  built, and a full-row save after a load leaves the NULL in the database.
- The bug was introduced in Granite v0.19.0 (2020-01-22) and is in every
  release since, through Grant 0.30.0. Every reader goes through the fixed
  method: `find`, `first`, `where`, `find_by`, `find_by_sql`, `raw_all`,
  select subsets, `reload`, eager loading, `find_each` and single-table
  inheritance.

### Connections

- Health-check probes stay on the calling thread under `-Dpreview_mt`, so an
  app whose main thread stays in a GUI event loop (such as macOS
  `[NSApp run]`) no longer sees false probe timeouts and stranded fibers
  (#180, #173).
- Registering a lazy `url_provider:` connection over an open one now stops
  the replaced connection's health monitor and pool reaper, inside the
  registry lock, before closing it. Before, the old monitor reopened the
  closed pool and leaked it with its file handles for the life of the
  process (#183).
- New specs prove `clear_all` and `remove_connection` release every file
  handle across 40 connect-and-clear cycles (#182, #181).
- Minecart's local audit log is no longer tracked (#178).

### Upgrading

- Run `shards update grant` (or `shards-alpha update grant`): Grant now
  brings `mica` 0.10.1 and `beryl` 0.2.9 as dependencies, the versions
  Amber v2-dev requires, so an app with Grant and Amber v2-dev resolves one
  Mica and one Beryl. An app that pins Mica or Beryl itself moves those
  pins to 0.10.1 and 0.2.9. Amber 2.0.0-beta.18 pins `mica` 0.4.0 and
  `beryl` 0.2.6, so an app on that Amber release stays on Grant 0.30.0
  until it moves to the next Amber.
- Code that named `Grant::Mica::…` or `Grant::Beryl::…` names `Mica::…` or
  `Beryl::…` instead. `Grant::Decimal128`, `Grant::Money`,
  `Grant::Currency`, `Grant::PQ::TLSSocket` and
  `Grant::PQ::ClientCertificate::TLSContext` keep their names.
- Every `Mica::Money` in the app serializes to JSON and YAML as
  `{"amount": "12.30", "currency": "USD"}` once grant is required.
- The PostgreSQL driver offers X25519MLKEM768 first in its TLS handshake.
  A server that does not support it completes the handshake with X25519,
  so no setting changes.

### Check your data

Could saved data be damaged? Yes, for a model with a nilable column that
has a default (`column x : T? = value`), if a row was loaded while that
column was NULL and then saved while an affected version ran. Your
`shard.lock` names the shard: `granite` (amberframework/granite) or
`grant` (crimson-knight/grant). Both have a release numbered 0.23.4, with
different save behavior.

What a load gave the app: the NULL column loaded nil, as it still does.
Every column declared after it loaded nil, or its own Crystal default when
it declares one. On `grant` 0.29.0 and 0.30.0, every `Grant::Money` column
of the row also loaded nil, wherever it is declared.

What a save wrote back:

- `granite` v0.19.0 through v0.23.4, and `grant` tracked by branch before
  commit c80bd86e (2026-09-29): `save` wrote every column, so every later
  column was written back as nil (NULL) or as its default.
- `grant` 0.23.4 through 0.30.0: `save` writes only changed columns. The
  wrong values were written back for a model with `partial_updates false`
  (later columns as NULL or their defaults, and on 0.29.0 and 0.30.0 every
  Money column as NULL), for a model with an `Array` column read through a
  custom converter that `detect_mutation` does not name, and wherever
  application code copied or derived values from the wrong attributes and
  saved them.
- A damaged row need not hold a NULL any more: if the app set the NULL
  column before saving (for example `post.status = "live"; post.save`), the
  save also wrote the wrong later values, and the row now looks ordinary.

What to check:

1. List every model with a nilable column that has a default and at least
   one column declared after it. On `grant` 0.29.0 or 0.30.0, also list
   every model with such a column and any `Grant::Money` column, wherever
   the Money column is declared.
2. In each of those tables, find the rows whose `updated_at` moved while an
   affected version ran, whether or not the defaulted column is NULL today.
3. Compare those rows with backups or audit history: later columns that
   are NULL where they held a value, later columns that hold their Crystal
   default where another value was stored (a `priority` of 5 where 9 was
   stored), and Money columns that are NULL where they held an amount.
4. Restore the values that differ.

Minimum Crystal: 1.19.0

## 0.30.0 (2026-11-29)

Grant 0.30.0 removes the `-Duse_openssl` opt-out. The PostgreSQL driver
connects over Beryl TLS 1.3 only, and a Grant app links no OpenSSL with or
without the flag. Removing a build flag is a breaking change, so this is a
minor release. The vendored Beryl moves to 0.2.5, which is faster on x86-64
and AArch64.

### Beryl is the only TLS backend; `-Duse_openssl` is removed

- The PostgreSQL driver connects over Beryl TLS 1.3 only. The `-Duse_openssl`
  opt-out, kept for one release after 0.28.0, is gone with its OpenSSL
  context, socket and `OpenSSL::X509::Certificate` extension
  (`drivers/pg/ext/openssl.cr`). A build that still passes `-Duse_openssl`
  gets Beryl and links no OpenSSL. `Grant::PQ::TLSSocket` and
  `Grant::PQ::ClientCertificate::TLSContext` keep their names and now always
  name Beryl types.
- A server that stops at TLS 1.2 is refused with the error that names the
  TLS 1.3 requirement (PostgreSQL 12 or later with
  `ssl_min_protocol_version = 'TLSv1.3'`).
- `scripts/check_openssl_linkage.rb` checks that a `-Duse_openssl` build links
  no OpenSSL; its control is now a program that requires `openssl` itself.
- The vendored Beryl moves to 0.2.5 (cc0948fd): faster AES-GCM, ChaCha20,
  SHA-512, MD5, RSA and P-256 on x86-64, X25519 on x86-64 and AArch64, and
  `TCP_NODELAY` on sockets a Beryl TLS server accepts.
- Development dependency crystal-mysql moves to 0.19.0, its matching
  opt-out removal (042276c9, crystal-mysql#7) on Beryl 0.2.5.

### Upgrading

- An app that built with `-Duse_openssl` to reach a TLS 1.2 PostgreSQL
  server upgrades the server to TLS 1.3 (PostgreSQL 12 or later with
  `ssl_min_protocol_version = 'TLSv1.3'`) or stays on Grant 0.29.0.
- In a `-Duse_openssl` build, `Grant::PQ::TLSSocket` and
  `Grant::PQ::ClientCertificate::TLSContext` named OpenSSL types, and the
  driver added `scram_signature` to `OpenSSL::X509::Certificate`. Code that
  used those OpenSSL types through Grant moves to the `Grant::Beryl` types
  the two names now carry, and code that called `scram_signature` computes
  the hash itself with the certificate's `digest`.
- An app on the default Beryl path changes nothing.

Minimum Crystal: 1.19.0

## 0.29.0 (2026-11-28)

Grant 0.29.0 is the release Amber CLI pins when Grant's own SQLite engine
becomes the default for `amber new -d sqlite`. The engine now runs on
Windows, matches C SQLite 3.51.0 in the cases found since 0.28.0, writes its
rollback journal in C's shape, and links no PCRE2. The 0.28.1 and 0.28.2
fixes, released from a branch, are now on main. Grant also gains exact
`Grant::Decimal128` and `Grant::Money` columns and PostgreSQL client
certificates on Beryl TLS.

### The engine is compiled in only when an app asks for it (from 0.28.1)

- `require "grant/adapter/sqlite"` compiles only the C SQLite library;
  `require "grant/adapter/sqlite/grant_engine"` compiles Grant's engine and
  links no C SQLite library. An app that requires both keeps both, with the
  C library as the default. Setting `Grant.settings.sqlite_engine = :grant`
  (or `Engine.named(:grant)`) in a program without the engine raises
  `ArgumentError`, naming the require.
- A program built with `-Dgrant_without_libsqlite3` on
  `grant/adapter/sqlite` runs on Grant's engine, and
  `Grant::SQLiteVersionCheck` raises, naming the require, in a program with
  neither engine.
- SQL migrations are found on Windows (from 0.28.2): `MigrationContext`
  globs with a `Path`.

### Grant's engine on Windows

- The engine opens, reads, writes and locks database files on Windows
  (x86_64-windows-msvc) as SQLite's os_win.c does: `WindowsFileSystem`
  with `LockFileEx` locks, `FlushFileBuffers`, and a `-shm` wal-index
  mapped with `MapViewOfFile`, so WAL databases are shared with C SQLite
  processes. `FileSystem.native` picks the platform's file system. This
  replaces 0.28.1's stopgap, which raised `UnsupportedPlatform` on Windows
  (#125).
- A process that dies with a connection open no longer leaves the next
  opener failing to reset the wal-index (#129).
- New CI jobs: `windows-engine` runs an app's round trip and the engine's
  file, write, WAL, crash-recovery and lock specs on Windows Server 2025;
  `sqlite-engine-spec` runs the whole SQLite suite on Grant's engine as
  well as on the C library (#132).

### Grant's engine matches C SQLite in more cases

- A write from a stale WAL snapshot reports `SQLITE_BUSY_SNAPSHOT` (517)
  as C does; forced-conflict busy cases match C step by step (#146).
- An UPDATE on a table with triggers reads its SET list from each row as
  written, so recursive triggers and self-referencing `ON UPDATE CASCADE`
  give C's rows and change counts (#145, #151).
- Same-table subqueries in `RETURNING` and upsert `DO UPDATE` read the
  table, not the one row, as C does (#150).
- A two-row `UPDATE OR REPLACE` on a self-referencing `ON DELETE SET NULL`
  key skips the new-parent check exactly where C skips it (#153).
- Common migrations (Amber CLI's generators, Grant's migrator, and DDL from
  Rails, Django, Laravel, Prisma and Ecto) give the same database as SQLite
  3.51.0 (#127); `CREATE TRIGGER` and `DROP TRIGGER` are supported (#126).
- The engine's regexes are byte scanners, so an app on the engine links no
  PCRE2 (#124).

### Rollback journal in C's shape

- A hot rollback journal is played back segment by segment, as C does, so
  a journal left by a C process killed after a cache spill is fully rolled
  back (#156).
- The engine writes its journal in C's segmented, spilling shape, with C's
  per-platform cache defaults and `PRAGMA cache_spill`. COMMIT and a cache
  spill wait out `busy_timeout` through the busy handler, as C does (#158);
  a spill's pages stay in memory and COMMIT writes each changed page once.

### Faster deletes and commits

- A delete by rowid in a table without indexes takes one B-tree descent and
  decodes nothing; COMMIT writes each run of consecutive changed pages with
  one `pwritev(2)`. The bytes written and the syncs are unchanged (#165).
- Faster engine writes and reads: fdatasync on Linux, fewer allocations per
  SELECT prepare and per ORM create, a rollback-journal commit that makes
  only the system calls C makes, reused row arrays and in-place typed
  updates, and a cheaper commit path (#136, #137, #138, #139, #140, #141,
  #142, #144). Varint decode picks a per-chip body once at startup
  (`Grant::SQLiteEngine::ProcessorKernels`; x86-64-v3 on CPUs that have it,
  `-Dgrant_generic_kernels` for the generic bodies) (#147).

### ORM

- The transaction stack, the schema tenant and the unscoped model names are
  kept per fiber on the fiber itself, with no lock, so concurrent fibers no
  longer contend on a mutex for them (#143).
- With `sslmode=verify-ca` or `verify-full` and no `sslrootcert`, `pg_dump`
  and `psql` on macOS trust what the driver trusts (`TrustStore.system`,
  written once to a cached PEM file), so they no longer refuse a server the
  app accepts (#135).
- A SQLite app on the C library alone (`require "grant/adapter/sqlite"`)
  compiles index introspection, the schema dumper, seeds and advisory locks:
  the partial-index reader no longer needs the engine, and the
  PostgreSQL-only checks compare with `true` instead of casting to `Bool`,
  which failed to compile without the PostgreSQL driver.
  `scripts/check_sqlite3_linkage.rb` (sqlite-spec in CI) now builds and runs
  that path.

### Exact decimals and money

- `Grant::Decimal128` and `Grant::Money` columns
  (`column price : Grant::Decimal128, precision: 10, scale: 2`;
  `column total : Grant::Money, precision: 12, scale: 2, currency: "USD"`),
  stored as `NUMERIC`/`DECIMAL` on PostgreSQL and MySQL and as an exact
  integer or text on SQLite, with exact `where`, comparisons and `sum`. A
  value with more digits than the column holds raises
  `Grant::DecimalColumnError`; nothing rounds. No `big` and no GMP (#167).
- `scripts/check_gmp_linkage.rb` expects no GMP for `BigDecimal` on a
  pure-Crystal `big` stdlib (#168).

### PostgreSQL client certificates on Beryl TLS

- `sslcert` and `sslkey` now work on the default Beryl TLS path, so an app
  logs in to a server that requires a client certificate
  (`clientcert=verify-full`, or the `cert` method) with no
  `-Duse_openssl`:
  `postgres://app_user@db.example.com/app_db?sslmode=verify-full&sslrootcert=/etc/app/server-ca.pem&sslcert=/etc/app/client.pem&sslkey=/etc/app/client.key`.
  The certificate is presented for every `sslmode` that uses TLS.
- As libpq does, a key file readable by group or others is refused (0600
  or less when owned by the current user, 0640 or less when owned by
  root), and `sslcert` without `sslkey` (or the reverse) is an error that
  names the missing parameter. Unlike libpq, Grant does not fall back to
  `~/.postgresql/postgresql.crt`: it presents only the files the URL names.
- The vendored Beryl moves to 0.2.3 (357b10ad, client certificates).
- Tested against PostgreSQL 17.12 with `ssl_min_protocol_version = TLSv1.3`
  and `hostssl all all all cert clientcert=verify-full`.

Minimum Crystal: 1.19.0

## 0.28.2 (2026-11-25)

- **SQL migrations are found on Windows.** `MigrationContext` listed a
  migration directory with `Dir.glob(File.join(directory, "*.sql"))`. On
  Windows `File.join` puts `\` between the parts, and `Dir.glob` reads `\` as
  an escape, so the pattern matched no file and `migrate` reported nothing to
  run. The pattern is now a `Path`, which `Dir.glob` reads with `/` on every
  platform. Nothing changes on macOS or Linux.

Minimum Crystal: 1.19.0

## 0.28.1 (2026-11-25)

Grant builds on Windows again, and an app on the C SQLite library compiles
only the C library's path.

- **The engine is compiled in only when an app asks for it.**
  `require "grant/adapter/sqlite"` (the C library, the default) no longer
  compiles Grant's own engine; `require "grant/adapter/sqlite/grant_engine"`
  does, as before. On 0.27.0 and 0.28.0 the driver compiled the engine for
  every SQLite app, so an app on the C library reached PCRE2 through the
  engine's regexes on stock Crystal (13 `pcre2_` imports for a one-model app
  on Crystal 1.22.3; 0 now) and did not compile for Windows. Setting
  `Grant.settings.sqlite_engine = :grant` in a program that did not require
  the engine raises `ArgumentError`, naming the require, as `:libsqlite3`
  already did without the C library.
- **Windows.** The engine's operating-system files use POSIX locks, mmap(2)
  and localtime_r. On Windows they are left out: opening a database file
  through the engine raises `Grant::SQLiteEngine::UnsupportedPlatform`,
  naming the C library, and the engine's date functions take local time
  from Crystal's `Time`. Nothing changes on macOS or Linux. A CI job now
  type-checks Grant for x86_64-windows-msvc
  (`scripts/windows_type_check.cr`).

Minimum Crystal: 1.19.0

## 0.28.0 (2026-11-25)

Grant 0.28.0 connects to PostgreSQL over Beryl TLS 1.3 and runs its tests
against MySQL through crimson-knight/crystal-mysql on Beryl, so an app on
Grant links no OpenSSL with no flag and no setting. It ships in the Amber
stack's Beryl-adoption release with Amber 2.0.0-beta.16 and Amber CLI
2.0.17, and carries Beryl 0.2.1 (certificates without an authority key
identifier, as private database CAs make them, now verify).

### Beryl 0.2.1

- The vendored Beryl moves from ed5f21e7 to 0.2.1: a leaf or intermediate
  without an authority key identifier is matched to its issuer by name and
  signature, as Go and OpenSSL do.
- Without `sslrootcert`, the PostgreSQL driver checks the server against the
  system roots; on macOS that is now /etc/ssl/cert.pem joined with Beryl's
  pinned Mozilla roots, since macOS 27.2.1's file lacks roots the keychain
  trusts (SSL.com TLS ECC Root CA 2022, AAA Certificate Services).
- The MySQL development dependency (crimson-knight/crystal-mysql) moves to
  0.18.1 (ce9cbfab), which pins the same Beryl 0.2.1.

### pg_dump and psql check the server as the app does

- `structure_dump` and `schema_load` pass the database URL's `sslmode`,
  `sslrootcert`, `sslcert` and `sslkey` to `pg_dump` and `psql` (as
  `PGSSLMODE`, `PGSSLROOTCERT`, `PGSSLCERT`, `PGSSLKEY`), with
  `PGSSLMINPROTOCOLVERSION=TLSv1.3`. With `verify-ca` or `verify-full` and
  no `sslrootcert` (or `sslrootcert=system`), libpq gets the bundle the
  driver reads: the file `SSL_CERT_FILE` names, else the operating system's.
  A URL without `sslmode` gets the driver's default (`disable` on this
  machine, `prefer` elsewhere), and these values replace the caller's own
  `PGSSL*` variables. Before, the tools connected with libpq's defaults
  and did not verify the server.

### PostgreSQL TLS runs on Beryl TLS 1.3; no OpenSSL by default

- The PostgreSQL driver connects over Beryl TLS 1.3, written in Crystal, so
  an app on the PostgreSQL adapter links neither libssl nor libcrypto with no
  flag and no setting. `sslmode` `require`, `verify-ca` and `verify-full`
  work as before; `verify-ca` checks the chain only and `verify-full` the
  chain and the host name. Without `sslrootcert` (or with
  `sslrootcert=system`) the chain is checked against the system roots: the
  file `SSL_CERT_FILE` names, else the operating system bundle.
- SCRAM-SHA-256-PLUS binds to the server certificate (tls-server-end-point)
  through Beryl.
- **TLS 1.3 only.** A server that offers only TLS 1.2 is refused with an
  error that names the requirement (set `ssl_min_protocol_version =
  'TLSv1.3'`, PostgreSQL 12 or later). Tested on PostgreSQL 17.12 and 19.0.
- `-Duse_openssl` keeps the OpenSSL path for one release, for servers that
  stop at TLS 1.2 and for client certificates (`sslcert`, `sslkey`), which
  the Beryl path refuses with an error that names the flag.
  `-Dwithout_openssl` is no longer needed and changes nothing.
- The driver no longer requires `http` (it needed only `URI::Params`), which
  had pulled OpenSSL in through `HTTP::Client`.
- `amber db create` and `drop` keep the TLS parameters of the database URL
  (`sslmode`, `sslrootcert`, `ssl-mode`, `ssl-ca` and the rest) on their
  connection to the maintenance database.

## 0.27.0 - 2026-11-24

Grant 0.27.0 ships its own SQLite engine, written in Crystal
(`Grant::SQLiteEngine`), as an opt-in. An app that requires
`grant/adapter/sqlite/grant_engine` instead of `grant/adapter/sqlite` runs
every statement on the engine and links no C SQLite library, with no build
flag. Its database files are ordinary SQLite files: they open in the
`sqlite3` tool and pass `PRAGMA integrity_check`, and files the C library
wrote open in Grant. Apps that keep `require "grant/adapter/sqlite"` are
unchanged: the C library stays the default, and
`Grant.settings.sqlite_engine = :grant` moves them onto the engine.

Minimum Crystal: 1.19.0

### Grant's SQLite engine

Added:

- `Grant::SQLiteEngine`: the SQLite file format (reader, b-tree writer,
  rollback journal, WAL with C SQLite's `-shm` layout and locks, so engine
  and C processes can share a database), a parser for the SQL Grant, micrate
  and the Amber CLI emit, a planner and executor with SQLite 3.51.0's
  results, column names, error messages and result codes. Grant's whole
  SQLite suite passes on it.
- `require "grant/adapter/sqlite/grant_engine"`: the SQLite adapter on the
  engine alone. The program links no libsqlite3 and
  `Grant.settings.sqlite_engine` starts at `:grant`; `:libsqlite3` is refused
  with a message naming the require to add. `require
  "grant/adapter/sqlite/libsqlite3"` is the two-engine adapter under an
  explicit name. `-Dgrant_without_libsqlite3` still works.
- `Grant.settings.sqlite_engine` (`:libsqlite3` or `:grant`).
- SQL the engine now runs as C SQLite 3.51.0 does, each checked by a
  seeded random comparison with C: VIRTUAL generated columns (read, written,
  indexed, altered; 3,000 random tables, 0 differences); the date and time
  functions (`date`, `time`, `datetime`, `julianday`, `unixepoch`,
  `strftime`, `timediff`, every modifier; 500,000 calls, 0 differences); the
  JSON builders, editors and aggregates (`json_array`, `json_object`,
  `json_set`/`insert`/`replace`/`remove`, `json_patch`, `json_group_array`,
  `json_group_object`, the `jsonb_` forms; 150,000 statements, 0
  differences); `ANALYZE`, `sqlite_stat1`, `PRAGMA analysis_limit` and
  `PRAGMA optimize`; the backup API (`Connection#dump`) between any pair of
  engines and `VACUUM INTO`; `PRAGMA foreign_key_check`, `auto_vacuum`,
  `incremental_vacuum` and the `pragma_*` table-valued forms;
  `PRAGMA fullfsync` and `checkpoint_fullfsync` (F_FULLFSYNC on macOS).
- `scripts/check_sqlite3_linkage.rb` builds the default app workload on
  `grant_engine` with no flags and with the flag, and a control that must link
  libsqlite3.
- `scripts/sqlite_engine_durability_soak.cr`: a resumable multi-day soak
  (engine and C processes, kills, checkpoints, every acknowledged commit
  verified, `integrity_check` in `/usr/bin/sqlite3`).

Left out (each raises `Grant::SQLiteEngine::UnsupportedSQL` naming it):
window functions, RIGHT and FULL joins, `CREATE TABLE ... AS SELECT`,
triggers, virtual tables, `load_extension`.

Speed against libsqlite3 3.51.0 on the same machine: reads 1.03x to 4.5x as
fast; every query workload and WAL-mode model writes at least as fast.

Fixed (engine):

- A deferred transaction's first write waits out `busy_timeout` in WAL mode
  while another process holds the write lock, as C does; it used to fail at
  once with `database is locked`.
- Rollback-journal `synchronous` handling and journal headers with
  `journal_mode=OFF` match C.

Known differences from C SQLite (results are the same unless stated):

- Opening a read-only database file fails with code 14; C opens it read-only. (#106)
- An all-digit text literal of 1,952+ characters stays TEXT in a NUMERIC column; C stores REAL. (#106)
- Plain VACUUM inside a transaction, and `VACUUM unknown_schema`, succeed; C refuses both. (#106)
- VACUUM INTO copies pages (free pages included); C writes a compacted file. Rows, schema and integrity are equal. (#106)
- PRAGMA synchronous=... inside a transaction is accepted; C refuses. Unusual synchronous values are stored as given. (#105)
- The directory sync after creating a journal or WAL file (UNIXFILE_DIRSYNC) is not made. (#105)
- foreign_key_check row order differs from C for schemas with more than three tables (same rows). (#102)
- date(*) with a star argument is refused; C accepts it. (#103)
- The planner does not yet read sqlite_stat1, so index choice on an ANALYZEd database follows C's default estimates (results are the same; plans may differ). Follow-up packet G6_CATALOG_B2. ANALYZE sqlite_autoindex_<t>_1 of a WITHOUT ROWID table answers 'no such table'. (#107)
- JSON subtype is lost through a scalar subquery: json_array((SELECT json('[1]'))) gives ["[1]"], C gives [[1]]. Window use of JSON aggregates and jsonb_each/jsonb_tree are refused with a named error. (#109)
- `EXPLAIN QUERY PLAN` detail text differs (display only).
- A VIRTUAL column of REAL affinity reads REAL where C may read an integer after a sorter or index read (C's MEM_IntReal). (#108)

## 0.26.0 - 2026-11-22

An app on Grant 0.26.0 can be built with `-Dwithout_openssl -Dwithout_zlib`
and, on the SQLite and PostgreSQL adapters, link neither OpenSSL nor libz:
Grant's cryptography runs on Beryl and its DEFLATE and CRC-32 on Mica, both
in Crystal, and on Apple Silicon, Linux AArch64 and x86-64 Beryl's hashes and
ciphers use the processor's own instructions, at least as fast as OpenSSL.
**Encrypted attributes are now written in format version 2
(XChaCha20-Poly1305).** Values written by earlier Grant releases are still
read and are rewritten on the next save, but Grant 0.25.1 and earlier cannot
read version 2, so roll back only before new values are written.

### Grant's cryptography runs on Beryl, and `-Dwithout_openssl` links no OpenSSL

Behavior changes:

- **Encrypted attributes are written in format version 2.** `encrypts`
  now stores `header (1 byte) | nonce (24 bytes) | ciphertext | tag (16
  bytes)`: XChaCha20-Poly1305 under a key derived from the attribute key with
  HKDF-SHA256. A deterministic attribute takes its nonce from HMAC-SHA256 of
  the plaintext, so equal plaintext still gives equal ciphertext. Values
  written by Grant up to 0.25.1 (version 1, AES-256-CBC with HMAC-SHA256) are
  still read, under the current keys and every previous key, and are rewritten
  in version 2 the next time the record is saved.
- **A lookup on a deterministic attribute matches both formats.**
  `where(email: ...)`, `where_email` and `find_by_email` compare with the
  version 2 ciphertext and with the version 1 ciphertext Grant 0.25.1 and
  earlier wrote, so rows saved before the upgrade are still found. A unique
  index on a deterministic column sees a version 1 row and a version 2 row of
  the same plaintext as different values; re-save existing rows (or
  re-encrypt with `Grant::Encryption::MigrationHelpers`) before relying on
  that index for new writes.
- **Rolling back.** Grant 0.25.1 and earlier cannot read version 2 values. Roll back only
  before new values have been written, or keep the newer Grant.
- `Grant::Encryption::Cipher::VERSION` is now `2`; `VERSION_1`,
  `payload_version` and `encrypt_in_version_1` are new, and
  `MIN_PAYLOAD_SIZE` describes version 2 (`MIN_VERSION_1_PAYLOAD_SIZE` the
  earlier one). `Cipher::ALGORITHM` is removed.

Changed:

- Attribute keys (HKDF-SHA256), signed ids, `generates_token_for` tokens, the
  replica-selector cookie, advisory-lock ids, the query-cache key and
  PostgreSQL password authentication (md5 and SCRAM-SHA-256) are computed by a
  pinned copy of [Beryl](https://github.com/amberframework/beryl) under
  `src/grant/vendor` (`Grant::Beryl`, pinned by commit and per-file sha256 in
  `BERYL_VENDORED.json`). Every output is byte-identical to what OpenSSL
  produced; `spec/grant/encryption/cipher_formats_spec.cr` holds values
  captured from Grant 0.24.0.
- OpenSSL is used only for PostgreSQL TLS (and SCRAM-SHA-256-PLUS, which
  binds to the TLS certificate). An app built with `crystal build
  -Dwithout_openssl` links neither libssl nor libcrypto on the SQLite and
  PostgreSQL adapters; in such a build `sslmode=require`, `verify-ca` and
  `verify-full` raise `Grant::PQ::ConnectionError` naming the flag, and
  `sslmode=prefer` and `allow` connect without TLS.
  `scripts/check_openssl_linkage.rb` builds the probes and checks.

### Grant links no libz in an app built with `-Dwithout_zlib`

Grant's DEFLATE and CRC-32 now run on a pinned copy of
[Mica](https://github.com/amberframework/mica), in Crystal
(`src/grant/vendor`, under `Grant::Mica`, pinned by commit and per-file
sha256 in `MICA_VENDORED.json`), in place of Crystal's `Compress::Zlib` and
`Digest::CRC32`, which call libz:

- `encrypts body, compress: true` writes and reads its zlib stream
  (RFC 1950) with Mica. Rows compressed through libz by an earlier Grant read
  back unchanged, and an earlier Grant reads rows written now. The bytes of
  a newly compressed value can differ from libz's; they sit inside the
  ciphertext, which already differs on every write.
- A stored value whose compressed bytes are cut short or damaged raises
  `Grant::Encryption::Cipher::DecryptionError` (before: an error of the
  standard library's `Compress` classes).
- Constraint names (`Grant::Schema::Naming.digest`) and fixture ids
  (`Grant::TestFixtures.identify`) use Mica's CRC-32. The values are the
  same.

`scripts/check_zlib_linkage.rb` builds probe apps with `-Dwithout_zlib` and
fails if their binaries link libz; CI runs it. Without the flag, Crystal's
own HTTP code still reaches libz in any program that requires `http`.

### Also

- The vendored copy of Mica under `src/grant/vendor` (`Grant::Mica`) moves to
  amberframework/mica `37e8b019` (amberframework/mica#29, faster Inflate),
  pinned by commit and per-file sha256 in `MICA_VENDORED.json`. Only
  the decoder (`mica/deflate/inflater.cr`) changed: it inflates the same
  bytes faster.
- The vendored copy of Beryl under `src/grant/vendor` (`Grant::Beryl`) moves from
  `6eef806d` (B2, portable code) to amberframework/beryl `7d678c08`
  (F1, amberframework/beryl#3, and F2, amberframework/beryl#4), pinned by
  commit and per-file sha256 in `BERYL_VENDORED.json`. SHA-2, HMAC, AES-GCM,
  ChaCha20-Poly1305 and XChaCha20-Poly1305 run on the processor's SHA, AES,
  carry-less multiply and vector instructions on Apple Silicon, Linux AArch64
  and x86-64, and on portable code elsewhere; Beryl measures every hash, HMAC
  and AEAD at least as fast as OpenSSL 4.1.0 on an Apple M1 Max. The bytes
  each one produces are unchanged.

Minimum Crystal: 1.19.0.

## 0.25.1 - 2026-11-22

Minimum Crystal: 1.19.0

### Every regex in Grant runs on Mica

crystal-alpha 1.21.0-incremental-6 makes Mica the default `Regex` engine.
Mica runs in linear time and leaves out lookaround, backreferences, atomic
groups and possessive quantifiers. Grant 0.25.0 still had two patterns that
use them:

- **Fix: `where` with a union of arrays compiles on a Mica-default
  compiler.** `where(id: list)` where `list` is, for example,
  `Array(Int64) | Array(Range(Int64, Int64))` roots each member type in a
  macro, and the macro ran a pattern with lookbehind, a possessive
  quantifier and a nested lookahead. The compiler runs macro regexes on its
  own engine, so the build stopped with `lookbehind is not supported by the
  Mica regex engine`, and `-Duse_pcre2` did not help. The rooting is now
  three substitutions without lookaround (`Grant::Query::TypeNameRooting`);
  on PCRE2 they give the text the old pattern gave.
- **Fix: a table rebuild no longer raises on Mica.** The check for a column
  name inside a constraint, index or trigger
  (`Grant::Schema::TableRebuild::Scanner.mentions?`) built a lookaround
  pattern at run time, which raised `Regex::UnsupportedSyntaxError` on Mica.
  It now consumes the neighboring characters instead.
- The lookahead in `RAW_JOIN_TARGET` (`src/grant/query/joins.cr`) left Grant
  in 0.24.0. An app on Grant 0.23.4 or older that uses joins does not compile
  on a Mica-default compiler; upgrade to this release.
- The specs that compare Grant's hand-written text checks with the patterns
  they replaced now build each lookaround pattern at run time: on PCRE2 the
  comparison runs over the whole fuzz corpus, and on every engine the
  hand-written code is checked against fixed examples.
- CI checks every regex in `src`, `spec`, `scripts`, `bench` and `examples`
  against Mica's dialect (`scripts/check_regex_literals.cr` from
  amberframework/mica, pinned by commit), including code no spec reaches.

No API changes.

## 0.25.0 - 2026-11-22

Minimum Crystal: 1.19.0

### Grant links no GMP by default

**BigDecimal support is now opt-in.** An app with `BigDecimal` columns adds
`require "grant/big_decimal"` above `require "grant"`:

```crystal
require "grant/big_decimal"
require "grant"
```

Without that line such an app stops at compile time with a message that names
it. An app without decimal columns needs no change and no longer links libgmp.

Behavior changes:

- **Grant's default path requires `big` nowhere**, so an app without decimal
  columns links no libgmp. Before, eight source files required `big`, and
  every app linked GMP for its memory hook alone.
  `scripts/check_gmp_linkage.rb` builds probe apps and fails if their binaries
  link GMP; CI runs it.
- **BigDecimal support is opt-in with `require "grant/big_decimal"`, before
  `require "grant"`**: `BigDecimal` columns (`precision:`, `scale:`),
  `BigDecimal` and `Array(BigDecimal)` in `Grant::Columns::Type`, `BigDecimal`
  in `Grant::Schema::DefaultLiteral` and `Grant::Query::Builder::SumValue`,
  and `sum(as: BigDecimal)`. With the require, every one behaves as in 0.24.0.
  The require comes first because those types are fixed as Grant loads; an
  app that requires `big` before `grant` has the support without the file.
  `Grant::BIG_DECIMAL_SUPPORT` is true when it is compiled in.
- **To upgrade an app that has `BigDecimal` columns**, add
  `require "grant/big_decimal"` above its `require "grant"`. Without it, a
  `BigDecimal` column, `sum(as: BigDecimal)` and a late
  `require "grant/big_decimal"` stop at compile time with a message naming
  the require.
- **Without the support, the sum of an expression or joined column** is an
  `Int64` when it is a whole number in range and a `Float64` otherwise (it was
  an `Int64` or a `BigDecimal`). Sums of integer and float columns are
  unchanged, and `sum(as: Int64)` still raises for a sum with a fraction.
- `src/grant/converters/decimal.cr` is now
  `src/grant/converters/small_integer.cr` (`Grant::Converters::SmallInteger`)
  and `src/grant/big_decimal/decimal_converter.cr`
  (`Grant::Converters::Decimal`).

Fixes:

- **A `BigDecimal` column on MySQL reads every digit.** crystal-mysql decodes
  a DECIMAL as a `Float64`, so a value past about 17 significant digits came
  back rounded. Grant now reads a DECIMAL as the exact text MySQL sends.

## 0.24.0

Minimum Crystal: 1.19.0

### Grant links no PCRE2 by default

Behavior changes:

- **Grant's default path is regex-free.** Model definition, columns,
  attributes, associations, querying, saving, validating, logging, the
  migrator and the SQLite and PostgreSQL adapters use hand-written text checks
  (`Grant::TextMatching`, `Grant::CharacterClass`), so an app built on them
  links no libpcre2. Each check accepts and rejects exactly what the regular
  expression it replaces did, including Unicode `\w`/`\d`/`\s` and
  case-insensitive folds; `spec/grant/text` compares every one with its old
  pattern. `scripts/check_pcre2_linkage.rb` builds probe apps and fails if
  their binaries link PCRE2.
- **`\w`, `\d` and `\s` follow the PCRE2 10.43+ Unicode tables on every
  platform.** This is Grant's defined semantics: `\w` is a letter, a number, a
  nonspacing mark or a connector punctuation; `\d` is a decimal digit in any
  script; `\s` is Unicode white space. The tables are checked in as
  `src/grant/text/character_class_data.cr`, so the answers do not depend on
  the system's PCRE2. On a system with an older PCRE2 (10.42 on Ubuntu 24.04,
  whose `\w` leaves out combining marks such as U+0301 and connector
  punctuation such as U+203F, and whose Unicode version is older), Grant's
  checks differ from the regular expressions they replace for text holding
  those characters. `scripts/generate_character_classes.cr` regenerates the
  tables and requires PCRE2 10.43 or later; the specs compare Grant with the
  linked PCRE2 only where it is 10.43 or later and check the tables directly
  everywhere.
- **Regex features are opt-in with `require "grant/regex"`** (after
  `require "grant"`, before the models that use it): `validates_format_of`
  (and `validates ... format:`), Regex entries in `filter_attributes` and
  `Grant.settings.filter_attributes`, the SQLite `REGEXP` operator, and the
  `CommonFormats::EMAIL_REGEX`/`URL_REGEX` constants. Without the require,
  `validates_format_of` and a Regex `filter_attributes` fail at compile time
  with a message naming it, and SQLite reports `no such function: REGEXP`.
- `validates_email` and `validates_url` no longer go through
  `validates_format_of`; they call `CommonFormats.email?`/`url?` and need no
  opt-in. Their reflection options carry `format: :email`/`:url` in place of
  the `with:` pattern.
- `Grant.settings.filter_attributes` is now an
  `Array(Grant::AttributeFilter)` (`String | Grant::AttributeNamePattern`).
  With `grant/regex`, assigning an `Array(String | Regex)` still works.
- Internal pattern constants were removed: `Grant::Logs::STDLIB_FRAME`,
  `FRAME_LOCATION`, `TABLE_AFTER`; `Grant::QueryCache::LOCKING_READ`;
  `Grant::Transaction::SAVEPOINT_NAME_PATTERN`;
  `Grant::SecurePassword::DIGEST_FORMAT`; `Grant::Locking::Clause::PATTERN`;
  `Grant::Encryption::LogFilter::COMPARISON`, `IN_LIST`, `INSERT`,
  `PLACEHOLDER`; `Grant::Query::OrderSupport::RAW_DIRECTION`;
  `Grant::Query::Builder::ORDER_TERM`; `Grant::Query::JoinSupport::RAW_JOIN_TARGET`;
  `Grant::Query::SqlExpression::COLUMN_REFERENCE`, `COLUMN_FUNCTION`;
  `Grant::Schema::MYSQL_LITERAL_DEFAULT`; `Grant::SQLite3::REGEXP_FN`.

### Fixes

- `Model.all(clause, params)` with a raw clause that carries SQL after its
  condition (`ORDER BY`, `LIMIT`, `OFFSET`, `GROUP BY`, `HAVING`) runs the
  clause as written instead of wrapping it in `where` and appending a second
  `ORDER BY` (issue #43). Words inside single-quoted literals and
  double-quoted or backtick identifiers do not count, so
  `all("WHERE title = 'LIMIT'")` still filters inside the default scope.
- `Model.all`, `first` and `sole` recognize a raw `JOIN` in any case as a
  whole word outside quoted text (they matched only uppercase `"JOIN "`
  before), so `all("join children on ...")` runs as written.
- Polymorphic and STI loaders, `Grant::AssociationLoader`, and array
  conditions in `where` root the model types they generate with `::`, so an
  app model named like a Grant type (`Connection`) resolves to the app's
  class, completing the fix of #63 (PR #72).
- `Model.migrator` compiles in an app that requires only the SQLite adapter
  (the PostgreSQL table check no longer casts `DB::Any` to `Bool`).

### PostgreSQL driver fixes

- PostgreSQL `verify-ca` and `verify-full` now verify the certificate chain, with
  `verify-full` also checking the server host name. A configured
  `sslrootcert` is the trust source; otherwise the system certificate store is
  used. `require` remains encrypted without certificate verification, and
  strict TLS modes refuse servers that decline TLS.
- PostgreSQL response parsing and value decoding failures close the affected
  connection while server `ErrorResponse` frames continue to drain through
  `ReadyForQuery`.
- PostgreSQL bound statements support up to 65,535 parameters and reject larger
  counts before writing the extended-query messages. Startup and cleartext
  password message lengths count UTF-8 bytes.

### Grant owns its Postgres and SQLite drivers

Behavior changes:

- **The PostgreSQL and SQLite drivers now live inside Grant**
  (`src/grant/drivers`, from crystal-pg 0.30.0 and crystal-sqlite3 0.23.0;
  see `PROVENANCE.md` in each directory). `crystal-db` is Grant's only
  database dependency for these two; MySQL stays on its external shard.
  `require "grant/adapter/pg"` and `require "grant/adapter/sqlite"` work as
  before, and an app may still depend on the public `pg` or `sqlite3` shard.
- Apps that name the driver's types must use the new constants:
  `PG::Numeric` becomes `Grant::PG::Numeric`, `PQ::PQError` becomes
  `Grant::PQ::PQError`, `SQLite3::Exception` becomes
  `Grant::SQLite3::Exception`.
- **Postgres statements are now named.** Each statement object parses once
  per connection and later calls send only Bind, Describe, Execute and
  Sync. `prepared_statements: false`, for connection poolers, sends every
  statement unnamed as before. A statement the server rejects at Bind
  because its copy is stale (a changed column type, `DEALLOCATE ALL`)
  re-parses and retries once outside a transaction; inside a transaction
  the error reaches the caller and the statement re-parses on its next use.
  A named statement keeps the parameter types from its first parse, so a
  column changed between types with a cast Postgres applies by itself
  (`timestamp` to `timestamptz`) reinterprets values on connections that
  already hold that statement; recycle the pool after such a migration.
- **Postgres connections to this machine no longer negotiate TLS by default.**
  A Unix socket, `localhost`, or a loopback address (127.0.0.0/8, ::1) with
  no `sslmode` in the URL now uses `sslmode=disable`; any other host keeps
  `prefer`, and an explicit `sslmode` always wins.

### Minimum Crystal version

Behavior changes:

- **Grant now requires Crystal 1.19.0 or newer** (shard.yml
  `crystal: ">= 1.19.0, < 2.0.0"`, previously `>= 1.6.0`). Grant already
  failed to compile on older Crystal because it calls `Time.instant`, added
  in Crystal 1.19.0.

  Apps on Crystal 1.6 through 1.18 must upgrade Crystal or stay on an older
  Grant release. CI now builds and runs the SQLite suite on the declared
  minimum, and checks that the minor version below it does not compile
  (`docs/RELEASING.md`).

Fixes:

- Pool parameters in a connection URL are no longer replaced by Grant's
  defaults (#65). `DATABASE_URL=postgres://...?max_pool_size=4` registered
  with `Grant::Connections <<` used to open a pool of 25, because
  `ConnectionSpec#build_pool_url` always wrote the registry's values. Each
  setting now comes from, in order: the value passed to
  `establish_connection` (or assigned to the spec), the URL, then Grant's
  default. Apps that never put pool parameters in the URL see no change.
- The `run_callbacks` macro in `src/grant/callbacks.cr` no longer puts a
  macro variable right before a macro tag (`%result{% else %}`). Parsers
  before Crystal 1.21.0 (crystal-lang/crystal#16879) rejected that with
  `unexpected token: "SPACE"`, so Grant compiled only on 1.21. The expansion
  is unchanged.
- The first `save` in a generated Amber V2 app no longer crashes with
  `Invalid memory access ... at address 0x10`. Each model class had its own
  copy of the replica-lag tracker mutex, declared in `macro included`. When a
  model is first built in an instance variable initializer (`@pet = Pet.new`
  in a scaffold controller), Crystal creates the model's copy of each
  inherited class variable before it reads class variable initializers, and
  that copy is never initialized. The tracker registry, its mutex and
  `replica_lag_threshold` now live on `Grant::ConnectionManagement`, one set
  for every model, still kept per model and database/shard. The same flaw
  dropped a `default_scope` on a subclass of the declaring model and could
  zero other inherited class-level settings, so `_has_default_scope?`,
  `multitenant_column` and the association metadata are now methods, and
  `attribute_definitions`, `token_for_definitions`, `lock_optimistically`,
  the aggregation metadata and the encrypted-attribute registry start as `nil`
  and are built on first use.

### ActiveRecord parity, wave 6b: performance and schema

Parity moves from 370 to 382 complete features (89.8% to 92.7% of applicable).
Two performance batches undo most of the cost the parity work added, and
three batches close schema, type, logging and MySQL gaps.

- **Runtime:** rows hydrate by ordinal through a column plan built once per
  result set. Find by primary key reuses a kept statement. Dirty tracking is
  lazy, so a record that is never changed allocates no tracking hashes. On
  SQLite (`bench/lifecycle_bench.cr`, 2,000 records), heap per operation is
  now below the pre-parity release (origin/main):
  - find: 1.6 KB, against 5.2 KB;
  - 100-row page: 27 KB, against 60 KB;
  - load of 2,000 rows: 1.29 MB, against 3.40 MB.

  Mean time is lower too (find 4.0 µs against 5.4 µs; load 1.13 ms against
  2.46 ms).
- **Fewer statements:** a create runs BEGIN, INSERT, COMMIT. SQLite reads the
  new id from the insert result instead of running
  `SELECT LAST_INSERT_ROWID()`. A clean save runs no SQL.
- **Compile memory:** association preloading is reachable only from
  `includes`, `preload`, `eager_load` and `Grant::Preloader`. Association
  writers are per-model methods reached only from mass assignment. WHERE
  predicates render through one model-independent renderer. Inherited
  scoping no longer instantiates per pair of models. Two measurements:
  - 200 associated models with one query: 13.4 GB to 1.7 GB of semantic
    compile memory;
  - `association_regressions_spec.cr` debug build: 9.7 GB to 6.9 GB.

  `docs/compile_memory.md` has the method and the remaining targets.
- **Schema and types:** BigDecimal columns (`precision:`, `scale:`), Int8,
  Int16 and Bytes columns, and `limit:` on integer columns. Opt-in
  `constraint:` on `belongs_to` and `validates_uniqueness_of` makes
  `Model.migrator.create` emit FOREIGN KEY and UNIQUE.
  `Grant::Schema::TypeCatalog` is new.
- **PostgreSQL arrays and JSON:** `Array(Time)` columns,
  `where.array_length`, `array_append_all`/`array_remove_all` and GIN index
  helpers. `store_accessor` on JSON columns, `type: :jsonb`, and the
  `where(data: {a: 1})` containment shorthand.
- **Encryption:** `encrypts ..., lazy: true` decrypts on first read.
- **Query logs:** raw `exec`/`query`/`scalar`, counters,
  `insert_all`/`upsert_all` and the cache-version query are tagged. Verbose
  logs label writes by model.
- **Migrations:** on SQLite, `change_column_default` and NOT NULL
  `add_timestamps` rebuild the table. `ar_internal_metadata` protects
  `drop_and_create`. Schema-qualified names work across all three databases.
  MySQL catalog reads are fixed, and advisory locks, migrations and
  introspection are verified against a live MySQL 9.2 server.

Not met:
- `bench/relation_chain.cr` is 2.57x (target 1.5x).
- The compile-memory slope is 19.5 MB per queried model (target 7.7).
- The one-model debug build needs 1.8 GB (target 1.3 GB).

Behavior changes:

- Per-record write logs ("Record created", "Record updated", "Record
  destroyed", "Columns updated") are logged at debug instead of info.
- A save sends BEGIN with its first statement; a save that runs no
  statement publishes no transaction events.
- Calling `Grant::AssociationLoader.load_associations` or `batch_load`
  directly on a model never loaded through
  `includes`/`preload`/`eager_load` raises `Grant::PreloadNotEnabledError`;
  call `Grant::AssociationLoader.enable(Model)` first.
- `Grant::Columns::Type` gains BigDecimal, Int8, Int16, `Array(BigDecimal)`
  and `Array(Time)`; `DirtyValue` gains `Array(Time)`.
- Int32/Int64 columns with `limit:` read through
  `Grant::Converters::SmallInteger`. A PostgreSQL DSL `integer limit:`
  outside 1..8 raises `InvalidDefinition`.
- JSON::Any columns are always watched for in-place mutation.
- A column `type:` other than `:jsonb` on a JSON::Any column is a compile
  error.
- Raw `Model.exec`/`query`/`scalar` and `Grant.connection` calls write the
  SQL log entry at debug.
- Verbose log labels for adapter writes use the model name instead of the
  table name.
- `Schema::ColumnInfo#default` on MySQL is SQL text: string and temporal
  literals come back quoted.
- On SQLite, `change_column_default` and NOT NULL `add_timestamps` rebuild
  the table instead of raising `UnsupportedOperation`.
- `Model.migrator.drop_and_create` raises
  `Grant::Schema::ProtectedEnvironmentError` in a recorded protected
  environment unless `force: true`.
- `where(json_column: {...})` raises `ArgumentError` for a value with no
  JSON form instead of failing to compile. A custom type must include
  `JSON::Serializable` to be used there (`json_contains` still accepts any
  `to_json`).
- MySQL `change_column` keeps the current default, and
  `CURRENT_TIMESTAMP` defaults on `DATETIME(n)` render
  `CURRENT_TIMESTAMP(n)`.

### ActiveRecord parity, wave 6a

Parity moves from 320 to 370 complete features (77.7% to 89.8% of applicable).
32 features are partial and 10 are missing (the deferred list in
`docs/parity/ROADMAP.md`). This wave closes partial rows in validations,
attributes, querying, associations and connections.

- **Validations:** numericality reports `:not_a_number`, `:not_an_integer`
  or `:out_of_range` from the raw input when text is mass-assigned to a
  typed numeric column, and adds `only_numeric:`. Length and comparison
  validators add one typed error per failed bound with `count:`.
  Inclusion, exclusion, format and uniqueness errors carry `value:` in
  `errors.details`. `validates_with` keeps its options, and
  `Grant::TypedValidator(T)` is new.
- **Errors and I18n:** `Errors#details_for`; `Grant::I18n.with_locale` sets
  a fiber-local locale, and the message caches are keyed by locale.
- **Dirty tracking:** typed `<attr>_was`, `_change`, `_previously_was` and
  `_in_database` through converters (new `Converter.from_db`), plus
  `<attr>_came_from_user?`. `changed` returns names, and
  `changed_attributes` returns name => original value.
- **Attributes:** `Model.statuses` returns the enum mapping; signed ids on
  every model, including composite keys. `timestamps precision:`,
  date-granular `created_on`/`updated_on`, and a runtime
  `record_timestamps=`. `alias_attribute` works in `find_by`, `order`,
  `pluck`, `select` and `where`. `ModelName` gains `plural`, `collection`,
  `route_key`, `singular_route_key` and `human(count:)`.
- **Querying:** association scopes apply in `joins`, `left_joins`,
  `where.associated` and `where.missing`. A table reached twice is aliased
  automatically. `merge` appends ORDER BY. `unscope`, `only` and `except`
  cover every component. `reorder`, `reselect` and `regroup` accept every
  argument form. `Relation#update`/`update!` take hash, id and id-list
  forms. `Model.scoping` applies to `new`/`create` and reaches STI
  subclasses.
- **Associations:** collections are chainable SQL relations (order, limit,
  pluck, aggregates, joins, batches). They gain ordinal finders that read
  with LIMIT, plus `find_or_create_by`, `find_or_initialize_by` and
  `create_or_find_by`. The `has_one`, `has_many`, through and polymorphic
  writers persist immediately on a saved owner. `<singular>_ids` is typed.
  Built records show up in reads. Scoped `dependent:` touches only the
  scoped rows.
- **Connections and sharding:** `ConnectionRegistry.verify!` and
  `verify_all!` check `connects_to` at boot. `connected_to(database:
  {reading: ...})` accepts a role hash. Sharded models read
  `connects_to(shards:)`. Range and time-range shard pruning is new, and
  `prohibit_shard_swapping` is enforced everywhere. `database_tasks: false`
  is honored. Idle pooled connections are verified lazily
  (`verify_idle_after`, 30 s by default). `NoDatabaseError` and
  `ConnectionFailed` replace raw driver errors.
- **Tooling:** `scripts/spec-groups.sh` and the regression gate compile with
  `--incremental` (6.0 GB to 4.5 GB cold and 3.2 GB warm on
  `spec/grant/types`). `bench/lifecycle_bench.cr` compares raw crystal-db,
  `DB::Serializable`, the current Grant, origin/main and Granite v0.23.4
  across create, find, query, update and destroy.

Not met: `bench/relation_chain.cr` measures 2.98x against its 1.5x target,
so "Relation immutability" stays partial.

Behavior changes:

- `Errors#to_json` emits the ActiveRecord shape `{"attr": [messages]}`;
  the old list shape is `Errors#to_json_list`.
- `validates_length_of` adds `:too_short`, `:too_long` or `:wrong_length`
  instead of one combined message. Use the `too_short:`, `too_long:` and
  `wrong_length:` options for per-kind messages.
- `validates_comparison_of` adds one typed error per failed constraint
  instead of one `:comparison` error. A nil value adds `:blank`.
- `only_integer:` rejects a Float even with no fraction (`8.0`).
- Unconvertible text on a column with an unconditional numericality
  validator gives validation errors instead of `Grant::ConversionError`.
- A `validates_with` error without a type takes the validator's kind (it
  was `:invalid`). `strict:` leaves no errors behind.
- `changed_attributes` returns `Hash(String, DirtyValue)`; the old
  `Array(String)` is `changed`.
- `Model.statuses` returns `Hash(String, Enum)`; use `Status.values` for
  the list.
- Enum bang setters save new records too; `assign_<member>` assigns only.
- Array columns are always watched for in-place mutation.
- A clean save of an optimistic-locked model issues no SQL. Locked models
  write only changed columns.
- `created_on`/`updated_on` are stamped as dates.
- The generated `<attr>_previously_was`, `_in_database`,
  `_change_to_be_saved` and `saved_change_to_<attr>` methods return the
  column type.
- `assign_attributes` and `attributes=` raise `Grant::UnknownAttributeError`
  for unknown keys.
- `merge` appends the merged relation's ORDER BY instead of replacing it.
- `unscope(:joins)` drops only inner and raw joins; use `:left_joins` for
  LEFT JOINs.
- Association joins include the association's scope in the ON clause, and
  self-referential joins are aliased.
- `ShardedQueryBuilder#on_shard` and `#on_all_shards` return a copy; use
  `on_shard!` or `on_all_shards!` to pin in place.
- `Model.new` and `create` inside `Model.scoping` start from the scoping
  relation's attributes.
- `<singular>_ids` returns the typed key array, and `<singular>_ids=` saves
  each added record.
- `owner.profile = x` and `owner.posts = [...]` write immediately on a
  saved owner and apply `dependent:` to the records they displace.
- Unsaved built records appear in reads of an unloaded collection.
- `AssociationCollection#sum(Symbol | String)` is the SQL aggregate.
- Scoped `dependent:` affects only the scoped rows.
- `connects_to` owns its class's whole declaration: unnamed roles and shards
  are no longer inherited.
- Shard swaps inside `prohibit_shard_swapping` raise
  `Grant::ShardSwappingProhibited`.
- An explicit `connected_to(database:)` overrides the model's role map.
- A refused connection raises `Grant::ConnectionFailed` or
  `Grant::NoDatabaseError` instead of the driver exception.
- A failed bare `Adapter#open` reports its statement in
  `StatementInvalid#sql`.
- `RangeResolver` raises typed `Grant::Sharding` errors.
- A sharded model with no active shard uses its `:default` shard when one
  is declared.

### ActiveRecord parity, wave 5

Parity moves from 308 to 320 complete features (74.8% to 77.7% of applicable).
The 10 features still missing are the ones deliberately deferred in
`docs/parity/ROADMAP.md` (views, generated columns, hstore and range types,
pluggable encryption, custom callback chains, lazy transactions, session
variables, `disable_joins`).

- **Database tasks:** `Grant::Tasks::Database` with `create`, `drop`,
  `purge`, `migrate`, `rollback`, `status`, `seed`, `schema_dump`,
  `structure_dump`, `schema_load`, `setup`, `reset`, `prepare` and
  `truncate_all` (one multi-table `TRUNCATE` on PostgreSQL), per named
  connection, with protected-environment guards. The `amber` CLI commands
  are a thin wrapper in amber_cli.
- **Schema dump and load:** `Grant::Schema::Dumper` writes a Crystal
  `Grant::Schema.define` file (columns, keys, indexes, constraints, comments,
  PostgreSQL enums and extensions) with a fixed number of catalog queries, or
  a SQL structure file. `Grant::Schema.format` picks `:crystal` or `:sql`.
  Crystal schema and seed files are compiled into the task program, not
  interpreted.
- **Seeds:** `Grant::Seeds.define`, `run`, and idempotent `load_once`.
- **Generator API:** `Grant::Schema::Generator` parses `AddXToY`,
  `RemoveXFromY`, `CreateXs` and `CreateJoinTableXY` plus `name:type:index`
  attributes and renders the migration class.
- **Composite keys:** composite primary keys now create, update, destroy,
  reload and touch through the whole key; `find` by tuple and arrays of
  tuples with row-value `IN`; `query_constraints` so every write carries the
  extra predicates (optimistic locking included); and tuple foreign keys on
  `belongs_to`, `has_one` and `has_many` with batched preloading.
- **Associations:** `build_<assoc>`, `create_<assoc>` and `create_<assoc>!`
  for `belongs_to` and `has_one`; nested `has_many :through` (read-only);
  `source_type:` over a polymorphic source; and association options
  checked at compile time.

Behavior changes:

- An unknown association option (a typo, or an unsupported option such as
  `required:`, `order:` or `readonly:`) is now a compile error listing the
  valid options; before, it was silently ignored. `source_type:` without
  `through:` is a compile error too.
- Composite-key models now insert on `save`; before, `save` inserted nothing.
- An explicit `auto:` on a primary key column is now honored; before, the
  column macro silently replaced it with `false`.
- `reload_<assoc>` on a `:through` association also resets the through
  association, so it no longer returns stale join rows.
- Models now define `build_<assoc>`, `create_<assoc>` and `create_<assoc>!`
  for each non-polymorphic `belongs_to` and `has_one`; a method of the same
  name defined later in the class still overrides them.

### ActiveRecord parity, wave 4

Parity moves from 283 to 308 complete features (68.7% to 74.8% of applicable).

- **Schema DDL:** `add_index`/`remove_index`/`rename_index` and a model-level
  `index` declaration (unique, partial `where:`, `using:`, order, opclass,
  `include:`, expression, `concurrently` with `disable_ddl_transaction`);
  foreign key, check, unique and exclusion constraints with `validate: false`
  then `validate_*` on PostgreSQL; `add_column`, `remove_column`,
  `change_column`, `change_column_null` with backfill, and
  `change_table(bulk: true)`; `rename_table` (the PostgreSQL sequence and key
  index follow) and `rename_column` (default-named indexes follow);
  `create_join_table`, `add_reference` (polymorphic), table and column
  comments, and PostgreSQL enums and extensions. SQLite changes it cannot
  `ALTER` in place go through a table rebuild (`Grant::Schema::TableRebuild`).
- **Migrations:** `Grant::Schema::Migration` (`up`/`down`/`change`,
  `reversible`, `revert`, automatic inverses and `IrreversibleMigration`),
  `MigrationContext` (migrate to a version, rollback, redo, status, pending
  checks, `maintain_test_schema!`), a `schema_migrations` table read in one
  query, environment protection via `ar_internal_metadata`, and migrations
  held under an advisory lock (`Grant.with_advisory_lock`). Existing Micrate
  `.sql` files and the `micrate_db_version` table keep working.
  `MultiDatabaseMigrator` migrates named connections, shards and schema
  tenants with bounded parallelism and a skew report.
- **Types:** PostgreSQL array predicates (`array_contains`, `array_overlaps`,
  `array_contained_by`, `any`) that bind one array parameter; `JSON::Any`
  columns (jsonb on PostgreSQL, JSON text on SQLite) with `json_contains`,
  `json_path` and `json_has_key`; and time-ordered keys via
  `uuid_version: :v7`.
- **Queries:** `from` (a subquery, raw SQL or CTE name as the source) and
  `with` / `with_recursive` common table expressions, with bind order
  preserved and a depth guard on recursive CTEs.
- **Associations:** `delegated_type` with predicates and readers that never
  query, and preloading with one query per stored type.
- **Testing and logging:** `Grant::TestFixtures` (YAML fixtures, label-hashed
  ids, one bulk `INSERT` per table), `Grant::QueryLogs` (trailing SQL comment
  tags, sqlcommenter format), and verbose query logs with the calling source
  line in debug builds.

Behavior changes:

- A column typed `JSON::Any` now gets `Grant::Converters::JsonDocument` by
  default; before, such a column did not compile.
- `Model.find(String)` casts to the key type for UUID primary keys, so
  invalid UUID text returns `nil` without querying the database.
- `only(...)` now drops a `from` source and CTEs unless they are named, as in
  ActiveRecord.

### ActiveRecord parity, wave 3

Parity moves from 227 to 283 complete features (55.1% to 68.7% of applicable).

- **Locking:** `with_lock` returning the block's value, lock clauses
  (`FOR SHARE`, `NOWAIT`, `SKIP LOCKED`), `locking_column`,
  `lock_optimistically`, and version-checked `destroy` and `touch`.
- **Errors and validations:** an ActiveRecord-shaped `Errors` object
  (`of_type?`, `where`, `details` with options, humanized `full_messages`),
  message generation with I18n hooks (`human_attribute_name`), uniqueness
  `conditions:`, and one numericality error per failed constraint.
- **Callbacks:** `run_callbacks`, `after_save_commit`, `on:` for commit
  callbacks, `prepend:`, and one commit dispatch per record per transaction.
- **Queries:** a fiber-local query cache with an Amber V2 pipe, bounded async
  queries (`async_pluck`, `async_exists?`, ...), and scoping blocks.
- **Attributes:** enum prefixes, suffixes and `not_` scopes, `normalizes` on
  any type with query coercion, and typed `store_accessor`.
- **Passwords:** `has_secure_password` (optional `require
  "grant/secure_password"`, stdlib bcrypt, no new dependency).
- **Associations:** autosave with validation, `mark_for_destruction`, nested
  attributes for `belongs_to`, `dependent:` checks at compile time,
  `restrict_with_error`, counter caches with `reset_counters`, and touch on
  foreign-key change and destroy.
- **Sharding:** routed queries inside `with_shard`, merged ordered
  pagination, correct scatter aggregates (average from sum and count),
  instance routing, and shard-key immutability.
- **Configuration:** request middleware for reader/writer and shard
  selection, and declarative database configurations with per-name
  `*_DATABASE_URL` overrides.
- **Schema:** a create-table DSL, full type mapping (Int8/16, BigDecimal
  precision and scale, Bytes, Date, JSON), `default_sql`, and column options.
- **Encryption:** previous schemes for key rotation, `ignore_case`,
  compression, transparent same-name columns with deterministic `where`,
  fiber-local encryption context, and keyset-batched migration helpers.
- **Tooling:** `make spec` runs the suite in small groups
  (`scripts/spec-groups.sh`); a whole-suite `crystal spec` needs about 20 GB.

**Breaking changes (migration notes):**

- Primary keys default to `auto: true` only for integer and UUID types; a
  String key is a natural key.
- `lock!` and `with_lock` raise `UnsavedChangesLockError` on a dirty record
  (pass `force: true`), and `lock!` outside a transaction raises on PG and
  MySQL. Stale optimistic `destroy` and `touch` raise `StaleObjectError`.
- `full_messages` humanize attribute names ("First name"); numericality adds
  one error per constraint; `Errors#details` entries carry their options.
- Commit callbacks run once per record per transaction.
- `normalizes` runs in the setter, not before validation. Enum bang setters
  (`published!`) save persisted records.
- `has_many` validates new children on owner save; built children and new
  `belongs_to` parents are saved with the owner. Nested attributes raise
  `RecordNotFound` for ids outside the association.
- Queries inside `with_shard` target only that shard. Changing a persisted
  record's shard key raises `ShardKeyChangedError` (use `move_to_shard`);
  cross-shard joins raise `CrossShardJoinError`.
- Encryption migration helpers return counts and batch by key.

### ActiveRecord parity, wave 2

Parity moves from 137 to 227 complete features (33.3% to 55.1% of applicable).

- **Validations:** a unified `validates :a, presence: true, length: {min: 2}`
  macro, validation contexts (`on: :publish`, `valid?(:custom)`,
  `save(context:)`), `strict:`, `validate!`, multi-attribute macros,
  `validates_each` blocks, and condition arrays.
- **Persistence:** partial updates (a clean `save` issues no SQL),
  primary-key `==`/`hash`, `dup`, `attr_readonly`, destroyed-record guards,
  `touch(time:)`, `no_touching`, `record_timestamps`, and set-based
  `update_counters`.
- **Finders and creators:** `find(ids)` in one query, `find_or_create_by!`,
  `create_or_find_by` on a savepoint, relation-level `find_by`/`find_sole_by`,
  `create_with`, and block and array `create`.
- **Bulk writes:** `insert_all`/`insert_all!`/`upsert_all` with `unique_by`,
  `update_only`, `returning`, and chunking under each adapter's bind limit.
- **Queries:** endless and beginless ranges, `merge` replacement, `rewhere`,
  `unscope`, `where.associated`/`where.missing`, nested hash conditions,
  relation `or`/`and`, typed and grouped aggregates, `count(:col)`, typed
  `pluck`, nested and raw joins, `left_outer_joins`, NULLS FIRST/LAST,
  `in_order_of`, readonly relations, and keyset batching (`find_each` with
  `cursor:`, `in_batches` yielding relations).
- **Schema and attributes:** schema introspection with a schema cache,
  `verify_schema`, attribute introspection (`attributes`, `[]`, `slice`,
  `alias_attribute`, `*_before_type_cast`), cache keys, and a filtered
  `inspect`.
- **Instrumentation:** typed notifications for SQL, transactions and
  instantiation, plus spec helpers (`assert_queries`, a transactional wrapper,
  truncation helpers).
- **Connections:** pool stats, pool exhaustion errors, health recovery,
  replica routing and failover, read-only reconnection retries, and
  `with_connection` pinning.
- **Associations:** has_many :through writers, `has_and_belongs_to_many`,
  `<name>_ids`/`<name>_ids=`, collection `build`/`create` with inverses, and
  dependent-aware `delete`/`delete_all`.

**Breaking changes (migration notes):**

- Bare `valid?` uses the `:create` context for new records and `:update` for
  persisted ones. `valid?(context: :save)` runs every validator.
- `save` writes only changed columns; opt out with `partial_updates false`.
  `update_counters` no longer bumps `updated_at` unless `touch: true`.
- `dup` returns a new, unsaved record. Assigning an `attr_readonly` column on
  a persisted record raises `ReadonlyAttributeError`.
- `insert_all` skips duplicates by default and returns records with primary
  keys (RETURNING) where supported. Rows with mismatched keys raise
  `ArgumentError`.
- `sum`, `avg`, `min` and `max` return typed results (Int64 for integer
  columns) and a Hash for grouped relations instead of a wrong scalar.
- `in_batches` yields a relation. `find_each` pages by keyset (default batch
  size 1000) and never by OFFSET.
- `rewhere` keeps conditions on other columns; `merge` replaces conflicting
  equality conditions; `reverse_order` on an unordered relation sorts by
  primary key descending.
- Collection `delete_all` follows the association's `dependent:` strategy
  (nullify by default). `destroy_all` returns the destroyed records.
  `<name>_ids=` raises `RecordNotFound` for unknown ids. `create` on an unsaved
  owner raises `OwnerNotSaved`.
- `regenerate_<token>` persists the new token; `assign_new_<token>` keeps the
  old in-memory behavior. A missing signing secret raises
  `MissingSigningSecret` instead of returning nil.
- `Model#inspect` prints only column values and filters encrypted and
  configured attributes.
- Connection pools keep idle connections up to `pool_size`, and lost
  connections during writes raise instead of silently retrying.

### ActiveRecord parity, wave 1

Parity moves from 98 to 137 complete features (23.8% to 33.3% of applicable).
See `docs/PARITY.md` and `docs/parity/ROADMAP.md`.

- **Errors:** a `Grant::ErrorBase` taxonomy matching ActiveRecord
  (`RecordInvalid`, `RecordNotUnique`, `InvalidForeignKey`, `NotNullViolation`,
  `ValueTooLong`, `StatementInvalid` with redacted binds, `Deadlocked`,
  `LockWaitTimeout`, `SerializationFailure`, connection errors). Driver errors
  are translated by SQLSTATE/errno in the rescue path only.
- **Adapters:** capability predicates (`supports_json?`, ...), `adapter_name`,
  cached `database_version`, an adapter matrix doc, and a single-pass
  placeholder rewriter (2 to 11 times faster) with `??` as a literal `?`.
- **Relations:** chain methods return copies (bang forms mutate), `Model.all`
  is a lazy relation, loaded records are memoized, `take`/`last(n)`/ordinal
  finders, and `many?`/`one?`/`none?`/`empty?` use LIMIT probes.
- **Dirty tracking:** `saved_change_to_<attr>?(from:, to:)`, `changes_to_save`,
  `attributes_in_database`, `restore_<attr>!`, `clear_changes_information`,
  `attribute_will_change!`, and opt-in mutation detection.
- **Transactions:** joinable nesting, `requires_new` savepoints, typed return
  values, `Transaction::Handle` with `after_commit`/`after_rollback`,
  `after_all_transactions_commit`, and isolation errors on nested blocks.
- **Connections:** `connects_to(database: {writing:, reading:})`, a reading role
  that prevents writes, `connected_to?`, `connected_to_many`,
  `prohibit_shard_swapping`, abstract-class inheritance, and fiber-local
  context without a global mutex.
- **Sharding:** stable FNV-1a hash routing, any shard count up to 256, typed
  resolver errors, and Time-keyed range routing.
- **Associations:** preload honors association scopes and default scopes,
  has_one :through and polymorphic `as:` preloading, nested `includes`,
  reflection (`reflect_on_association`), `reload_<name>`/`reset_<name>`,
  strict loading modes, automatic inverses, and chunked IN lists.

**Breaking changes (migration notes):**

- Chain methods no longer mutate the receiver: assign the result, or use the
  bang form (`where!`, `order!`, ...). `Model.all` returns `Builder(Model)`;
  call `to_a` for an Array.
- Unordered SELECTs no longer add `ORDER BY <pk> DESC`. Set
  `Grant.settings.implicit_order = true` to keep it for one release.
- `transaction(requires_new: true)` opens a SAVEPOINT. The old
  separate-connection mode is `transaction(independent: true)`. A plain nested
  block joins the parent. Transactions return the block value (`T?`).
- `save!`/`create!`/`update!` raise `Grant::RecordInvalid` with
  "Validation failed: ..." messages. Driver errors surface as
  `Grant::StatementInvalid` subclasses instead of raw driver exceptions.
- SQLite connections enforce foreign keys and default file databases to WAL,
  `busy_timeout=5000`, and `synchronous=normal`. URL parameters override.
- Hash-sharded data placed by the old process-seeded hash must be re-homed:
  resolve each row's shard with the new resolver and move it.
- `connected_to(role: :reading)` raises `ReadOnlyError` on writes, and
  `:primary` aliases the writing role.
- `includes`/`preload`/`eager_load` raise `AssociationNotFoundError` for unknown
  names; loaded associations respect scopes; `reload` clears loaded
  associations.

- Re-audit the ActiveRecord 8 parity tracker against the code. It now tracks
  424 features (was 234); 54 rows previously marked complete had gaps and are
  now partial. The headline is 98 complete of 412 applicable (23.8%).
  `docs/parity/ROADMAP.md` orders the open rows into implementation waves.
- **Breaking:** `Model.count`, relation counts, and association `count`/`size`
  return `Int64`. Comparisons with integer literals continue to work; callers
  that annotate these results as `Int32` must update.
- Keep the deprecated `connection_config(**options)` method available as a
  forwarding alias for `configure_connection(**options)`.
