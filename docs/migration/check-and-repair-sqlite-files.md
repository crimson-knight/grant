# Check and repair a SQLite file written by Grant's own engine

For apps that use SQLite through Grant's own engine:
`require "grant/adapter/sqlite/grant_engine"`, in `config/database.cr` of an Amber app.
Apps on the C library (`require "grant/adapter/sqlite"`), PostgreSQL or MySQL have nothing to do.

Grant 0.32.2 fixes several faults in that engine. It stops new damage, and it changes nothing
that is already in your file. This page finds and repairs what an earlier version left there.

- [Before you start](#before-you-start)
- [1. Look for two kinds of index](#1-look-for-two-kinds-of-index)
- [2. Check the file](#2-check-the-file)
- [3. Duplicates in a UNIQUE column](#3-duplicates-in-a-unique-column)
- [4. Duplicate keys in a WITHOUT ROWID table](#4-duplicate-keys-in-a-without-rowid-table)
- [5. An overwritten row](#5-an-overwritten-row)
- [6. Rows lost by a failed DELETE](#6-rows-lost-by-a-failed-delete)
- [7. An index made as ON users('email')](#7-an-index-made-as-on-usersemail)
- [8. An index made as "email COLLATE NOCASE"](#8-an-index-made-as-email-collate-nocase)
- [9. Values an upsert stored through excluded](#9-values-an-upsert-stored-through-excluded)

## Before you start

1. Build the app with Grant 0.32.2, but do not start it yet.
2. Stop every process that uses the file.
3. Copy the database, with any `-wal` and `-journal` files beside it, and work on the copy.
   Put the repaired copy in place when its checks are clean.
4. Use the `sqlite3` program for every step, except where a step says to use Grant. Grant's own
   `PRAGMA integrity_check` misses some of this damage until the next release
   ([#384](https://github.com/crimson-knight/grant/issues/384)), and `REINDEX` in Grant 0.27.0
   through 0.32.1 does nothing and gives no error. Run it with 0.32.2 or the `sqlite3` program.
5. Keep `REINDEX` for the step that names it. Run too early, it can erase the last trace of a
   lost row (section 5).

Table, column and index names below are examples: use your own.

## 1. Look for two kinds of index

```sql
SELECT name, tbl_name, sql FROM sqlite_schema
WHERE type = 'index' AND (sql LIKE '%COLLATE%)%)%' OR sql LIKE '%(%''%');
```

The list can hold harmless indexes too, so read the SQL:

| The index's SQL | What to do |
|---|---|
| `ON users('email')`: the column in **single quotes** | Go through section 2, then do section 7 **before the app starts on 0.32.2** |
| `ON "users" ((email COLLATE NOCASE))`: COLLATE inside a **second pair of parentheses**, as `add_index :users, "email COLLATE NOCASE"` writes it | Leave it as it is, and read section 8 before you repair anything in its table |
| Anything else, such as `(email)`, `("email")`, `("email" COLLATE NOCASE)` or `(lower(email))` | Nothing: these were always right |

## 2. Check the file

```sh
sqlite3 copy.db "PRAGMA integrity_check; PRAGMA foreign_key_check;"
```

| Result | Meaning | Go to |
|---|---|---|
| `ok` and nothing else | No damage these checks can see | Section 6 has the exception |
| `non-unique entry in index ...` | Duplicate values in a UNIQUE column ([#352](https://github.com/crimson-knight/grant/issues/352)) | Section 3 |
| `row not in PRIMARY KEY order for ...` | Duplicate keys in a WITHOUT ROWID table (#352) | Section 4 |
| `wrong # of entries in index ...` | A row may have been overwritten (#352) | Section 5 |
| A line such as `settings\|20\|teams\|0` | Row 20 of `settings` points to a `teams` row that is gone ([#351](https://github.com/crimson-knight/grant/issues/351)) | Section 6 |
| `row 1 missing from index ...`, for an index section 1 found | The index was written the wrong way | Section 7 or 8 |
| `malformed database schema (idx_zz) - no such column: zz` | An index names a column that does not exist | Section 7 |

Every line about an index of section 8 is expected. It says nothing about your rows.

## 3. Duplicates in a UNIQUE column

Find them:

```sql
SELECT a, count(*), group_concat(rowid) FROM p NOT INDEXED
WHERE a IS NOT NULL GROUP BY a HAVING count(*) > 1;
```

Decide which row to keep, then delete the others in the `sqlite3` shell. Here that is rowid 1;
write `rowid IN (7, 250)` for several:

```
.bail on
.dbconfig enable_trigger off
PRAGMA foreign_keys = OFF;
DELETE FROM p WHERE rowid = 1;
REINDEX p;
PRAGMA integrity_check;
```

Triggers must be off. Otherwise the delete trigger puts the row back, and the `DELETE` fails.
`REINDEX` fails until the duplicates are gone.

## 4. Duplicate keys in a WITHOUT ROWID table

A plain `DELETE` misses the duplicate, so copy the rows out and back:

```
.bail on
.dbconfig enable_trigger off
PRAGMA foreign_keys = OFF;
BEGIN IMMEDIATE;
CREATE TEMP TABLE keep AS SELECT * FROM w;
DELETE FROM temp.keep WHERE k = 'b' AND v = 'two';
DELETE FROM w;
INSERT INTO w SELECT * FROM temp.keep;
COMMIT;
REINDEX w;
PRAGMA integrity_check;
```

## 5. An overwritten row

Before `REINDEX`, list the values that only the index still holds:

```sql
SELECT code FROM teams INDEXED BY sqlite_autoindex_teams_1 WHERE code IS NOT NULL
EXCEPT SELECT code FROM teams NOT INDEXED;
```

Write them down, then run `REINDEX teams;`. The file is then sound, but the row is still missing.
Only its indexed value can be recovered. Child rows that the cascade deleted are gone as well.

## 6. Rows lost by a failed DELETE

- No SQL command brings these rows back. Restore them from a backup.
- The child row's foreign key column holds the missing parent's key. Create the parent again by
  hand with that key, or remove the child row. Then run the checks of section 2 again.
- Some losses leave no such child row, so a clean check does not prove that no row was lost.
- Compare with a backup if a table has an `ON DELETE SET NULL` key on an `INTEGER PRIMARY KEY`
  column and the app logged `datatype mismatch` on a delete inside a transaction. That is the
  only trigger we have tested on released versions.

## 7. An index made as ON users('email')

The engine read the quoted name as a piece of text, so every entry of the index held the word
`email` ([#428](https://github.com/crimson-knight/grant/issues/428)). Repair the index before the
app starts on 0.32.2. Until then a SELECT can miss rows without an error, and an UPDATE or DELETE
fails with "database disk image is malformed".

```sql
PRAGMA integrity_check;
REINDEX idx_email;
PRAGMA integrity_check;
```

The first check lists lines such as `row 1 missing from index idx_email`. The second says `ok`
for this index. If `REINDEX` fails with `UNIQUE constraint failed: users.email`, the column holds
duplicates.

### The column holds duplicates

This happens when an earlier Grant wrote to a file that C SQLite made. Read the index's own SQL
first, because the steps must keep its COLLATE, DESC and WHERE:

```sql
SELECT sql FROM sqlite_schema WHERE name = 'idx_email';
-- CREATE UNIQUE INDEX idx_email ON users('email' COLLATE NOCASE DESC) WHERE active = 1
```

Find the duplicates by that rule. Leave out `active = 1` and `COLLATE NOCASE` if your index has
neither:

```sql
SELECT email, count(*), group_concat(rowid) FROM users NOT INDEXED
WHERE email IS NOT NULL AND active = 1
GROUP BY email COLLATE NOCASE HAVING count(*) > 1;
```

Decide which row to keep. Drop the index, delete the other rows (rowid 4 here), then run the
index's own SQL again with the column in double quotes:

```sql
DROP INDEX idx_email;
DELETE FROM users WHERE rowid = 4;
CREATE UNIQUE INDEX idx_email ON users("email" COLLATE NOCASE DESC) WHERE active = 1;
PRAGMA integrity_check;
```

### The index names a column that does not exist

C SQLite refuses to open such a file. In Grant 0.32.2, `REINDEX` and every write to that table fail
with `no such column: zz` until the index is dropped. With the `sqlite3` program:

```
.bail on
.dbconfig defensive off
PRAGMA writable_schema = ON;
DELETE FROM sqlite_schema WHERE type = 'index' AND name = 'idx_zz';
PRAGMA writable_schema = OFF;
VACUUM;
```

Or run `DROP INDEX idx_zz` in Grant ([how](#running-a-statement-in-grant)).

### Rows that were lost

No step brings these back, and no check shows them. Compare with a backup if an earlier Grant
made a **UNIQUE** index this way. Every row counted as a duplicate of the first one, so:

- `INSERT` failed with a UNIQUE error for every row after the first.
- `INSERT OR IGNORE` dropped the new row without an error.
- `INSERT OR REPLACE` deleted the row that was there, though its value was different.

## 8. An index made as "email COLLATE NOCASE"

`add_index :users, "email COLLATE NOCASE"` makes an index that Grant sorts by upper and lower
case and C SQLite does not. Grant 0.32.2 keeps that, so your app works as before. The next
release changes it ([#455](https://github.com/crimson-knight/grant/issues/455)).

- **The `sqlite3` program's `integrity_check` reports errors** for this index, such as
  `row 1 missing from index idx_email`, when values have mixed case. Your rows are not damaged.
- **Do not run the `sqlite3` program's `REINDEX` on this index, or a plain `REINDEX;` on its
  file, while Grant uses the file.** It makes the index right for C SQLite and wrong for Grant: a
  DELETE then fails with "database disk image is malformed". If it has happened, run
  `REINDEX idx_email` in Grant 0.32.2 ([how](#running-a-statement-in-grant)).
- **With `unique: true`, `A@x` and `a@x` are both stored.** C SQLite would refuse the second. The
  next release will need such pairs resolved. List them with:

```sql
SELECT lower(email), count(*), group_concat(rowid) FROM users NOT INDEXED
WHERE email IS NOT NULL GROUP BY email COLLATE NOCASE HAVING count(*) > 1;
```

If you must repair the same table by section 3 or 5, write down this index's SQL and run
`DROP INDEX idx_email;` first. After the repair, run its SQL again in Grant 0.32.2.

## 9. Values an upsert stored through excluded

An upsert that read the new row's key, as in `DO UPDATE SET b = excluded.id`, stored the key of
the row that was already there ([#390](https://github.com/crimson-knight/grant/issues/390)). No
check finds these rows. If your app has such an upsert, list the rows whose value equals their
own key, and compare them with their source:

```sql
SELECT id, b FROM t WHERE b = id;
```

## Running a statement in Grant

Save this in the app's folder as `run_once.cr`, with your file and statement, and run it with
`crystal-alpha run run_once.cr`:

```crystal
require "grant"
require "grant/adapter/sqlite/grant_engine"

DB.connect("sqlite3:./copy.db") do |connection|
  connection.exec "REINDEX idx_email"
end
```

## Which versions

Sections 3 to 6 were reproduced on 0.30.0, 0.31.0, 0.31.1, 0.32.0 and 0.32.1, and their repairs
were run on files written by 0.32.1. The repairs of section 7 were run on files written by 0.27.0,
0.30.0 and 0.32.1, except the one for duplicates with a COLLATE and WHERE, which ran on 0.32.1.
Other releases were not run. The engine first shipped in 0.27.0, so check any file that 0.27.0 to
0.32.1 wrote. The steps on this page were run with C SQLite 3.51.0.
