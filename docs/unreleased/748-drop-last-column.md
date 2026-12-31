- #748: **On Grant's SQLite engine, dropping the last column of a table could cut off the column before it.** It
  happened when the table's `CREATE TABLE` text holds a character that is not ASCII, such as `DEFAULT 'José'` or a
  column `größe`. `ALTER TABLE ... DROP COLUMN` and `remove_timestamps` then stored `zip TEX` in place of
  `zip TEXT` with no error, and every text in the column that reads as a number became that number: `'01234'`
  became 1234 and `'1.10'` became 1.1. With more such characters the end of a name or, in a table without rows, a
  whole column went, or the statement failed and changed nothing. The other columns now keep their text byte for
  byte. `remove_column` and `remove_columns` make the table again and were not affected. Affected releases: 0.27.0
  to 0.32.6.
  - Where a comment with a comma stands between the last two columns and leaves SQLite half a statement, SQLite
    refuses the drop, and so does the engine. The message is now SQLite's:
    `error in table t after drop column: incomplete input`. Where table constraints follow and SQLite would lose
    the first of them, the engine drops the column and keeps the constraint.
  - **What to check in your app:** list the declared types with `SELECT m.name, p.name, p.type FROM sqlite_schema m,
    pragma_table_info(m.name) p WHERE m.type = 'table'`. A type that is cut off, such as `TEX` or `VARCHA`, marks a
    damaged column. A list without such a type is no proof that a table is whole: a `NOT NULL`, a default or a whole
    column that went leaves no trace there, so compare every table with your migrations.
  - **How to mend a damaged table,** in a migration: first give a cut name back with
    `rename_column :people, :zi, :zip`, then the type with `change_column :people, :zip, :text`, then set a lost
    `NOT NULL` or default again. The changed values stay numbers in the form they have now: take every value that
    reads as a number from a backup.
