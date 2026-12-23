This release fixes faults in foreign keys on Grant's own SQLite engine. They could store a row without its parent, or
change references when a table is dropped, without an error.
In this text, "C" is the original SQLite library, which is written in C.

**Who is affected:** apps that `require "grant/adapter/sqlite/grant_engine"` and use `foreign_keys`. New SQLite apps made by
amber_cli 2.0.19 and later use this engine, in `config/database.cr`. Apps on the C SQLite library
(`require "grant/adapter/sqlite"`), PostgreSQL or MySQL are not affected.

**Three older faults that can lose data are still open:** restoring with `dump` while the database is open, attached files
that another program writes, and files with UTF-16 text. Their entries under "Known bugs" say how to avoid them.

### Who should upgrade first

| Your app | What can go wrong in 0.32.2 |
|---|---|
| Uses `foreign_keys` on a file that already holds rows without a parent | A new row without its parent is stored beside a repaired one (#491) |
| Has a foreign key whose two columns have different types, or a child with `REFERENCES p` where the index of p's primary key has another collation than its column | A DELETE or UPDATE of the parent misses children, or a row without its parent is stored (#413) |
| Rebuilds a table with its own SQL while `foreign_keys` is on | COMMIT can succeed while a row still waits for its parent, and keep references that the DROP set to NULL (#497) |
| Relies on triggers when it drops a table | The triggers of the rows that the DROP deletes or changes in other tables did not run (#353) |

Coming from 0.32.1 or earlier? Read the [notes of 0.32.2](https://github.com/crimson-knight/grant/releases/tag/v0.32.2)
first. They have the checks and the repairs for files that those versions wrote.

### What to do

1. **Stop the app and every other program that uses the files, such as workers and scheduled jobs. Keep them all stopped
   until step 5**: what they store after the copy would be lost. Copy each database file, with any `-wal` and
   `-journal` file beside it, into an empty folder of its own. Keep the file names. **If any file cannot
   be copied, stop here.** Keep the originals, and do every later step on the copies.
2. Move to Grant 0.32.3: pin it, run `minecart update grant` and build the app, but do not start it.
3. Check each copy with the `sqlite3` program, also of the files that the app attaches. Make sure first that the copy
   is there, because the program makes a new, empty file for a wrong name. Here the folder is `check`:

   ```sh
   ls -l check/app.db && sqlite3 check/app.db "PRAGMA integrity_check(1000000); PRAGMA foreign_key_check;"
   ```

   **Go on only when the check prints `ok` and nothing else for every copy.** There is one exception: lines about an index
   that fits section 8 of "Check and repair a SQLite file" in the
   [notes of 0.32.2](https://github.com/crimson-knight/grant/releases/tag/v0.32.2). A clean check does not prove that no
   row was lost, so do the other checks of those notes too if 0.32.1 or an earlier version wrote the file.
4. Otherwise, repair the copy as those notes say, with 0.32.3 where they say 0.32.2, and stop before their last step, "Put
   the repaired copy in place". Then run step 3 again on every copy.
5. Close every program that has a copy open. Move each original into a backup folder, together with its `-wal`, `-shm` and
   `-journal` files. Put every checked copy in place, with any `-wal` file beside it. Start the app only when all files
   are in place.

### Fixed

- **Rows without a parent (#491, #413):** Grant remembers each row that waits for its parent, in place of a
  sum in which a repaired old row hid a new one. A parent now finds its children by the rule by which a child
  finds its parent.
- **`DROP TABLE` with `foreign_keys` on (#497, #353, #355):** when you rebuild a table that refers to itself by hand, COMMIT is
  now refused while a row still waits for its parent. In 0.32.2, a reference that the DROP had set to NULL could hide that
  row. **The DROP itself still sets references to NULL or deletes rows, as in C, and COMMIT succeeds when no row waits:**
  see the rebuild entry under "Known bugs". The triggers of the rows that the DROP deletes or changes in other tables now
  run, and it no longer fails with "database disk image is malformed" on a sound file because of `ON DELETE CASCADE`.

### Before you upgrade

These can change what a working app does:

- **Old rows without a parent.** Four changes are now also refused when the same transaction repairs another such row,
  by the statement or at COMMIT: to insert the missing parent and delete it again; to delete such a row and insert it
  again; the same through `INSERT OR REPLACE`, or through an `UPDATE OR REPLACE` of another row that takes its place;
  and to give it another missing reference. The check in step 3 lists these
  rows. Some changes that 0.32.2 refused now succeed: a COMMIT that only repairs such rows, and an UPDATE
  that leaves the missing reference as it was.
- **Keys of different types or collations:** a DELETE or UPDATE of the parent can act on other children than before, and
  than C does. This concerns two columns of different types. It also concerns a child written as `REFERENCES p`, without
  a column, where the index of p's primary key has another collation than its column, as in
  `CREATE TABLE p(a TEXT, PRIMARY KEY(a COLLATE NOCASE))`. Give both columns the same type, and write the collation on the
  column: `CREATE TABLE p(a TEXT COLLATE NOCASE PRIMARY KEY)`.
- **DROP TABLE and triggers:** with `foreign_keys` on, a trigger of a child table that refuses with `RAISE`, or that names
  a missing table, can stop the DROP. Then nothing is dropped. If no child row refers to the table, Grant drops it
  even though such a trigger names a missing table; C refuses that too (#465).
  Before you drop a table, make sure that every table exists which the triggers of its child tables name.
- **A table rebuilt by hand** in a transaction with `foreign_keys` on can be refused at COMMIT. Rebuild it in
  the safe way under "Known bugs". With `ON DELETE CASCADE`, 0.32.2 could stop such a DROP with a
  false "database disk image is malformed". Now it runs and deletes the copied rows too, as in C.
- **Memory:** rows that wait for their parent until COMMIT now take memory. A million of them took about 60 MB more in our
  Linux test when inserted 1,000 at a time, and about 200 MB more in one statement or after a SAVEPOINT. Long keys
  take more. Load parents before their children to avoid it.
- Dependencies are unchanged.

### Known bugs, with a way around each

They are in this release and planned for a later one. Most are in 0.32.2 too, whose page names them.

**The safe way to change a table or an index.** Use it to rebuild or rename anything, to drop a column and to repair an index,
by hand or with a migration tool. It works for the main file and for a file that your app attaches.

1. Stop every program that uses the file, and copy it as in step 1 of "What to do".
2. Open the copy by itself, not attached, on a new connection without TEMP tables. The SQL in the entries below looks only at
   the main file.
3. Turn the foreign keys off with `PRAGMA foreign_keys = OFF` before `BEGIN`; after it, the PRAGMA does nothing. A
   `Grant::Schema` migration and the SQL files it runs do this for you, except without a transaction
   (`disable_ddl_transaction!`, `-- +micrate NoTransaction`). For `bin/micrate`, leave `foreign_keys` out of its
   `DATABASE_URL` (#501).
4. Make the change, and create again each index and trigger that it removed.
5. Close the connection and open the copy by itself again. Compare the rows of every table and `SELECT name, sql FROM
   sqlite_schema` with the original. Run `PRAGMA foreign_key_check`: each line is a row without its parent. It gives no
   error, so a migration does not stop for it.

**If a step fails, or you find a line or a difference that you did not intend, throw the copy away. The original is
unchanged.** Otherwise put the copy in place as in step 5 there.

- **Restoring a database with `dump` while it is open elsewhere can lose restored rows or bring old rows back, without
  an error (#550).** `dump` copies one open database over another: `backup.dump(app)`. This is in 0.27.0 through this
  release, on Grant's own engine; the adapter on the C library is not affected. Restore in these steps:

  1. End every transaction and close every connection to the file, in every process; for a pool, close the whole `DB`. A connection that has the
     file attached must `DETACH` it first, because closing alone can leave it open (#361).
  2. Restore through one new connection.
  3. Close that connection.
  4. Compare the rows with the backup, and only then let programs open the file. If a step fails, start again at 1.

  Or restore with the `sqlite3` program: `sqlite3 app.db ".restore backup.db"`. With a rollback journal, another open
  connection can miss the restore, go on with the old rows, and put them back into the file with its next write. In both
  journal modes, a SELECT that ran before the restore can read the wrong table afterward, if the backup's tables were
  created in another order. `PRAGMA integrity_check` does not find this. If you have restored a database this way,
  compare its rows with the backup.
- **An attached database file (`ATTACH`) that another connection changes can give old rows (#498), lose a change (#506) or
  take a wrong write (#489), without an error.** After another connection has written to the file, a SELECT on it can
  return the old rows, and in WAL mode a transaction can overwrite what the other connection stored. After another
  connection has changed the file's tables or indexes, a statement you have run before can write to another table,
  delete its rows, or damage an index. The main database file is not affected. This is in 0.27.0 through this release.
  Open such a file in a connection of its own instead of attaching it. If you must attach it, put every read and write
  of it in a transaction that starts with `BEGIN IMMEDIATE`; a plain `BEGIN` is not enough. If its
  end is refused, see #513 below. Do not rely on `DETACH` and a new `ATTACH`: a SELECT you have run before can
  then fail with `Bad file descriptor` (#505).
- **A transaction locks more files than it needs (#512, #516, #543).** A write locks every attached file, and any SELECT in a
  transaction holds the main file. So another program's write, or your own, can be refused with `database is locked`,
  even with a `busy_timeout`. Attach a file only while you need it, and keep transactions short. After a refused
  statement in a transaction, run ROLLBACK and start again. **If the end is refused, or a statement outside a transaction,
  and it changes several files, do not repeat it: see the next entry.**
- **The end of a transaction over several files can store only some of them (#513).** If another program is reading an attached
  file, or a file cannot be written, the main file can be stored and the others not. The end is COMMIT, END, or RELEASE of the savepoint that began the transaction; a single
  statement that changes several files through a TEMP trigger counts too. **After an error there, repeat nothing:** a second
  COMMIT can answer with success while the other files' changes are lost, and a second run changes the main file twice.
  Run ROLLBACK; the answer `cannot rollback - no transaction is active` is harmless. Then compare every file you changed on
  new connections, and correct them by hand. Better, keep changes that
  belong together in one file.
- **If another program made your database with UTF-16 text, open it with Grant only through the adapter on the C
  library** (`require "grant/adapter/sqlite"`), or after moving the data into a UTF-8 file (#469, #521). On Grant's own
  engine, searches, joins, `EXISTS`, sorting and writes that look rows up by text can miss rows or pick the wrong ones,
  without an error. An index on an expression that uses text as bytes, such as `hex(name)`, or bytes as text can be
  damaged: C's `PRAGMA integrity_check` then says `row 1 missing from index i`, and a STORED column can hold other values
  than C computes. This is in 0.27.0 through this release. Files that Grant creates are always UTF-8 and are not
  affected. To check a file, use the `sqlite3` program, because Grant's own PRAGMA always answers UTF-8:

  ```sh
  ls -l app.db && sqlite3 app.db "PRAGMA encoding;"
  ```

  If you move the data, compare every row: the `sqlite3` program's `.dump` leaves out `PRAGMA user_version`, and changed
  the number `1e300` in our test.
- **`PRAGMA integrity_check` in Grant misses damage (#384, #467).** It answers `ok` for duplicate keys, for NULL in a
  `NOT NULL` column and for failed CHECKs, and it checks only the main file, also when you name another one (#285). It
  can also report damage in a sound file, if a TEMP table has the name of a real one. Use the check
  of step 3 for each file.
- **A SELECT you ran before can go wrong while you change the schema (#373).** After a connection has changed a table or an
  index in an open transaction, or has taken such a change back with `ROLLBACK`, a SELECT that it ran before can miss
  a new column, report `database disk image is malformed`, or return another table's rows. A migration that copies
  what it read this way stores wrong values. Do not repeat an earlier SELECT inside the transaction that changes the
  schema: read before it, or on a new connection after it.
- **An empty database:** `SELECT count(*) FROM sqlite_schema` reports `database disk image is malformed` (#484). The file is
  sound. Create the first table before you ask.
- **A view or trigger in the main file that names an attached file makes C SQLite refuse the whole file (#548).** After
  `CREATE VIEW w AS SELECT x FROM aux.far`, the `sqlite3` program and other tools on the C library answer every query
  on the main file with `malformed database schema (w) - view w cannot reference objects in database aux`. A trigger
  with a subquery on `aux.far` in its `WHEN` does the same. C refuses to create both; Grant accepts them and goes on using the file.
  No row is damaged. To repair the file, drop the view or the trigger with Grant: `DROP VIEW main.w`, `DROP TRIGGER main.g`. C
  then reads the file again. Run the view's SELECT yourself instead. This is in 0.32.2 too.
- **PRAGMAs with the name of an attached file can answer for another file (#263, #357).** If two files have a table of the
  same name, Grant looks at TEMP tables first, then at the main file, then at the attached ones. This is in 0.32.2 too.

  - `PRAGMA aux.table_info(orders)`, `table_xinfo`, `index_list`, `index_info`, `index_xinfo` and `foreign_key_list` do
    this, and so do the functions, such as `pragma_table_info('orders', 'aux')`. No file is changed.
  - `pragma_foreign_key_check('orders', 'aux')` can answer with no rows while `aux` has rows without a parent. The
    statement `PRAGMA aux.foreign_key_check(orders)` checks the file you name.
  - `PRAGMA aux.user_version`, `application_id` and `journal_mode` read and **change the main file**, without an error:
    `PRAGMA aux.user_version = 9` stores 9 there. `schema_version`, `page_count` and `freelist_count` read the main
    file. No rows change; a fix is planned for 0.32.4.

  Ask and set these on a new connection without TEMP tables that has the file open as its main file, and attach it
  after that.
- **`PRAGMA table_info` gives no rows for a view (#547).** `table_xinfo` and the functions `pragma_table_info('v')` and
  `pragma_table_xinfo('v')` do the same, without an error, so a tool or a generator can take a view for one without
  columns. Tables are not affected. This is in 0.32.2 too; a fix is planned for 0.32.4. To get the column names, but
  not their types, run a query that returns no row:
  `db.query("SELECT * FROM v LIMIT 0") { |result| result.column_names }`. For a view in an attached file, open that
  file in a connection of its own. TEMP views cannot be read this way.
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

  After that, writes to the table can fail, or C cannot open the file. This is in 0.32.2 too. Before a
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
- **Two UNIQUE constraints on the same columns with different collations: Grant uses only the first (#396).** After
  `CREATE TABLE p(a, UNIQUE(a), UNIQUE(a COLLATE NOCASE))` it stores both `a` and `A`. Look for such rows on
  a copy, in the safe way:

  ```sql
  SELECT a, count(*) FROM p NOT INDEXED WHERE a IS NOT NULL GROUP BY a COLLATE NOCASE HAVING count(*) > 1;
  ```

  Rows with NULL are no duplicates, so leave them. Correct the others, and then make the second rule an index of its own:
  `CREATE UNIQUE INDEX p_a_nocase ON p("a" COLLATE NOCASE)`.
- **On SQLite, `change_column`, `remove_column`, `change_column_default`, `add_foreign_key` and other
  changes for which Grant rebuilds the table lose the table's triggers, without an error (#500).**
  0.32.2 does the same, on both SQLite engines. Save their SQL first, with `SELECT sql FROM sqlite_schema WHERE type =
  'trigger' AND tbl_name = 'posts' COLLATE NOCASE`. Make the change in the safe way, and create them again there. Beside a
  TEMP table of the same name, a new trigger is gone after the connection closes (#466).
- **Such a rebuild also loses the values of a column, without an error, if two column names differ only in the case of a
  letter outside A to Z, such as `é` and `É` (#526).** This is on the C library adapter; Grant's own engine cannot make
  such a table (#496). Postpone such a change, or give one of the columns another name first with your own SQL.
- **Rebuilding a table with your own SQL can lose data while `foreign_keys` is on (#501).** That means: create a new table,
  copy the rows, DROP the old table, rename. The DROP then acts on every row that refers to the table, as in C: `ON DELETE SET
  NULL` sets those references to NULL and `ON DELETE CASCADE` deletes those rows, the copied ones too. COMMIT can succeed
  after that, and no check finds it. The DROP also removes the table's indexes and triggers. Rebuild in the safe way.
- **A DELETE inside a transaction that fails in a trigger, halfway through `ON DELETE CASCADE`, can keep what it had
  already deleted (#490).** C 3.51.0 does the same. New here: COMMIT is refused if that leaves a row without
  its parent. After such an error, roll the transaction back.
- **An index on an expression that passes JSON through `nullif`, `min`, `max`, `+` or `CAST` (#538).** In
  an index such as `json_array(nullif(json(doc), 'x'))`, Grant stores another entry than C SQLite. Grant
  alone is consistent with itself. In a file that both write or read, C's `PRAGMA integrity_check` reports
  missing rows, a query in C through the index misses rows, and a DELETE by Grant can stop with "database
  disk image is malformed". The same goes for an indexed VIRTUAL column with such an expression, and a
  partial index with one in its WHERE can hold other rows. This is in 0.32.2 too. Put `json(...)` around
  the part that passes the JSON on, here `json_array(json(nullif(json(doc), 'x')))`, in the index and in
  your queries. The value must be valid JSON.
- **`PRAGMA wal_checkpoint` while a SELECT of the same connection is still open (#540).** If your app runs a
  checkpoint itself, outside a transaction, before it has read a query to its end, and another connection
  has written in between, the rest of that query can come from the newer state. The result then mixes old
  and new rows, without an error. C SQLite refuses the checkpoint. No change is lost and the file stays
  sound. This is in 0.32.2 too; a fix is planned for 0.32.4. Run a checkpoint only when no query of that
  connection is open, for example after the block of `DB#query`. The automatic checkpoint waits for open
  queries by itself.
- **Views and attached files (#542, #356).** A view stored in an attached file cannot be read; the error is `no such
  table`. And `CREATE VIEW aux.v` stores the view in the main file, without an error. This is in 0.32.2 too. Create
  and read such a view on a connection that has that file open as its main file. To find a misplaced one, run
  `SELECT name, sql FROM main.sqlite_schema WHERE type = 'view'`.
- **Two tables of the same name: a trigger in an attached file can use the wrong one (#401).** When the main file
  has a table with the name of one that the trigger reads, the trigger reads the main file's rows, without an
  error. In our test a trigger that deletes removed the wrong rows. This is in 0.32.2 too; a fix is planned for
  0.32.4. Keep such names different, or write to that table on a connection that has the file open as its
  main file. The same happens in a single file: a view or a trigger reads a TEMP table that has the name of a
  real one, so it can show or change the wrong rows. Give TEMP tables names of their own.
- **`IN` over several SELECTs joined by `UNION`, `UNION ALL`, `EXCEPT` or `INTERSECT` can give the wrong answer
  (#544).** This happens when the first and the last of those SELECTs return text with different collations, for
  example one `NOCASE` column and one plain column, and either the value before `IN` is not a
  column, or a SELECT names its collation with `COLLATE`. Grant compares
  with the collation of the first one, C with that of the last. This is in 0.32.2 too; a fix is planned for
  0.32.4. Name the collation before `IN`:
  `? COLLATE NOCASE IN (SELECT word FROM words UNION ALL SELECT folded FROM words)`.
- **Right after another program changed the tables or indexes of an attached file (#545),** `CREATE TEMP TRIGGER`
  and `REINDEX` can give another answer than C SQLite, and `PRAGMA optimize` can analyze a table that C leaves
  alone. No data is lost and no rows are wrong. This is in 0.32.2 too. Run them on a new
  connection, once the other program is done.

### Differences from C SQLite

- In a few rare cases Grant differs on purpose, mostly to keep a row that C loses, or to refuse a row without
  its parent that C stores. [#382](https://github.com/crimson-knight/grant/issues/382) lists them with a script
  for each: keys after a REPLACE (sections 1 to 3 and 5), rows without a parent (sections 4 and 8), values read
  through `excluded`, REAL columns and DEFAULTs (its first comment). Its
  [section 9](https://github.com/crimson-knight/grant/issues/382#issuecomment-7968094663) shows what the new
  rule for rows without a parent (#491, #413) changes, beside C, 0.32.1 and 0.32.2.
- "As in C" means SQLite 3.51.0. Newer versions fixed several of these faults themselves; moving to 3.55.0 is
  planned (#522).
- A few rare subqueries that aggregate over the row being written are refused with "misuse of aggregate" where C
  answers. Nothing is stored. #459 has an example under "Known differences".
- Under a REAL parent key, Grant accepts an integer above 2^53 that only rounds to the parent's value; C
  refuses it (#504).

### Every change

<details><summary>The entries of the changelog for 0.32.3</summary>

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
      this transaction left without its parent. An older one that it did not
      change no longer counts; in 0.32.2 it could.
    - The RELEASE of the SAVEPOINT that began a transaction makes the same check as
      COMMIT.
  - **Counts:** if a new row waits for its parent and an old row without one was
    deleted in the same transaction, `DROP TABLE` of a table with a deferred key,
    to which no table refers, now counts its rows. In the example of #382, section
    9.10, `changes()` is 2 and `total_changes()` is 7. In 0.32.2 and C they are 0
    and 5.

</details>

Earlier releases are in the [changelog](https://github.com/crimson-knight/grant/blob/v0.32.3/CHANGELOG.md).

Minimum Crystal: 1.19.0

### Verification

@@VERIFICATION: as on the 0.32.2 page, after the tag@@
