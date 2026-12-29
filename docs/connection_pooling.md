# Connection pools, replicas and failover

This page documents the connection API that exists today. It supersedes the
sketches in `docs/infrastructure/database-scaling.md` for anything about pools.

## Establishing connections

```crystal
Grant::ConnectionRegistry.establish_connection(
  database: "primary",
  adapter: Grant::Adapter::Pg,
  url: "postgres://localhost/app",
  role: :writing,
  pool_size: 25,
  checkout_timeout: 5.seconds,
)
```

Or from a model: `User.establish_connection(url: "...", adapter: Grant::Adapter::Pg, pool_size: 10)`.
Establishing a key that already exists replaces the connection and closes the
old pool.

| Option | Default | Meaning |
| --- | --- | --- |
| `pool_size` | 25 | Most connections the pool opens, 1 or more |
| `initial_pool_size` | 2 | Connections opened up front, 0 or more (capped at `pool_size`) |
| `max_idle_pool_size` | `pool_size` for PostgreSQL and MySQL, driver default (1) for SQLite | Idle connections kept; a burst reuses them instead of reconnecting |
| `checkout_timeout` | 5 s | How long a fiber waits for a connection before `Grant::ConnectionTimeoutError` |
| `retry_attempts` / `retry_delay` | 1 / 0.2 s | Retries of a refused connection, and of one lost read, with exponential backoff capped at 5 s |
| `idle_timeout`, `min_connections`, `keepalive`, `max_age`, `reaping_frequency` | off | Opt-in reaper (see below) |
| `prepared_statements` | `true` | Postgres parses each statement once per connection and reuses it; `false` for PgBouncer in transaction mode sends every statement unnamed (SQLite always prepares) |
| `statement_limit` | 1000 | Prepared statements cached per connection; 0 disables the cache |
| `health_check` | `true` | `false` turns off the background health checks of this connection (see below) |
| `health_check_interval`, `health_check_timeout` | 30 s, 5 s | How often a background health check runs, and how long it waits for an answer |

A `pool_size` below 1, or a negative `initial_pool_size` or `statement_limit`,
raises `ArgumentError` when it is set. A `pool:` below 1 in a database file raises
`Grant::DatabaseConfigurationError` with the name of the entry, and none of the
file's connections is registered.

A SQLite `:memory:` database always gets a pool of one connection, because a
second connection would be a different, empty database.

## Retries

* A refused connection is retried up to `retry_attempts` times.
* A connection lost during a plain read (`SELECT`, `SHOW`, `EXPLAIN`, `VALUES`)
  outside a transaction is retried once.
* A lost write, a `WITH` statement, a call without SQL and anything inside a
  transaction is never retried: it raises `Grant::ConnectionFailed`, because the
  server may already have applied it.

## Inspecting and tearing down

```crystal
User.connection_pool.stat  # => PoolStat(size: 25, connections: 3, busy: 1, idle: 2, waiting: 0, ...)
User.connected?            # pool established and answering SELECT 1
Grant::ConnectionRegistry.pool_stats
Grant::ConnectionRegistry.remove_connection("primary", :reading, replica_index: 1)
Grant::ConnectionRegistry.disconnect_all!  # close every pool; each reopens on next use
```

`stat` reads the driver pool's counters and atomics and takes no lock. Pools are
always closed after the registry lock is released.

Closing a pool closes its idle connections at once. A connection that is in use
finishes its work, also an open transaction, and closes when it is released. A
call that was waiting for a connection of the closed pool gets a new one, which
closes when the call is done. When a connection fails to close, the others are
still closed, and then the first error is raised.

`remove_connection`, `clear_all` and establishing a connection again have changed
the registry by the time they close the old pool, so they log such an error as a
warning that names the connection (`primary:writing`). A replacement is usable
right away. A health check that was still at work may open the old pool once more
and closes it when it ends. On a reference you kept to the old adapter,
statements still work and open a new pool; call `disconnect!` on it when you are
done.

`Adapter#active?`, `#verify!` (raises `Grant::ConnectionFailed`) and
`#reconnect!` are the liveness API; `Grant::ConnectionRegistry.verify!` also
updates the health monitor, so a recovered connection is used again at once.

## Background health checks

Grant sends `SELECT 1` to every connection each `health_check_interval` and marks
one that does not answer as unhealthy. An app with a local SQLite file, or one
whose servers are watched by another tool, can turn this off.

For one connection:

```crystal
Grant::ConnectionRegistry.establish_connection(
  database: "local",
  adapter: Grant::Adapter::Sqlite,
  url: "sqlite3:./local.db",
  health_check: false,
)
```

For every connection, before the first one is established:

```crystal
Grant.settings.health_checks_enabled = false
```

A connection is checked in the background only when both switches are on, so
`health_check: true` does not override the setting. The setting is read when a
connection is established or its interval changes; a check that is already
running keeps running. A connection with a `url_provider` reads the setting when
it is first used, because Grant builds it then.

With the background checks off:

