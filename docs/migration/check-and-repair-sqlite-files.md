# Check and repair a SQLite file written by Grant's own engine

For apps that use SQLite through Grant's own engine:
`require "grant/adapter/sqlite/grant_engine"`, in `config/database.cr` of an Amber app.
"C SQLite" on this page is the original library, and `sqlite3` is its command-line program.
Apps on C SQLite (`require "grant/adapter/sqlite"`), PostgreSQL or MySQL have nothing to do.

Grant 0.32.2 fixed several faults in that engine, and 0.32.4 fixed the one that damages a file when
a second program uses it ([#571](https://github.com/crimson-knight/grant/issues/571)). Use
[the newest release (0.32.5 or later)](https://github.com/crimson-knight/grant/releases/latest) for every
step here. This page calls it "that release". Moving to it does not repair what is already in your file:
this page finds and repairs what an earlier version left there. Known bugs can still be open in that
release, such as [#384](https://github.com/crimson-knight/grant/issues/384): see the
[changelog](../../CHANGELOG.md).

0.32.5 also repaired `return` and `break` in a transaction block, which could lose saved rows
([#589](https://github.com/crimson-knight/grant/issues/589)). One case remains, a fault in Crystal
1.22.3, for a block that holds a transaction, a savepoint, a connection or an advisory lock
(`transaction`, `with_lock`, `savepoint`, `with_connection`, `with_advisory_lock`, `SchemaTenant.with`).
Inside another such block, also with a loop or a yielding method in between, **leave the inner one with
`next`**. After `break` or `return` it can stay open: later saves on that fiber are then lost, or its
connection or lock stays taken. The [changelog](../../CHANGELOG.md) has the details under 0.32.5.

If you restored through a connection that had read the file before another restore or
`VACUUM` changed its page size, [check the file](#2-check-the-file) and compare its rows
with the backup. Earlier versions could report success even when the file was damaged
([#586](https://github.com/crimson-knight/grant/issues/586)). Keep the original backup.
With the fix, a restore in WAL mode requires matching page sizes. A lock refusal leaves
the target unchanged, so you can retry after the writer finishes.

- [Before you start](#before-you-start)
- [How every repair ends](#how-every-repair-ends)
- [1. Look for two kinds of index](#1-look-for-two-kinds-of-index)
- [2. Check the file](#2-check-the-file)
- [3. Duplicates in a UNIQUE column](#3-duplicates-in-a-unique-column)
- [4. Duplicate keys in a WITHOUT ROWID table](#4-duplicate-keys-in-a-without-rowid-table)
- [5. An overwritten row](#5-an-overwritten-row)
- [6. A row without its parent](#6-a-row-without-its-parent)
- [7. An index made as ON users('email')](#7-an-index-made-as-on-usersemail)
- [8. An index made as "email COLLATE NOCASE"](#8-an-index-made-as-email-collate-nocase)
- [9. Values an upsert stored through excluded](#9-values-an-upsert-stored-through-excluded)
- [Put the repaired copy in place](#put-the-repaired-copy-in-place)

## Before you start

1. Stop the app and every other process that uses the file.
2. Copy the database with any `-wal` and `-journal` file beside it. Copy the files into an empty
   folder and keep their names, because `app.db-wal` belongs to `app.db` by its name. Without its
   `-wal` file, a copy can lack your latest rows and still pass every check. Here the folder is
   `check`:

   ```sh
   if [ -L app.db ]; then
     echo "Nothing copied: app.db is a symbolic link. Run this on the file it points to."
   elif [ -e app.db ] && mkdir check; then
     failed=""
     for end in "" -wal -journal; do
       if [ -e "app.db$end" ]; then
         cp "app.db$end" check/ || { failed="app.db$end"; break; }
       fi
     done
     if [ -z "$failed" ]; then
       echo "The copy is complete."
     else
       echo "Stopped: $failed could not be copied. The copy is not complete."
     fi
   else
     echo "Nothing copied: app.db is not here, or the folder check is already there or could not be made."
   fi
   ```

   Go on only when it says that the copy is complete. If it stopped at a file, delete the folder `check`,
   remove the cause that `cp` printed, and run the block again.

   If it says that `app.db` is a symbolic link, see [A symbolic link](#a-symbolic-link) first.

   Do every step of this page on the copy in that folder, and keep the original until the app has
   run on the repaired file.

3. Move **every program that uses the file** to that release, and start none of them before all have moved
   and the repaired file is in place. An older version beside it can still damage the file (#571). In each
   program, set the commit pin from the [installation page](../getting-started/installation.md#installation)
   in `shard.yml`, run `minecart update grant`, and build. Programs on C SQLite can stay as they are.
4. Open the copy with `sqlite3 check/app.db` and use that program for every step, except where a step
   says to use Grant. Grant's own `PRAGMA integrity_check` misses some of this damage while
   [#384](https://github.com/crimson-knight/grant/issues/384) is open, and `REINDEX` in Grant 0.27.0
   through 0.32.1 does nothing and gives no error. Run it with the release of step 3 or the `sqlite3`
   program.
5. Keep `REINDEX` for the step that names it. Run too early, it can erase the last trace of a
   lost row (section 5).

File, table, column and index names on this page are examples: use your own.

### A symbolic link

If `ls -l app.db` shows an arrow, as in `app.db -> /data/app.db`, then `app.db` is only a link to the
database. Repair the file it points to. A repaired copy put in place of the link would leave the old file
to every program that opens it by its own path.

1. Keep every program stopped, and look for `app.db-wal` and `app.db-journal` **beside the link**. On macOS
   and Linux, Grant through 0.32.2 kept them there, and they can hold saved rows that the database lacks. If
   there is one, read "A database opened through a link" in the
   [notes of 0.32.4](https://github.com/crimson-knight/grant/releases/tag/v0.32.4) before you go on.
2. Go to the folder of the file itself, here `/data`. Do every step of this page there, with that file's
   name.

## How every repair ends

In a terminal, the `sqlite3` program shows an error and **goes on with the next line you pasted**.
So each repair below starts a transaction and stops before `COMMIT`. Nothing is kept until you have
read the output. Then type one of these yourself:

- `COMMIT;` only if no line shows an error and every result is as the section says.
- `ROLLBACK;` in every other case. The copy is then as it was, and you can start the section again.

If section 2 already showed `CHECK constraint failed in p` or `NULL value in p.n` for a table, its check
shows the same lines again in place of `ok`. They are about rows that break a rule of their own table,
and the repair may be committed with them, but with no new kind of line. Compare with the full list that
section 2's command prints.

After `COMMIT;`, run both checks of section 2 again. The check inside a repair looks at its own table
only, so that damage in another table does not stop you, and it ends after 100 lines. Section 2 shows
everything.

## 1. Look for two kinds of index

```sql
SELECT name, tbl_name, sql FROM sqlite_schema
WHERE type = 'index' AND (sql LIKE '%COLLATE%)%)%' OR sql LIKE '%(%''%');
```

The list can hold harmless indexes too, so read the SQL:

| The index's SQL | What to do |
|---|---|
| `ON users('email')`: the column in **single quotes** | Go through section 2, then do section 7 **before the app starts on that release** |
| `ON "users" ((email COLLATE NOCASE))`: COLLATE inside a **second pair of parentheses**, as `add_index :users, "email COLLATE NOCASE"` wrote it through 0.32.5 | Leave it as it is, and read section 8 before you repair anything in its table |
| Anything else, such as `(email)`, `("email")`, `("email" COLLATE NOCASE)` or `(lower(email))` | Nothing: these were always right |

## 2. Check the file

```sh
sqlite3 check/app.db "PRAGMA integrity_check(1000000); PRAGMA foreign_key_check;"
```

Keep the number: without it the check stops after 100 lines and can leave out the one that matters. Read
the whole list, because harmless lines can stand in front of that one.

| Result | Meaning | Go to |
|---|---|---|
| `ok` and nothing else | No damage these checks can see | Section 6 has the exception |
| `database disk image is malformed`, `file is not a database`, or a line such as `Tree 2 page 20: ...`, `Freelist: ...` or `Page 3: never used`, whatever else the list shows | The structure of the file is damaged ([#571](https://github.com/crimson-knight/grant/issues/571) is one cause) | [A damaged file](#a-damaged-file) |
| `non-unique entry in index ...` | Duplicate values in a UNIQUE column ([#352](https://github.com/crimson-knight/grant/issues/352)) | Section 3 |
| `row not in PRIMARY KEY order for ...` | Duplicate keys in a WITHOUT ROWID table (#352) | Section 4 |
| `wrong # of entries in index ...` | A row may have been overwritten (#352) or lost (#571) | Section 5 |
| A line such as `settings\|20\|teams\|0` | Row 20 of `settings` points to a `teams` row that is not there: it was lost ([#351](https://github.com/crimson-knight/grant/issues/351)), or a REPLACE stored row 20 without its parent ([#421](https://github.com/crimson-knight/grant/issues/421), [#422](https://github.com/crimson-knight/grant/issues/422)) | Section 6 |
| `row 1 missing from index ...`, for an index section 1 found | The index was written the wrong way | Section 7 or 8 |
| `malformed database schema (idx_zz) - no such column: zz` | An index names a column that does not exist | Section 7 |

Every line about an index of section 8 is expected. It says nothing about your rows.

### A damaged file

The `.recover` command of the `sqlite3` program reads the rows that can still be read. Build a new file from
them:

```sh
sqlite3 check/app.db ".recover" > check/recovered.sql
LC_ALL=C sed "s/^INSERT OR IGNORE INTO/INSERT INTO/" check/recovered.sql > check/load.sql
sqlite3 check/new.db < check/load.sql
```

If the first line answers that it does not know `.recover`, use the program from
[sqlite.org](https://sqlite.org/download.html). The second line makes `sqlite3` name each row it leaves out.
Without it, such a row is dropped without a message.

**Look at what came back before you go on.** A new file that lacks rows, or whole tables, can still
pass every check. Steps 1 and 3 can ask you to insert rows by hand. Do that in one `sqlite3 check/new.db`
session that starts with `.dbconfig enable_trigger off`, so that no trigger of the table runs.

1. Read what the third line printed. `defensive off` is normal. `UNIQUE constraint failed: users.email` with
   `near line 15` means that the row in line 15 of `check/load.sql` is **not** in the new file, because
   another row with the same value was loaded before it. Any other error with a line number names a line of
   that file that was not carried out.

   For each row that was left out, run section 1's list on `check/new.db` to see which index refused it:

   - **An index of section 8:** both rows are right, because Grant stores `A@x` and `a@x` as two values. Write
     down the index's SQL, run `DROP INDEX idx_email;` in the session, and then the `INSERT` of each line that
     was named. When the new file has its name, below, run the index's SQL in Grant, with that release
     ([how](#running-a-statement-in-grant)).
   - **Any other index, or a `UNIQUE` in the table itself:** the one left out can be the older one. Decide which
     of the two is right, and change the new file if it holds the wrong one.
2. List the tables, and count the rows of each one:

   ```sh
   sqlite3 check/new.db "SELECT name FROM sqlite_schema WHERE type = 'table';"
   sqlite3 check/new.db "SELECT count(*) FROM users;"
   ```

   Compare with your last backup, or with what the app should hold. If tables are missing, or none is
   listed, restore the backup instead.
3. If the list has a table `lost_and_found`, it holds what found no place: rows whose table could not be
   told, and entries of a damaged index. The columns `c0`, `c1` and so on are the values in their old order,
   and `id` is the row's number: an `INTEGER PRIMARY KEY` such as `id` stands there, and its own column is
   empty. It can also hold rows that your app deleted on purpose, because `.recover` reads unused pages too.
   Copy back only the rows that your backup or the app shows are missing, then drop `lost_and_found`.

Then put the damaged file into a folder of its own, and give the new file its name:

```sh
mkdir check/damaged && mv check/app.db* check/damaged/ && mv check/new.db check/app.db
```

Do sections 1 and 2 again on the new `check/app.db`. Keep `check/damaged` as long as you keep the original.

If you dropped an index of section 8 in step 1, run its SQL in Grant now. If section 1 lists one, run its
`REINDEX` in Grant, with that release ([how](#running-a-statement-in-grant)): `.recover` builds that index in
the order of C SQLite, and a DELETE in Grant then fails with "database disk image is malformed".

## 3. Duplicates in a UNIQUE column

**Read the index's rule first.** Section 2 names the index. Two rows are duplicates only by the rule of
that index, so show its SQL, its columns and their collations:

```sql
SELECT i.sql, c.name, c.coll FROM sqlite_schema AS i, pragma_index_xinfo(i.name) AS c
WHERE i.name = 'sqlite_autoindex_p_1' AND c.key;
```

A name such as `sqlite_autoindex_p_1` belongs to a `UNIQUE` written in the table itself, and its SQL is
empty.

**List every duplicate by that rule,** with the rowids that hold it:

```sql
SELECT a, count(*), group_concat(rowid) FROM p NOT INDEXED
WHERE a IS NOT NULL
GROUP BY a COLLATE BINARY HAVING count(*) > 1;
```

| The index has | Change the list |
|---|---|
| A collation other than `BINARY`, such as `NOCASE` | Write it in place of `BINARY` |
| A `WHERE`, as in `ON p(a) WHERE deleted_at IS NULL` | Add it: `WHERE a IS NOT NULL AND (deleted_at IS NULL)` |
| Several columns | Name them all: `SELECT a, b, ...`, `WHERE a IS NOT NULL AND b IS NOT NULL`, `GROUP BY a COLLATE BINARY, b COLLATE BINARY` |
| An expression, such as `lower(a)` | Write the expression in place of `a`, in all three places |

An empty list means that the rule in your list is not yet the index's. If section 2 names several
UNIQUE indexes of the table, make a list for each, and delete the rows of all lists in one repair.

Decide which row to keep of each duplicate. If the program says `no such column: rowid`, go to
[the end of this section](#a-without-rowid-table).

**Find the tables whose rows point to this table:**

```sql
SELECT m.name, f."from", f."to" FROM sqlite_schema AS m, pragma_foreign_key_list(m.name) AS f
WHERE m.type = 'table' AND f."table" = 'p' COLLATE NOCASE;
```

Add each table your app joins without a declared foreign key. A child row that holds the `id` of a row
you delete must point to the row you keep. A child column that holds the duplicated value itself needs
no change, because the kept row has the same value.

**Repair.** Here row 1 goes and row 1007 stays. Write one `UPDATE` for each child table and deleted row,
or none if nothing points to this table. Put the rowids of **all the rows to delete** in the line with
`chosen`, as in `rowid IN (7, 250)`. If the table has generated columns, name all the others in the
`INSERT`, as section 4 does. If section 1 found an index of section 7 in this table, add its
`REINDEX idx_email;` directly after `BEGIN IMMEDIATE;`.

```
.dbconfig enable_trigger off
PRAGMA foreign_keys = OFF;
DROP TABLE IF EXISTS temp.chosen;
DROP TABLE IF EXISTS temp.deleted;
CREATE TEMP TABLE chosen AS SELECT rowid AS id FROM p NOT INDEXED WHERE rowid IN (1);
CREATE TEMP TABLE deleted AS SELECT * FROM p NOT INDEXED WHERE rowid IN (SELECT id FROM temp.chosen);
SELECT 'rows before', count(*) FROM p NOT INDEXED;
BEGIN IMMEDIATE;
PRAGMA ignore_check_constraints = ON;
UPDATE child SET p_id = 1007 WHERE p_id = 1;
DELETE FROM p WHERE rowid IN (SELECT id FROM temp.chosen);
REINDEX p;
INSERT OR IGNORE INTO p SELECT * FROM temp.deleted;
SELECT 'deleted by mistake', changes();
PRAGMA ignore_check_constraints = OFF;
SELECT 'rows left', count(*) FROM p NOT INDEXED;
PRAGMA integrity_check(p);
PRAGMA foreign_key_check;
```

Type `COMMIT;` only if no error appeared, "deleted by mistake" is 0, "rows left" is "rows before" less
the rows you named, and the last line is `ok`. Otherwise type `ROLLBACK;`. The `INSERT` offers every
deleted row to the rebuilt indexes again: a row that fits had no duplicate, so "deleted by mistake"
counts it. Then roll back, and correct your list. A line after `ok`, such as `child|5|p|0`, is a child
row whose parent is gone: roll back and add its `UPDATE`, unless section 2 already showed that line. If
`REINDEX` says `UNIQUE constraint failed`, a duplicate is left: roll back, and add its rowid to the
list.

Triggers must be off. Otherwise the delete trigger puts the row back. CHECK rules are off
for a moment, so that a deleted row that breaks one is counted too. A deleted row with a NULL in a
`NOT NULL` column cannot be counted: section 2 shows such rows as `NULL value in p.n`, so compare them by
hand.

### A WITHOUT ROWID table

If section 2 also said `row not in PRIMARY KEY order` for the table, do section 4 instead: it covers both.
Otherwise read the index's rule as above, and list by it with the PRIMARY KEY columns, here `k`, in place
of the rowid:

```sql
SELECT u, count(*), group_concat(k) FROM w NOT INDEXED
WHERE u IS NOT NULL
GROUP BY u COLLATE BINARY HAVING count(*) > 1;
```

Put the keys of **all the rows to delete** in the line with `IN ('b')`, and add an `UPDATE` for each child
row as above:

```
.dbconfig enable_trigger off
PRAGMA foreign_keys = OFF;
DROP TABLE IF EXISTS temp.deleted;
CREATE TEMP TABLE deleted AS SELECT * FROM w NOT INDEXED WHERE k IN ('b');
SELECT 'rows before', count(*) FROM w NOT INDEXED;
BEGIN IMMEDIATE;
PRAGMA ignore_check_constraints = ON;
DELETE FROM w WHERE k IN (SELECT k FROM temp.deleted);
REINDEX w;
INSERT OR IGNORE INTO w SELECT * FROM temp.deleted;
SELECT 'deleted by mistake', changes();
PRAGMA ignore_check_constraints = OFF;
SELECT 'rows left', count(*) FROM w NOT INDEXED;
PRAGMA integrity_check(w);
PRAGMA foreign_key_check;
```

End it by the same rule. For a key of two columns, write `WHERE (k1, k2) IN (VALUES (1, 'x'), (2, 'y'))`
and `WHERE (k1, k2) IN (SELECT k1, k2 FROM temp.deleted)`.

## 4. Duplicate keys in a WITHOUT ROWID table

A plain `DELETE` can miss a duplicate here, so the rows are copied out and written back. The three
blocks belong to one `sqlite3` session, because temporary tables end with it.

**First block:** copy the rows, and list every duplicated key and its rows. It changes nothing in the
file. For a key of several columns, name them all after `GROUP BY`. If the key column has a collation in
the table's SQL (`.schema w`), write it too, as in `GROUP BY k COLLATE NOCASE`.

```
.dbconfig enable_trigger off
PRAGMA foreign_keys = OFF;
DROP TABLE IF EXISTS temp.before_repair;
CREATE TEMP TABLE before_repair AS SELECT * FROM w NOT INDEXED;
SELECT k, count(*) FROM temp.before_repair GROUP BY k HAVING count(*) > 1;
SELECT rowid, * FROM temp.before_repair ORDER BY k, rowid;
```

**Second block:** put the number in front of **every row you do not want** in the list. Here that is
row 2. This changes nothing in the file either:

```
DROP TABLE IF EXISTS temp.keep;
CREATE TEMP TABLE keep AS SELECT * FROM temp.before_repair WHERE rowid NOT IN (2);
SELECT k, count(*) FROM temp.keep GROUP BY k HAVING count(*) > 1;
```

The last query must list nothing. If it lists a key, add the number of the row to drop, and run this
block again.

**Third block:** write the rows back. Name every column of the table in all four places, but leave out
generated columns, because SQLite computes those (`PRAGMA table_xinfo(w);` shows 2 or 3 in its last
column for them):

```
BEGIN IMMEDIATE;
PRAGMA ignore_check_constraints = ON;
DELETE FROM w;
INSERT INTO w (k, v) SELECT k, v FROM temp.keep;
REINDEX w;
SELECT 'rows to keep', count(*) FROM temp.keep;
SELECT 'rows in the table', count(*) FROM w NOT INDEXED;
SELECT 'rows that differ', count(*) FROM (SELECT * FROM temp.keep EXCEPT SELECT * FROM w NOT INDEXED);
INSERT OR IGNORE INTO w (k, v) SELECT k, v FROM temp.before_repair;
SELECT 'deleted by mistake', changes();
PRAGMA ignore_check_constraints = OFF;
PRAGMA integrity_check(w);
PRAGMA foreign_key_check;
```

Type `COMMIT;` only if no error appeared, the first two numbers are equal, "rows that differ" and
"deleted by mistake" are 0, and the last line is `ok`. A line after `ok` must be one that section 2
already showed. Otherwise type `ROLLBACK;`, and all the old rows are back. "Rows that differ" is more
than 0 when a column was left out. "Deleted by mistake" counts rows you dropped that have no duplicate.

If an error says `UNIQUE constraint failed` for another column, such as `w.u`, that column holds
duplicates as well. Roll back, list them with the queries of section 3 `FROM temp.before_repair`, and
add the numbers of those rows to the second block.

The table itself stays, so its indexes, triggers, views and foreign keys stay too.

## 5. An overwritten row

Before `REINDEX`, list the values that only the index still holds:

```sql
SELECT code FROM teams INDEXED BY sqlite_autoindex_teams_1 WHERE code IS NOT NULL
EXCEPT SELECT code FROM teams NOT INDEXED;
```

If the index has a `WHERE`, add it to both `SELECT`s, as in section 3. Write the values down, then
rebuild the indexes:

```
BEGIN IMMEDIATE;
REINDEX teams;
PRAGMA integrity_check(teams);
```

Type `COMMIT;` if no error appeared and the last line is `ok`, and `ROLLBACK;` otherwise. If `REINDEX`
says `UNIQUE constraint failed`, the table holds duplicates as well: roll back and do section 3.

The table is then sound, but the row is still missing. Only its indexed value can be recovered. Child
rows that the cascade deleted are gone as well.

## 6. A row without its parent

- **The child row itself is good, so keep it if you can.** If its parent was lost, create the parent
  again by hand with the key the child row holds, or restore it from a backup. If a REPLACE stored the
  row without a parent, nothing was lost: give the row the key of the right parent, or NULL if the
  column allows it.
- Both faults leave the same line. A backup that holds the parent shows that it was lost.

For the line `settings|20|teams|0`, where the column `team_id` holds the parent's key:

```
.dbconfig enable_trigger off
BEGIN IMMEDIATE;
SELECT rowid, * FROM settings WHERE rowid = 20;
UPDATE settings SET team_id = NULL WHERE rowid = 20;
SELECT 'rows changed', changes();
PRAGMA integrity_check(settings);
PRAGMA foreign_key_check;
```

To keep a reference, write the right parent's key in place of `NULL`. To create the parent again, put
your `INSERT INTO teams ...` in place of the `UPDATE`, and check `teams` in place of `settings`.

Type `COMMIT;` only if no error appeared, "rows changed" is 1, the check says `ok` and the line for this
row is gone. Otherwise type `ROLLBACK;`, and the row is as it was. Lines about other rows stay until you
repair those too.

A line without a number, such as `w||teams|0`, is about a WITHOUT ROWID table. This finds the row:

```sql
SELECT * FROM w AS c WHERE team_id IS NOT NULL
AND NOT EXISTS (SELECT 1 FROM teams WHERE id = c.team_id);
```

In the repair, name that row by its PRIMARY KEY, here `k`, in both places:
`SELECT * FROM w WHERE k = 'a';` and `UPDATE w SET team_id = NULL WHERE k = 'a';`.

**Rows lost by a failed DELETE (#351):**

- No SQL command brings lost rows back. Restore them from a backup.
- Some losses leave no such child row, so a clean check does not prove that no row was lost.
- Compare with a backup if a table has an `ON DELETE SET NULL` key on an `INTEGER PRIMARY KEY`
  column and the app logged `datatype mismatch` on a delete inside a transaction. That is the
  only trigger we have tested on released versions.

**References lost by a table rebuild:**

- If you rebuilt a table with your own SQL while `foreign_keys` was on, references to it may be NULL now
  (`ON DELETE SET NULL`), or rows that referred to it may be gone (`ON DELETE CASCADE`). No check reports
  that. Compare those tables with a backup from before the rebuild.

## 7. An index made as ON users('email')

The engine read the quoted name as a piece of text, so every entry of the index held the word
`email` ([#428](https://github.com/crimson-knight/grant/issues/428)). Repair the index before the
app starts on that release. Until you do, Grant can miss rows when it searches through that index, without
an error. In our test on a file from 0.32.1, a SELECT and an UPDATE by email found no row, a list sorted
by email showed the word `email` in every row, and a DELETE failed with "database disk image is
malformed".

```
BEGIN IMMEDIATE;
REINDEX idx_email;
PRAGMA integrity_check(users);
```

If section 1 found several such indexes in this table, write one `REINDEX` line for each before the check.

Type `COMMIT;` if no error appeared and the last line is `ok`, and `ROLLBACK;` otherwise. If `REINDEX`
fails with `UNIQUE constraint failed: users.email`, the column holds duplicates: roll back and go on
below. If the check says `non-unique entry` for another index, roll back and do section 3, which rebuilds
this index too.

### The column holds duplicates

This happens when an earlier Grant wrote to a file that C SQLite made. Read the index's own SQL
first, because the steps must keep its COLLATE, DESC and WHERE:

```sql
SELECT sql FROM sqlite_schema WHERE name = 'idx_email';
-- CREATE UNIQUE INDEX idx_email ON users('email' COLLATE NOCASE DESC) WHERE active = 1
```

Find the duplicates by that rule. Leave out `active = 1` and `COLLATE NOCASE` if your index has
neither, and see the table in section 3 for several columns:

```sql
SELECT email, count(*), group_concat(rowid) FROM users NOT INDEXED
WHERE email IS NOT NULL AND active = 1
GROUP BY email COLLATE NOCASE HAVING count(*) > 1;
```

Decide which row to keep of each value. The block drops the index, deletes **all the others** (rowid 4
here), and runs the index's own SQL again with the column in double quotes. If other tables point to
this one, find their rows and add an `UPDATE` for each before the `DELETE`, as in section 3. If section 1
found several such indexes in this table, add a `REINDEX` line for each of the others directly after
`DROP INDEX`. If one of those holds duplicates too, give it its own `DROP INDEX` and `CREATE` lines instead:

```
.dbconfig enable_trigger off
PRAGMA foreign_keys = OFF;
DROP TABLE IF EXISTS temp.chosen;
DROP TABLE IF EXISTS temp.deleted;
CREATE TEMP TABLE chosen AS SELECT rowid AS id FROM users NOT INDEXED WHERE rowid IN (4);
CREATE TEMP TABLE deleted AS SELECT * FROM users NOT INDEXED WHERE rowid IN (SELECT id FROM temp.chosen);
SELECT 'rows before', count(*) FROM users NOT INDEXED;
BEGIN IMMEDIATE;
PRAGMA ignore_check_constraints = ON;
DROP INDEX idx_email;
DELETE FROM users WHERE rowid IN (SELECT id FROM temp.chosen);
CREATE UNIQUE INDEX idx_email ON users("email" COLLATE NOCASE DESC) WHERE active = 1;
INSERT OR IGNORE INTO users SELECT * FROM temp.deleted;
SELECT 'deleted by mistake', changes();
PRAGMA ignore_check_constraints = OFF;
SELECT 'rows left', count(*) FROM users NOT INDEXED;
SELECT sql FROM sqlite_schema WHERE name = 'idx_email';
PRAGMA integrity_check(users);
PRAGMA foreign_key_check;
```

Type `COMMIT;` only if no error appeared, "deleted by mistake" is 0, "rows left" is "rows before" less
the rows you named, **the index's SQL is printed**, and the last line is `ok`. A line after `ok` must be
one that section 2 already showed. Otherwise type `ROLLBACK;`. If `CREATE UNIQUE INDEX` says `UNIQUE
constraint failed`, a duplicate is left: roll back, and add its rowid to the list. The check alone says
`ok` even when the index is missing. After `COMMIT;`, run the `SELECT sql` line once more: it must print
the index.

### The index names a column that does not exist

C SQLite refuses to open such a file. Since Grant 0.32.2, `REINDEX` and every write to that table fail
with `no such column: zz` until the index is dropped. With the `sqlite3` program:

```
.dbconfig defensive off
PRAGMA writable_schema = ON;
BEGIN IMMEDIATE;
DELETE FROM sqlite_schema WHERE type = 'index' AND name = 'idx_zz';
SELECT 'indexes removed', changes();
```

Type `COMMIT;` only if no error appeared and "indexes removed" is 1. Otherwise type `ROLLBACK;`. After
`COMMIT;`, close the program, open the file again and free the index's pages:

```
VACUUM;
PRAGMA integrity_check(1000000);
```

Or run `DROP INDEX idx_zz` in Grant ([how](#running-a-statement-in-grant)).

### Rows that were lost

No step brings these back, and no check shows them. Compare with a backup if an earlier Grant
made a **UNIQUE** index this way. Every row counted as a duplicate of the first one, so:

- `INSERT` failed with a UNIQUE error for every row after the first.
- `INSERT OR IGNORE` dropped the new row without an error.
- `INSERT OR REPLACE` deleted the row that was there, though its value was different.

## 8. An index made as "email COLLATE NOCASE"

Through 0.32.5, `add_index :users, "email COLLATE NOCASE"` made an index that Grant sorts by upper and
lower case and C SQLite does not. A later release writes a new index so that both sort it alike
([#457](https://github.com/crimson-knight/grant/issues/457)). An index already in your file stays sorted
as it was while [#455](https://github.com/crimson-knight/grant/issues/455) is open, so your app works as
before. That will change in a later release too. A database made anew from your migrations or a schema
dump gets the new kind.

- **The `sqlite3` program's `integrity_check` reports errors** for this index, such as
  `row 1 missing from index idx_email`, when values have mixed case. Your rows are not damaged.
- **Do not run the `sqlite3` program's `REINDEX` on this index, or a plain `REINDEX;` on its
  file, while Grant uses the file.** It makes the index right for C SQLite and wrong for Grant: a
  DELETE then fails with "database disk image is malformed". If it has happened, run
  `REINDEX idx_email` in Grant, with that release ([how](#running-a-statement-in-grant)).
- **With `unique: true`, `A@x` and `a@x` are both stored.** C SQLite would refuse the second. That
  later release will need such pairs resolved. List them with this, and add the index's `WHERE` if it
  has one:

```sql
SELECT lower(email), count(*), group_concat(rowid) FROM users NOT INDEXED
WHERE email IS NOT NULL GROUP BY email COLLATE NOCASE HAVING count(*) > 1;
```

If you must repair the same table by section 3, 4, 5 or 7, write down this index's SQL and run
`DROP INDEX idx_email;` on the copy first. After the repair, run its SQL again in Grant, with that release
([how](#running-a-statement-in-grant)).

## 9. Values an upsert stored through excluded

An upsert that read the new row's key, as in `DO UPDATE SET b = excluded.id`, stored the key of
the row that was already there ([#390](https://github.com/crimson-knight/grant/issues/390)). No
check finds these rows. If your app has such an upsert, list the rows whose value equals their
own key, and compare them with their source:

```sql
SELECT id, b FROM t WHERE b = id;
```

## Put the repaired copy in place

Run section 2 once more on the copy. When it is clean, close every `sqlite3` window. With the app still
stopped, move the original away **together with its `-wal`, `-shm` and `-journal` files**. A
`-wal` file left behind would be read into the repaired file:

```sh
if [ -L app.db ]; then
  echo "Nothing moved: app.db is a symbolic link. Run this on the file it points to."
elif [ -e check/app.db ] && mkdir before-repair; then
  failed=""
  for end in "" -wal -shm -journal; do
    if [ -e "app.db$end" ]; then
      mv "app.db$end" before-repair/ || { failed="app.db$end"; break; }
    fi
  done
  if [ -z "$failed" ]; then
    for end in "" -wal -journal; do
      if [ -e "check/app.db$end" ]; then
        mv "check/app.db$end" . || { failed="check/app.db$end"; break; }
      fi
    done
  fi
  if [ -z "$failed" ]; then
    echo "The repaired copy is in place."
  else
    echo "Stopped: $failed could not be moved. Do not start any program yet."
  fi
else
  echo "Nothing moved: check/app.db is missing, or the folder before-repair is already there or could not be made."
fi
```

When it says that the copy is in place, start your programs, all of them built with that release.

If it says that `app.db` is a symbolic link, see [A symbolic link](#a-symbolic-link).

If it stopped at a file, keep every program stopped and go back to where you were:

1. If the file it names is in `check`, every `app.db` file that is already here again belongs to the repaired
   copy. Move those back to `check`.
2. Move the files in `before-repair` back here, and delete that folder, which is now empty.
3. Remove the cause that `mv` printed, and run the block again.

## Running a statement in Grant

Save this in the app's folder as `run_once.cr`, with your file and statement, and run it with
`crystal-alpha run run_once.cr`:

```crystal
require "grant"
require "grant/adapter/sqlite/grant_engine"

DB.connect("sqlite3:./check/app.db") do |connection|
  connection.exec "REINDEX idx_email"
end
```

## Which versions

Each fault was measured with the old releases themselves, from 0.27.0, the first with this engine,
through 0.32.1, except where the table says otherwise:

| Fault | Releases |
|---|---|
| Rows lost or the file damaged when several programs, processes or threads use it ([#571](https://github.com/crimson-knight/grant/issues/571)), sections 2 and 5 | 0.27.0 through 0.32.2 by the code; 0.32.2 was measured |
| Saved rows lost after `return` or `break` in a transaction block ([#589](https://github.com/crimson-knight/grant/issues/589)), on every database | Seen on 0.32.4; repaired in 0.32.5, except for the case at the top of this page |
| Rows lost by a failed DELETE (#351), section 6 | 0.27.0 through 0.32.1 |
| A row stored without its parent (#421, #422), section 6 | 0.32.1; earlier releases were not tested |
| Duplicate or overwritten rows (#352), sections 3 to 5 | 0.27.0 through 0.32.1 |
| An index on a column in single quotes (#428), section 7 | 0.27.0 through 0.32.1 |
| A wrong value through `excluded` (#390), section 9 | 0.27.0 through 0.32.1 |

The repairs were run on files that 0.32.1 wrote, and in section 7 also on files made by hand with
several duplicates. Each block was pasted into the `sqlite3` program in a terminal, on files with one,
two and many duplicates, and again with a wrong list and pasted twice.
