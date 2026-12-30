# Migrations

Grant gives you two ways to manage schema:

- **`Model.migrator`** — a tiny built-in migrator that creates a table directly
  from your model's `column` declarations. Great for tests and quick prototypes
  (it is what the [Quick Start](quick_start.md) uses).
- **[micrate](#database-migrations-with-micrate)** — an external, versioned SQL
  migration tool. **For real applications, prefer micrate (or hand-written SQL
  migrations):** it gives you ordered up/down migrations, history, and full
  control over schema changes. `Model.migrator` only ever (re)creates the table
  shape implied by your current columns — it has no concept of versions, alters,
  indexes, or rollbacks.

## The built-in `Model.migrator`

Every model gains a class method `migrator` that returns a small migrator object
bound to that model. The migrator reads the model's `column` declarations
(names, types, nilability, `primary: true`, `column_type:` overrides,
`timestamps`) and emits a single `CREATE TABLE` matching them.

```crystal
class User < Grant::Base
  connection primary
  table users

  column id : Int64, primary: true
  column name : String
  column email : String?
  timestamps
end

User.migrator.drop_and_create   # DROP TABLE IF EXISTS users; then CREATE TABLE users (...)
```

### API

`Model.migrator(table_options = "")` returns a `Grant::Migrator::Migrator(Model)`.
Pass `table_options` to append a raw clause to the `CREATE TABLE` (e.g. a MySQL
engine/charset):

```crystal
User.migrator(table_options: "ENGINE=InnoDB DEFAULT CHARSET=utf8").create
```

The migrator object exposes:

| Method            | What it does                                                                 |
| ----------------- | --------------------------------------------------------------------------- |
| `drop_and_create` | Runs `drop` then `create` — drops the table if present, then recreates it.  |
| `create`          | Executes `CREATE TABLE` built from the model's columns.                     |
| `drop`            | Executes `DROP TABLE IF EXISTS <table>`.                                     |
| `create_sql`      | Returns the `CREATE TABLE` SQL **as a String** without executing it.        |
| `drop_sql`        | Returns the `DROP TABLE IF EXISTS <table>` SQL **as a String** (no exec).   |

```crystal
m = User.migrator

m.drop_and_create   # drop (if exists) + create, in one call
m.create            # just CREATE TABLE
m.drop              # just DROP TABLE IF EXISTS

# Inspect the SQL without touching the database:
puts m.create_sql   # => "CREATE TABLE users(...);"
puts m.drop_sql     # => "DROP TABLE IF EXISTS users;"
```

### How the table is generated

- The column marked `primary: true` becomes the `PRIMARY KEY`. For an
  auto-incrementing primary key the adapter's auto type is used (e.g.
  `BIGSERIAL` on Postgres); otherwise the column's own type is used.
- Each non-primary `column` maps to the adapter's SQL type for its Crystal type.
  Non-nilable columns get `NOT NULL`; nilable columns (`String?`) do not.
- Scalar literal column defaults (`String`, numeric, `Bool`, and `nil`) become
  SQL `DEFAULT` clauses. String defaults escape embedded apostrophes. Crystal
  expressions that are not literals remain record-side defaults because an
  arbitrary Crystal expression has no general SQL equivalent.
- A `column ... , column_type: "TEXT"` override is emitted verbatim as the SQL
  type.
- `created_at` / `updated_at` (from `timestamps`) get the adapter's timestamp
  type.
- An unsupported Crystal type for the active adapter raises at migrate time
  (`Migrator(...) doesn't support '<type>' yet.`).

### Limitations (why micrate for production)

`Model.migrator` deliberately does **one** thing — materialize the current
table shape. It does **not** create indexes or unique constraints, alter
existing tables, add/drop columns incrementally, or track migration versions,
and `drop_and_create` is destructive (it drops the table and all its data).
Use it for test setup and throwaway prototypes; use micrate or SQL migrations
(below) for anything whose schema evolves over time or holds data you care
about.

## Database Migrations with micrate

