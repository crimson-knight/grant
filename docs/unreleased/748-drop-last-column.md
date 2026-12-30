- #748: **On Grant's SQLite engine, dropping the last column of a table could cut off the column before it.** It
  happened when the table's `CREATE TABLE` text holds a character that is not ASCII, such as `DEFAULT 'José'` or a
  column `größe`. `ALTER TABLE ... DROP COLUMN` and `remove_timestamps` then stored `zip TEX` in place of
  `zip TEXT` with no error, and `'01234'` was changed to the number 1234. With more such characters the end of a
  name or, in a table without rows, a whole column went, or the statement failed and changed nothing. The other
  columns now keep their text byte for byte. `remove_column` and `remove_columns` make the table again and were
  not affected.
  - Where a comment with a comma stands between the last two columns, SQLite refuses the drop, and so does the
    engine. The message is now SQLite's: `error in table t after drop column: incomplete input`.
  - **What to check in your app:** list the declared types with `SELECT m.name, p.name, p.type FROM sqlite_schema m,
    pragma_table_info(m.name) p WHERE m.type = 'table'`. A type that is cut off, such as `TEX` or `VARCHA`, marks a
    damaged column. Give it its type again with `change_column :people, :zip, :text` in a migration, and take
    leading zeros that were lost from a backup. A `NOT NULL`, default or whole column that went leaves no trace:
    compare the table with your migrations.