* `Grant::ConnectionRegistry.verify!` still asks the database when you call it.
  A connection it finds unhealthy stays so until a later `verify!` succeeds.
* Grant does not notice by itself that a server went away, so it does not route
  around it (see [Replicas](#replicas)).
* The reaper and the check of a connection that sat idle (`verify_idle_after`)
  work as before.

`establish_connections` takes the same switch per database, alone or with the
other health settings:

```crystal
Grant::ConnectionRegistry.establish_connections({
  "local" => {
    adapter:      Grant::Adapter::Sqlite,
    url:          "sqlite3:./local.db",
    health_check: false,
  },
  "reports" => {
    adapter:      Grant::Adapter::Sqlite,
    url:          "sqlite3:./reports.db",
    health_check: {enabled: true, interval: 60.seconds, timeout: 2.seconds},
  },
})
```

In this hash a key that is left out or `nil` keeps its default. A value of the
wrong type, such as `health_check: "false"`, raises
`Grant::DatabaseConfigurationError` before any connection of the hash is
established:

```
Database "local": health_check must be a Bool or a NamedTuple (got String)
```

A `database.yml` file has no key for health checks; use the setting.

## Reaper

With `idle_timeout`, `keepalive` or `max_age` set, a `Grant::PoolReaper` wakes
every `reaping_frequency` (default one minute). It closes idle connections down
to `min_connections` once nothing was checked out for `idle_timeout`, retires
idle connections open longer than `max_age`, and runs `SELECT 1` on idle
connections every `keepalive`. A connection that passes `max_age` while checked
out is closed when it is returned. The reaper never holds the pool's mutex
during I/O.

## Replicas

```crystal
Grant::ConnectionRegistry.establish_replicas(
  database: "primary", adapter: Grant::Adapter::Pg,
  urls: ["postgres://replica-a/app", "postgres://replica-b/app"])

class ApplicationRecord < Grant::Base
  configure_connection(load_balancing_strategy: Grant::LeastConnectionsStrategy.new)
end
```

Strategies: `RoundRobinStrategy` (default), `RandomStrategy`,
`LeastConnectionsStrategy` (fewest connections checked out right now),
`WeightedStrategy` (register replicas with `replica_weight:`). Choosing a
replica reads an immutable list and allocates nothing.

`get_adapter` health checks every role. An unhealthy connection is skipped for
the next in its chain: reading, then writing, then primary. When nothing is
healthy it returns the requested connection so the caller sees the real error.

## Pinning one connection

```crystal
User.with_connection do |raw|
  raw.exec("CREATE TEMP TABLE scratch (id INTEGER)")
  User.connection.execute("INSERT INTO scratch VALUES (1)")
end
```

Every Grant statement of the fiber on that adapter, and any transaction opened
inside the block, uses the pinned connection. The block holds a pool connection
for its whole run: keep slow non-database work out of it.

`raw.transaction` and `raw.begin_transaction` open a Grant transaction, so raw
statements and saves are stored together or not at all:

```crystal
User.with_connection do |raw|
  raw.transaction do
    raw.exec("INSERT INTO audits (note) VALUES ('new user')")
    User.create!(name: "Ada")
  end # stores both rows, or neither when the block raises
end
```

After `raw.begin_transaction`, end the transaction yourself, with `commit` or
`rollback`, before the `with_connection` block ends. The same goes for
`User.connection.begin_transaction` inside the block. A transaction that is
still open when the block ends is rolled back, and the block raises
`Grant::Transaction::LeftOpenError`:

```crystal
User.with_connection do |raw|
  raw.begin_transaction
  User.create!(name: "Ada")
end # raises Grant::Transaction::LeftOpenError, and Ada is not stored
```

This is the work of the outermost block, the one that took the connection from
the pool. A `with_connection` inside it, or inside an open transaction, uses the
same connection and leaves it as it is: a savepoint that you open there and do not
end goes on, and ends with the transaction around it.

When the block raises an error of its own, that error reaches you instead, and
the rollback is logged as a warning. The pool translates an escaping
`IO::Error` to `Grant::ConnectionFailed`.

A second fiber that calls `raw.begin_transaction` while Grant owns a transaction
on that connection gets `DB::Error` before BEGIN. The same rule applies while
BEGIN is pending. An idle loan still uses crystal-db in the other fiber.

End a transaction started with SQL text in the same block. If it is still open,
Grant closes the connection and raises `LeftOpenError`. The same goes for a
`BEGIN` sent by itself with `Model.exec`: put it inside `with_connection`, or use
`Model.transaction`. On SQLite an in-memory database ends with its connection.
Grant relies on the server's autocommit mode, so leave it on. If the database cannot
confirm that a session is idle, Grant discards it. A rollback callback can use
the connection during cleanup. If it leaves another transaction open, Grant
closes the connection before running that transaction's rollback callbacks.

Inside another block that holds a connection, a transaction or a lock, leave this one with `next`, not
`break` or `return`; see [Nested Transactions](LOCKING_AND_TRANSACTIONS.md#nested-transactions).
