- Decimal primary keys now keep their declared precision and scale when
  Grant creates a table. On SQLite, looking up, changing or deleting a
  record with key 20.00 now addresses that record even when 0.20 also exists.
  - **What to check in your app:** Before the app writes, compare existing
    keys and foreign keys with a trusted source and correct any mismatches.
    At scale 2 on SQLite, an integer key of 21 means 0.21. The key for
    21.00 is 2100. Check existing column types too, especially MySQL keys
    that may have rounded fractional amounts. Upgrading leaves old rows
    and column definitions in place.