If you're using Grant to query your data, you likely want to manage your database schema as well. Migrations are a great way to do that, so let's take a look at [micrate](https://github.com/amberframework/micrate), a project to manage migrations. We'll use it as a dependency instead of a pre-build binary.

### Install

Follow [Installing Micrate](advanced/data-management/migrations.md#installing-micrate),
which pins the dependencies and builds `bin/micrate`. It reads the database URL
from `DATABASE_URL`.

We should now be able to run micrate commands.

`$ bin/micrate help` => should output help commands.

### Creating a migration

Let's create a `posts` table in our database.

```sh
$ bin/micrate scaffold create_posts
```

This will create a file under `db/migrations`. Let's open it and define our posts schema.

```sql
-- +micrate Up
-- SQL in section 'Up' is executed when this migration is applied
CREATE TABLE posts(
  id BIGSERIAL PRIMARY KEY,
  title VARCHAR NOT NULL,
  body TEXT NOT NULL,
  created_at TIMESTAMP,
  updated_at TIMESTAMP
);

-- +micrate Down
-- SQL section 'Down' is executed when this migration is rolled back
DROP TABLE posts;
```

And now let's run the migration

```sh
$ bin/micrate up
```

You should now have a `posts` table in your database ready to query.

## Create-table DSL and column options

`Grant::Schema::SchemaStatements` builds DDL for tables that do not come from a
model. Each operation has a `*_statements` form that returns the SQL and a plain
form that runs it. `AdapterStatements` runs on a real adapter;
`RecordingStatements` records the SQL for any `Grant::Schema::Dialect` without a
database, which is how the specs assert the SQL of all three adapters.

```crystal
statements = Grant::Schema::AdapterStatements.new(User.adapter)

statements.create_table(:users, comment: "People", if_not_exists: true) do |t|
  t.string :name, null: false, limit: 100, collation: "C"
  t.decimal :balance, precision: 12, scale: 2, default: 0
  t.datetime :seen_at, default_sql: "CURRENT_TIMESTAMP"
  t.timestamps precision: 6 # created_at, updated_at, NOT NULL
end

# join table, composite key
statements.create_table(:memberships, id: false, primary_key: [:user_id, :group_id]) do |t|
  t.bigint :user_id
  t.bigint :group_id
end

statements.add_timestamps(:posts, null: true)
statements.remove_timestamps(:posts)
statements.change_column_default(:users, :role, from: nil, to: "member")
```

`create_table` options: `id:` (`true`/`:bigint`, `:integer`, `:smallint`,
`:uuid`, `:string`, `false`), `primary_key:` (auto column name, or an array of
declared columns), `if_not_exists:`, `temporary:`, `force:` (`true` or
`:cascade`, cascade on PostgreSQL only), `comment:` (PostgreSQL and MySQL) and
`options:` (raw trailing SQL).

Column kinds: `string`, `text`, `integer`, `smallint`, `tinyint`, `bigint`,
`boolean`, `float` (4 byte), `double` (8 byte), `decimal`, `datetime`,
`timestamp`, `time`, `date`, `binary`, `json`, `jsonb` (PostgreSQL only), `uuid`,
or `column :x, "raw type"`. Options: `null:`, `default:`, `default_sql:`,
`limit:`, `precision:`, `scale:`, `comment:`, `collation:`, `array:` (PostgreSQL
only), `primary_key:`. SQL expression defaults are emitted verbatim on
PostgreSQL and parenthesized on MySQL and SQLite where those databases need it.

Model `column` declarations take the same `null:`, `limit:`, `precision:`,
`scale:`, `comment:`, `collation:` and `default_sql:` options, and several
`primary: true` columns produce `PRIMARY KEY (a, b)`:

```crystal
column code : String, limit: 20, collation: "C", comment: "Public code"
column issued_at : Time, precision: 3, default_sql: "CURRENT_TIMESTAMP"
Invoice.migrator.create(if_not_exists: true, comment: "Invoices")
```

Known limits: a `NOT NULL` `add_timestamps` without a default fails on a SQLite
table that has rows;
column comments are skipped on SQLite; Grant models cannot yet hold `Int8`,
`Int16`, `BigDecimal`, `JSON::Any` or `Bytes` values, so those types are mapped
for the DSL and the type catalog but not exercised through model persistence
(a model with a `BigDecimal` column does not compile once it is queried, so
`precision:`/`scale:` on a model column apply to `Time` precision today).
An enum column maps to the `T` of its `Grant::Converters::Enum(E, T)`
converter, `String` by default.

### Dropping a SQLite table

With `disable_ddl_transaction!`, SQLite can apply foreign key actions during
`DROP TABLE`. If foreign keys are on and a row in another table refers to a
row you would drop, `drop_table` raises `Grant::Schema::ReferencedTableError`
before sending the drop. The error lists each referencing table and its
`ON DELETE` action. Both SQLite engines check the target database, including
an attached database. The check also runs when Grant reverses `create_table`,
replaces a table with `force:`, or runs `drop_join_table`.

Suppose `posts(id, title)` has a primary key on `id`, and `comments.post_id`
references it. Choose one of these migrations.

**Keep the comments and their links.** Use Grant's normal migration
transaction for the complete rebuild. Grant turns off enforcement before
the transaction and restores the original setting afterward.

```crystal
class RebuildPostsKeepingComments < Grant::Schema::Migration
  migration_version 20261222000506

  def up : Nil
    execute "CREATE TABLE new_posts(id INTEGER PRIMARY KEY, title VARCHAR(50))"
    execute "INSERT INTO new_posts SELECT id, title FROM posts"
    drop_table :posts
    execute "ALTER TABLE new_posts RENAME TO posts"
  end
end
```

**Let SQLite apply its rules.** With enforcement on, this migration deletes
matching comments for `ON DELETE CASCADE` or clears their post IDs for
`ON DELETE SET NULL`. A `RESTRICT` constraint can still stop the drop.

```crystal
class DropPostsWithActions < Grant::Schema::Migration
  migration_version 20261222000505
  disable_ddl_transaction!

  def up : Nil
    drop_table :posts, allow_foreign_key_actions: true
  end
end
```

The `cascade:` option applies only to PostgreSQL. For a manual rebuild
outside a transaction, see the enforcement steps below.

An empty child table, a NULL key, an unmatched key and self-references
alone leave the drop unchanged. `if_exists: true` still skips a missing table.
With enforcement on, Grant checks the catalog and may scan child rows until
it finds a match for each key. A savepoint covers the names in one call.
Earlier statements in a migration without a transaction remain in effect.

### Rebuilding a SQLite table with your own SQL

Some changes to a SQLite table need a rebuild: create a new table, copy the rows, `DROP` the old table,
rename. If `foreign_keys` is on, the `DROP` also acts on the rows that refer to the table, without an
error: `ON DELETE SET NULL` sets those references to NULL, and `ON DELETE CASCADE` deletes those rows.
Those rows fire the triggers of their own tables, and one that names a missing table refuses the `DROP`.
C SQLite does the same. So turn the keys off first:

- **When Grant rebuilds a table itself**, as for `change_column` or `remove_column`, it does this for you.
- **A `Grant::Schema` migration** also does it for your own SQL and for `drop_table`. It opens the transaction itself, so
  leave out `BEGIN` and `COMMIT`.
- **Raw SQL belongs to its author.** Grant sends `execute` text and SQL files as written.
  With `disable_ddl_transaction!` or `-- +micrate NoTransaction`, put the pragmas
  around a manual rebuild yourself. A raw `DROP TABLE` runs without the `drop_table` check.
- **`bin/micrate`** runs every file in a transaction, where the `PRAGMA` does nothing. Leave
  `foreign_keys` out of its `DATABASE_URL` while such a file runs; the keys are then off.

```sql
PRAGMA foreign_keys = OFF;
BEGIN;
CREATE TABLE new_posts(id INTEGER PRIMARY KEY, title VARCHAR(50));
INSERT INTO new_posts SELECT id, title FROM posts;
DROP TABLE posts;
ALTER TABLE new_posts RENAME TO posts;
COMMIT;
PRAGMA foreign_keys = ON;
```

Put the `PRAGMA` before `BEGIN`: inside a transaction it does nothing.

`DROP TABLE` also removes the table's indexes and triggers. Create them again before `COMMIT`. When Grant
rebuilds a table itself, it does that for you: see [Triggers and views](#triggers-and-views-when-grant-rebuilds-a-sqlite-table).

Then run `PRAGMA foreign_key_check`. With the keys off, nothing else reports a row whose parent was not
copied.

### Constraints and indexes when Grant rebuilds a SQLite table

The calls in the next section that make a new table keep each constraint and index as it is written. Only
`remove_column` takes some away, by what uses the removed column:

| What uses the column | What `remove_column` does |
|---|---|
| Nothing: its name is only in a text such as `'email'`, a comment or a longer word | Keeps the constraint or index |
| A table's `UNIQUE`, `CHECK` or `FOREIGN KEY`, or an index | Removes it with the column, and logs one line about it at `warn` |
| A table's `PRIMARY KEY (...)`, or another column's own `CHECK`, generated value or `REFERENCES` | Raises `Grant::Schema::InvalidDefinition`; the table stays as it was |

A column with `PRIMARY KEY` in its own definition, such as `id INTEGER PRIMARY KEY`, is removed without an error,
and the table then has no primary key.

### Triggers and views when Grant rebuilds a SQLite table

SQLite cannot change most parts of a table in place, so `change_column`, `change_column_default`,
`remove_column`, `add_foreign_key` and similar calls make a new table and copy the rows. The table keeps
its triggers, with the same text and in the same order, and copying the rows fires none of them. Views, and
triggers on other tables, stay as they are.

A trigger or view that cannot work on the new table, for example because it names the column you remove,
stops the change with `Grant::Schema::InvalidDefinition`. The error names it, and the table, its rows, its
indexes and its triggers are as they were. Drop it first and create it again afterward:

```crystal
def up
  execute "DROP TRIGGER log_new_posts"
  remove_column :posts, :subtitle
  execute "CREATE TRIGGER log_new_posts AFTER INSERT ON posts BEGIN INSERT INTO log VALUES (new.title); END"
end
```

- A trigger or view that failed before the change for a reason of its own is kept as it is.
- SQLite reads a name in double quotes as text when no such column exists. Grant stops the change when the
  removed column is written that way in a trigger or view. Write text in single quotes.
- Grant switches `PRAGMA foreign_keys` off for the rebuild and then puts it back to what it was, on or off,
  also when the change fails. A list of statements that Grant only returns, for example from
  `remove_column_statements`, always ends with `PRAGMA foreign_keys = ON`.

### Cost

SQLite can scan referencing rows before a drop and copies rows during a rebuild. Adding a column with a
constant default is metadata-only on PostgreSQL 11+ and can rewrite the table on
MySQL. Changing a default is metadata-only on PostgreSQL and MySQL 8+, and may
rewrite on older MySQL.
