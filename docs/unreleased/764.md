- Decimal primary keys now keep their declared precision and scale when
  Grant creates a table. On SQLite, looking up, changing or deleting a
  record with key 20.00 now addresses that record even when 0.20 also exists.
  - **What to check in your app:** Before the app writes, back up the table
    and compare keys and foreign keys with trusted records. At scale 2 on
    SQLite, an integer key of 21 means 0.21. The key for 21.00 is 2100.
    Check for collisions before correcting any mismatches.
  - Starting the app leaves existing columns unchanged. On an existing table,
    `migrator.create` reports a duplicate table and `create(if_not_exists: true)`
    leaves the table in place. Neither changes its type.
  - On MySQL, use `SHOW CREATE TABLE` to compare the primary key's DECIMAL
    precision and scale with the model. To change them, use an explicit
    migration with `ALTER TABLE` and `MODIFY COLUMN`. Preserve the other
    column attributes and migrate matching foreign keys too. Restore any
    rounded keys from trusted records before resuming writes.
