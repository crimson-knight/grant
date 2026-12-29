# Locking and Transactions Guide

Grant provides comprehensive support for database transactions and both optimistic and pessimistic locking strategies, ensuring data integrity in concurrent environments.

## Table of Contents

- [Transactions](#transactions)
  - [Basic Transactions](#basic-transactions)
  - [Nested Transactions](#nested-transactions)
  - [Rescuing a Failed Statement](#rescuing-a-failed-statement)
  - [Isolation Levels](#isolation-levels)
  - [Read-Only Transactions](#read-only-transactions)
- [Pessimistic Locking](#pessimistic-locking)
  - [Lock Modes](#lock-modes)
  - [Block-Based Locking](#block-based-locking)
- [Optimistic Locking](#optimistic-locking)
  - [Setup](#setup)
  - [Handling Conflicts](#handling-conflicts)
  - [Automatic Retries](#automatic-retries)
- [Database Support](#database-support)

## Transactions

### Basic Transactions

Wrap multiple database operations in a transaction to ensure they all succeed or all fail together:

```crystal
User.transaction do
  user = User.create!(name: "Alice", email: "alice@example.com")
  Profile.create!(user_id: user.id, bio: "Software developer")
  # Both records are created, or neither if an error occurs
end
```

Transactions automatically roll back on any exception:

```crystal
User.transaction do
  user.save!
  account.save!
  raise "Something went wrong!"  # Transaction rolls back
end
```

Leaving the block early with `next`, `return` or `break` is a normal end: the transaction commits,
and then its `after_commit` callbacks run. This is what crystal-db's own `transaction` does, and Active
Record since 7.1. To leave early and undo the work, raise `Grant::Transaction::Rollback.new`.

```crystal
def register(email : String) : User?
  User.transaction do
    user = User.create!(email: email)
    return user if user.invited?  # Commits the new user
    Profile.create!(user_id: user.id)
    user
  end
end
```

With `return` or `break` the commit happens at that line. When it fails, the caller gets the error and
nothing is stored, but a `rescue` or `ensure` around that line in the block runs after the failed commit,
outside the transaction: a save there is stored on its own.

### Nested Transactions

A plain nested block joins the transaction that is already open. `Grant::Transaction::Rollback` ends
the inner block and undoes nothing; any other exception rolls back everything once it leaves the outer
block:

```crystal
User.transaction do
  user.save!
  
  # Joins the outer transaction
  User.transaction do
    audit_log.save!
    raise Grant::Transaction::Rollback.new  # Ends this block; audit_log stays saved
  end
  
  # user and audit_log are both committed
end
```

To undo only the inner work, use `requires_new`. It opens a savepoint:

```crystal
User.transaction do
  outer_record.save!
  
  User.transaction(requires_new: true) do
    inner_record.save!
    raise Grant::Transaction::Rollback.new  # Undoes inner_record only
  end
  
  # outer_record is committed. An exception here would undo both records.
end
```

For work that stays saved when the outer transaction rolls back, use `independent: true`. It opens a
separate transaction on a connection of its own. On a pinned connection or in a schema tenant block it
is a savepoint instead.

SQLite allows one writer at a time, so there the independent block can write only before the outer block
has written; after that its write fails with a busy or locked error.

`transaction` on the raw connection that `with_connection` yields is a Grant transaction as well. Saves in
it join it, and `after_commit` waits for its end. Inside an open transaction it is a savepoint, so
`DB::Rollback` undoes only this block:

```crystal
User.transaction do
  User.create!(name: "Ada") # stored

  User.with_connection do |raw|
    raw.transaction do
      raw.exec("INSERT INTO audits (note) VALUES ('second user')")
      User.create!(name: "Grace")
      raise DB::Rollback.new # Undoes the audit row and Grace
    end
  end
end
```

A block that holds a transaction, a savepoint, a connection or an advisory lock can stand inside another
such block, also with a loop or a yielding method in between. Leave the inner one with `next`. This goes for
`transaction`, `with_lock`, `savepoint`, `with_connection`, `with_advisory_lock`, `SchemaTenant.with` and
`disable_referential_integrity`:

```crystal
User.transaction do
  users.each do |user|
    User.transaction(independent: true) do
      next if user.visited?  # Ends this transaction, then takes the next user
      user.update!(visited: true)
    end
  end
end
```

This is a fault in Crystal 1.22.3: after `break` or `return` the inner block can stay open. Later saves on
that fiber are then lost, or the connection or the advisory lock stays taken.
An inner `disable_referential_integrity` block can then skip its switch back; one around it on the same
connection switches the checks on at its own end.

### Rescuing a Failed Statement

On PostgreSQL a failed statement ends the whole transaction, even when your code rescues its error: the
server then accepts only a rollback. Grant rolls back at the end of the block (or at `commit` of a manual
transaction), runs the `after_rollback` callbacks and raises `Grant::Transaction::AbortedError`.

MySQL and SQLite undo only the failed statement and commit the rest, with these exceptions:

- **A deadlock on MySQL** rolls back the whole transaction, savepoints included. See
  [Deadlocks](#deadlocks).
- **`INSERT OR ROLLBACK` on SQLite** also ends the whole transaction, and the end of the block then raises
  `Grant::StatementInvalid`.

After `return` or `break`, `AbortedError` is raised at that line, like the error of any
[failed commit](#basic-transactions): a `rescue` or `ensure` around that line in the block runs outside the
transaction, and the caller gets the error also when that `rescue` takes it. `Grant::Transaction::Rollback`
raised in the block before its end undoes the work quietly, as always.

Run a statement that may fail in a savepoint, and rescue its error outside that block. Apart from those
exceptions, this works the same on every database:

```crystal
User.transaction do
  User.create!(name: "Ada")

  begin
    User.transaction(requires_new: true) do
      User.connection.execute("INSERT INTO users (name) VALUES ('Ada')")
    end
  rescue Grant::RecordNotUnique
    # Only the INSERT is undone
  end
end # Commits the first Ada
```

`save`, `create` and `create!` open such a savepoint themselves, so their errors can be rescued directly.
`destroy` opens none: when the database refuses its statement, `destroy` returns `false` and the transaction
around it ends as described above. `destroy!` in a `requires_new` block undoes only itself.

Outside a transaction, `destroy` on a model with a `dependent: :destroy` association opens one of its own.
When a callback of that record rescues a failed statement, `destroy` itself raises `AbortedError` on
PostgreSQL and the record stays stored. On MySQL the same happens when the callback rescues a deadlock.

When a `requires_new` block rescues the error inside itself, its savepoint cannot be released on PostgreSQL:
the block undoes its own work and raises `Grant::StatementInvalid`. Rescue that outside the block and the
outer transaction goes on.

### Deadlocks

When two transactions wait for each other's rows, the database ends one of them with `Grant::Deadlocked`. Let
that error leave the outermost transaction block, then run the whole block again:

```crystal
def self.transfer(from_id : Int64, to_id : Int64, amount : Int64) : Nil
  3.times do |attempt|
    begin
      Account.transaction do
        from = Account.find!(from_id)
        from.lock!
        from.update!(balance: from.balance - amount)

        to = Account.find!(to_id)
        to.lock!
        to.update!(balance: to.balance + amount)
      end
      return
    rescue error : Grant::Deadlocked
      raise error if attempt == 2
    end
  end
end
```

On MySQL a deadlock rolls back the whole transaction, savepoints included, so a `requires_new` block does not
save the earlier work. When your code rescues the error inside the outermost block all the same:

- every further statement of that transaction, a query as well, raises `Grant::StatementInvalid` and is not
  sent. Other connections, other databases and `independent: true` transactions go on working;
- the end of the block, `return`, `break` and `commit` of a manual transaction raise
  `Grant::Transaction::AbortedError` and run the `after_rollback` callbacks. The deadlock is the `cause` of
  both errors. `Grant::Transaction::Rollback` still ends the block quietly.

A `requires_new` block, `save`, `save!`, `create!`, `update`, `update!`, `destroy` and `destroy!` inside a
transaction all raise `Grant::Deadlocked` when the deadlock ended it. Outside a transaction they undo only
their own work, so `save` and `destroy` return `false` for a deadlock as for any failed statement.

A lock wait timeout (error 1205, `Grant::LockWaitTimeout`) on MySQL ends the transaction in the same way only
when the server rolled it back, which it does with `innodb_rollback_on_timeout=ON`. By default it undoes the
one statement and the transaction goes on. Error 1206 (InnoDB's lock table is full, `Grant::StatementInvalid`)
rolls the transaction back. After these two errors, and only after them, Grant asks the server whether the
transaction is still open.

### Isolation Levels

Control transaction isolation to prevent various concurrency issues:

```crystal
# Specify isolation level
User.transaction(isolation: :serializable) do
  # Highest isolation - prevents all phenomena
  critical_operation
end

# Available isolation levels:
# - :read_uncommitted - Lowest isolation, highest performance
# - :read_committed - Default for most databases
# - :repeatable_read - Prevents non-repeatable reads
# - :serializable - Highest isolation, prevents all anomalies
```

### Read-Only Transactions

Optimize read-heavy operations:

```crystal
User.transaction(readonly: true) do
  # Only SELECT queries allowed
  users = User.all
  analytics = calculate_statistics(users)
end
```

## Pessimistic Locking

Pessimistic locking prevents other transactions from accessing locked records.

### Lock Modes

Grant provides type-safe lock modes instead of raw SQL strings:

```crystal
# Basic exclusive lock (FOR UPDATE)
user = User.where(id: 1).lock.first!

# Shared lock (FOR SHARE)
user = User.where(id: 1).lock(Grant::Locking::LockMode::Share).first!

# Non-waiting lock (fails immediately if locked)
user = User.where(id: 1).lock(Grant::Locking::LockMode::UpdateNoWait).first!

# Skip locked rows
users = User.where(active: true).lock(Grant::Locking::LockMode::UpdateSkipLocked).to_a
```

Available lock modes:
- `Update` - Exclusive lock (FOR UPDATE)
- `Share` - Shared lock (FOR SHARE)
- `UpdateNoWait` - Exclusive lock, fail if locked
- `UpdateSkipLocked` - Exclusive lock, skip locked rows
- `ShareNoWait` - Shared lock, fail if locked
- `ShareSkipLocked` - Shared lock, skip locked rows

### Custom lock clauses and `unlock`

For a vendor clause the enum has no name for, build a `Grant::Locking.clause`. It
compiles only for a string literal or a constant, so request data can never reach
the SQL. SQLite drops the clause, like every other row lock.

```crystal
NO_KEY_UPDATE = Grant::Locking.clause("FOR NO KEY UPDATE")

User.where(id: 1).lock(NO_KEY_UPDATE).first!
User.lock.unlock          # or lock(false): clears a lock a scope added
```

### Waiting and not waiting

`UpdateNoWait` raises `Grant::LockWaitTimeout` (also named
`Grant::Locking::LockWaitTimeoutError`) when another transaction holds the row. On PostgreSQL that is a
[failed statement](#rescuing-a-failed-statement): rescue it outside the transaction or outside a
`requires_new` block.
`UpdateSkipLocked` returns only the rows nobody holds. Row locks are only useful
inside a transaction: `lock!` and `reload_with_lock` raise
`Grant::Locking::TransactionRequiredError` on adapters with real row locks when
none is open.

### Unsaved changes

`lock!`, `reload_with_lock` and `with_lock` reload the row, which would throw away
unsaved changes, so they raise `Grant::UnsavedChangesLockError` for a changed
record. Pass `force: true` to discard the changes on purpose.

Attributes submitted for a `belongs_to` parent (`publisher_attributes=`) are no change of
the record itself: they are discarded without an error, as with `reload`.

### Block-Based Locking

Automatically handle transactions and locking:

```crystal
# Lock by ID
User.with_lock(user_id) do |user|
  user.balance -= 100
  user.save!
end

# Lock first matching record
User.where(email: "alice@example.com").with_lock do |user|
  user.last_login = Time.local
  user.save!
end

# Instance method
user.with_lock do |locked_user|
  locked_user.process_payment(amount)
end
```

`with_lock` returns the block's value, `nil` included, and takes the transaction
options `requires_new:` (a savepoint inside an open transaction) and
`isolation:` (outermost transaction only). A block that raises
`Grant::Transaction::Rollback` undoes its work and raises `Rollback` again, since
there is no value to return. Leaving the block with `next`, `return` or `break` commits, as in
`transaction`.

## Optimistic Locking

Optimistic locking uses a version column to detect concurrent modifications.

### Setup

Include the `Grant::Locking::Optimistic` module in your model:

```crystal
class Product < Grant::Base
  include Grant::Locking::Optimistic
  
  column id : Int64, primary: true
  column name : String
  column price : Float64
  # lock_version column is automatically added
end
```

This adds a `lock_version` column that increments with each update.

### A different column, and turning it off

Name the column with `locking_column` before the include; it declares an `Int32`
column that defaults to 0:

```crystal
class Account < Grant::Base
  locking_column :revision
  include Grant::Locking::Optimistic
end

Account.locking_enabled?          # => true
Account.lock_optimistically = false # stop checking and bumping
```

The version is checked and bumped on `save`, `touch` and `destroy` (one guarded
`UPDATE`/`DELETE`, no read first). `update_columns` and `update_all` skip it, as in
ActiveRecord. `delete` (no callbacks) does not check the version.

### Handling Conflicts

When a conflict is detected, a `StaleObjectError` is raised:

```crystal
# Two users load the same product
user1_product = Product.find!(1)
user2_product = Product.find!(1)

# User 1 updates successfully
user1_product.price = 99.99
user1_product.save!

# User 2's update fails
user2_product.price = 89.99
begin
  user2_product.save!
rescue ex : Grant::Locking::Optimistic::StaleObjectError
  # Handle the conflict
  puts "Another user modified this record. Please reload and try again."
  user2_product.reload # refreshes user2_product in place and discards its unsaved changes
  # Retry the operation
end
```

`reload` is available in application code. It refreshes the same record object,
clears its unsaved and previous dirty state, and raises
`Grant::Querying::NotFound` if the row is no longer visible in the model's
current scope.

### Automatic Retries

Use `with_optimistic_retry` for automatic conflict resolution:

```crystal
product.with_optimistic_retry(max_retries: 3) do
  product.stock -= quantity
  product.save!
end
```

Configure default retry behavior:

```crystal
Product.lock_conflict_max_retries = 5

# Now all products will retry up to 5 times by default
product.with_optimistic_retry do
  # Complex update logic
end
```

## Database Support

### PostgreSQL
- Full support for all lock modes
- All isolation levels supported
- Savepoints for nested transactions

### MySQL
- Supports basic lock modes (Update, Share, UpdateNoWait, UpdateSkipLocked)
- All isolation levels supported
- Savepoints supported

### SQLite
- No row-level locking (uses database-level locking)
- Limited transaction control
- Savepoints supported

Check adapter capabilities:

```crystal
if User.adapter.supports_lock_mode?(Grant::Locking::LockMode::UpdateSkipLocked)
  # Use skip locked feature
end

if User.adapter.supports_isolation_level?(Grant::Transaction::IsolationLevel::Serializable)
  # Use serializable isolation
end

if User.adapter.supports_savepoints?
  # Use nested transactions
end
```

## Best Practices

1. **Choose the Right Strategy**
   - Use optimistic locking for low-contention scenarios
   - Use pessimistic locking for high-contention or critical sections
   
2. **Keep Transactions Short**
   - Minimize the time locks are held
   - Do computation outside transactions when possible
   
3. **Handle Errors Gracefully**
   - Always handle `StaleObjectError` for optimistic locking
   - Handle deadlocks and timeouts for pessimistic locking
   
4. **Test Concurrent Scenarios**
   - Write tests that simulate concurrent access
   - Use fibers or threads to test race conditions

## Migration Support

Add optimistic locking to existing tables:

```crystal
class AddOptimisticLocking < Grant::Migration
  def up
    add_column :products, :lock_version, :integer, default: 0, null: false
    add_index :products, :lock_version
  end
  
  def down
    remove_column :products, :lock_version
  end
end
```
