# Grant's SQLite adapter on Grant's own engine only (`Grant::SQLiteEngine`).
# The program links no C SQLite library, and `Grant.settings.sqlite_engine`
# starts at `:grant`.
#
# WARNING: this engine has two confirmed bugs that can lose or damage data.
# Releases v0.31.0, v0.32.0 and v0.32.1 are confirmed affected; other releases
# that include the engine may be. A DELETE that fails inside a transaction can
# still lose the row on COMMIT (#351). INSERT OR REPLACE with a delete trigger
# or cascade can store duplicates in a UNIQUE column and damage its index
# (#352). Until a fixed release is out, require `"grant/adapter/sqlite"`, which
# uses the C library. README.md, "SQLite on Grant's own engine", says who is
# affected, what the change needs and how to check a database.
#
# ```
# require "grant/adapter/sqlite/grant_engine"
# ```
#
# To run on the system's C SQLite library instead, require
# `"grant/adapter/sqlite"` (or add `require "grant/adapter/sqlite/libsqlite3"`):
# the setting then starts at `:libsqlite3`, and `:grant` stays available.
require "./adapter"
require "../../grant/drivers/sqlite3/grant_engine"
