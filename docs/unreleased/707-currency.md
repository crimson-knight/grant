- #NUMBER2: **Every call that writes a `Grant::Money` value now writes its amount and its currency together, on all databases.**
  Before, `update_all`, `upsert`, `upsert_all`, `update_column`, `update_columns` and `import` with `update_on_duplicate` kept the old currency: 5.00 USD changed to 10.00 EUR read 10.00 USD. `insert`, `insert!`, `insert_all`, `insert_all!` and a column default left the currency empty, and the value read as `nil`.
  `update_counters` added 10 EUR to 5 USD and stored 15 USD. It now takes a `Grant::Money` in the currency of the row and raises `ArgumentError` for another one, before it writes.
  These calls now take `Grant::Money` or `nil` for a Money column. A plain number, text or `BigDecimal` raises `ArgumentError`. A column with a fixed currency takes only that currency.
  Rows that already hold a wrong or empty currency stay as they are. List the empty ones with `SELECT id FROM orders WHERE total IS NOT NULL AND total_currency IS NULL`.
