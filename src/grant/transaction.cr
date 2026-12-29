require "./strict_annotations"

module Grant
  # Raised when `isolation:` is passed to a transaction that would join or
  # nest inside an already-open transaction on the same connection. The
  # isolation level can only be chosen when the real transaction begins; use
  # `independent: true` to open a separate transaction with its own level.
  class TransactionIsolationError < Grant::ErrorBase
    def initialize(message : String = "Cannot set the isolation level of a nested transaction; it is fixed by the outermost transaction")
      super(message)
    end
  end
end

module Grant::Transaction
  # Raise this inside a `transaction` block to roll the transaction back without
  # propagating an error past the block. The block returns normally and any
  # `after_rollback` callbacks fire.
  #
  # ```
  # User.transaction do
  #   user.save!
  #   raise Grant::Transaction::Rollback.new # undoes the save, no error escapes
  # end
  # ```
  class Rollback < Exception; end

  # Preserves an IOError escaping a transaction block so the adapter's pool
  # wrapper does not mistake it for a broken connection during cleanup.
  class PreservedIOError < Grant::ErrorBase
    getter original : IO::Error

    def initialize(@original : IO::Error)
      super(@original.message || "I/O error in transaction block")
    end
  end

  # Raised when the database aborts a transaction due to a serialization /
  # concurrency conflict (e.g. a `Serializable` isolation failure or a
  # `could not serialize` error). Retrying the transaction is the usual remedy.
  alias SerializationError = Grant::SerializationFailure

  # Raised when a write is attempted inside a `readonly: true` transaction (or
  # when the database reports a "read-only transaction" error).
  class ReadOnlyError < Grant::ErrorBase
    def initialize(message : String = "Cannot modify data in read-only transaction")
      super(message)
    end
  end

  # SQL transaction isolation levels, ordered weakest to strongest. Pass one to
  # `transaction(isolation: ...)` to control how concurrent transactions see one
  # another's changes. Not every adapter honours every level (SQLite maps these
  # onto `BEGIN` / `BEGIN IMMEDIATE` / `BEGIN EXCLUSIVE`).
  #
  # ```
  # User.transaction(isolation: Grant::Transaction::IsolationLevel::Serializable) do
  #   # strongest isolation; may raise SerializationError on conflict
  # end
  # ```
  enum IsolationLevel
    ReadUncommitted
    ReadCommitted
    RepeatableRead
    Serializable

    # Returns the SQL keyword phrase for this level, e.g. `"READ COMMITTED"`.
    # Used when building the adapter-specific `BEGIN` /
    # `SET TRANSACTION ISOLATION LEVEL` statement.
    #
    # ```
    # Grant::Transaction::IsolationLevel::RepeatableRead.to_sql # => "REPEATABLE READ"
    # ```
    @[TypeOnce]
    def to_sql : String
      case self
      when ReadUncommitted then "READ UNCOMMITTED"
      when ReadCommitted   then "READ COMMITTED"
      when RepeatableRead  then "REPEATABLE READ"
      when Serializable    then "SERIALIZABLE"
      else
        raise "Unknown isolation level: #{self}"
      end
    end
  end

  # Raised by the manual transaction API when no transaction is open on the
  # connection, or when a handle is used after it was already committed or
  # rolled back.
  class NotOpenError < Grant::ErrorBase
    def initialize(message = "No open transaction")
      super(message)
    end
  end

  # Raised when the block that lent a connection (`with_connection`, or
  # `Grant::SchemaTenant.with`) ends while a transaction that `begin_transaction`
  # opened on it is still open. The transaction was rolled back, with its
  # savepoints. When the block raises an error of its own, that error reaches the
  # caller and the rollback is logged.
  #
  # ```
  # User.with_connection do |raw|
  #   raw.begin_transaction
  #   User.create!(name: "Ada")
  # end # raises LeftOpenError, and Ada is not stored
  # ```
  class LeftOpenError < Grant::ErrorBase
    def initialize(message : String = "A transaction opened with begin_transaction was still open when the block that lent its connection ended, so it was rolled back. End it with commit or rollback before the block ends.", cause : ::Exception? = nil)
      super(message, cause)
    end
  end

  # Raised in place of COMMIT when the database has already given up the
  # transaction. PostgreSQL does that when a statement in it fails, also when the
  # app rescues the error or `destroy` returns `false` for it: it answers COMMIT
  # with a rollback. MySQL does it at a deadlock, when its lock table is full
  # (error 1206), and at a lock wait timeout (error 1205) when it runs with
  # `innodb_rollback_on_timeout=ON`; the error is then the `cause`. The work is
  # undone and the `after_rollback` callbacks run, as after any rollback.
  #
  # After a deadlock, let the error leave the outermost block and run the whole
  # block again. Put any other statement that may fail in a savepoint, and rescue
  # outside it:
  #
  # ```
  # User.transaction do
  #   User.create!(name: "Ada")
  #   begin
  #     User.transaction(requires_new: true) { User.connection.execute(sql) }
  #   rescue Grant::RecordNotUnique
  #   end
  # end # commits Ada
  # ```
  class AbortedError < Grant::ErrorBase
    def initialize(message : String = "The transaction was rolled back: a statement in it failed, its error was rescued (`destroy` rescues its own and returns false), and the database accepts no commit after that. Run a statement that may fail in `transaction(requires_new: true)` and rescue its error outside that block.", cause : ::Exception? = nil)
      super(message, cause)
    end

    # The error for a transaction that the server rolled back at *error*, with
    # its savepoints.
    #
    # :nodoc:
    def self.ended_by(error : ::Exception) : self
      new("The transaction was rolled back: the server ended it at an error that was rescued inside its block (#{error.message}). Let that error leave the outermost transaction block, then run the whole block again.", cause: error)
    end
  end

  # Raised by `Handle#commit` and `Handle#rollback` while a
  # `Grant::SchemaTenant.with` block uses the connection that the transaction gives
  # back to the pool at its end. Nothing was sent, and the transaction is still
  # open: end it after the block.
  class TenantBlockOpenError < Grant::ErrorBase
    def initialize(schema : String)
      super("The transaction was not ended: the tenant block of #{schema.inspect} still uses its connection. End the transaction after the block, or begin it inside the block.")
    end
  end

  # Raised when a savepoint name is not a safe SQL identifier.
  class InvalidSavepointNameError < Grant::ErrorBase
  end

  # Bundle of options for a `transaction`. Construct one directly to reuse the
  # same settings across several `transaction(options)` calls, or pass the
  # individual keyword arguments to `transaction(isolation:, readonly:,
  # requires_new:, joinable:, independent:)` and let it build the `Options`.
  #
  # - *isolation* — an `IsolationLevel`, or `nil` for the database default. It
  #   can only be set on the outermost transaction (or an `independent` one);
  #   a nested transaction that sets it raises `Grant::TransactionIsolationError`.
  # - *readonly* — open a read-only transaction (writes raise `ReadOnlyError`).
  # - *requires_new* — when already inside a transaction, open a SAVEPOINT
  #   instead of joining the enclosing transaction. Work inside it is undone by
  #   a `Rollback` (or exception) without undoing the enclosing transaction, and
  #   is also undone if the enclosing transaction rolls back (ActiveRecord parity).
  # - *joinable* — when `false`, a plain nested `transaction` block inside this
  #   one opens a savepoint instead of joining it.
  # - *independent* — Grant-only: open a second, separately committing
  #   transaction on its own pooled connection. It holds two pool connections
  #   for its duration and cannot see the enclosing transaction's uncommitted
  #   rows (it can deadlock against them), so use it sparingly.
  #
  # ```
  # opts = Grant::Transaction::Options.new(readonly: true)
  # User.transaction(opts) { User.find!(1) }
  # ```
  # - *lazy_begin* — hold off sending `BEGIN` until the first statement runs in
  #   the transaction, and send nothing at all when none does (ActiveRecord's
  #   lazy transactions). `save` uses it, so saving a record with nothing to
  #   write costs no round trip.
  record Options,
    isolation : IsolationLevel? = nil,
    readonly : Bool = false,
    requires_new : Bool = false,
    joinable : Bool = true,
    independent : Bool = false,
    lazy_begin : Bool = false

  # Internal per-transaction bookkeeping: the dedicated `DB::Connection`, the
  # `Options` it was opened with, the owning adapter, the savepoint counter, and
  # the queue of deferred commit/rollback callbacks. Pushed onto a fiber-local
  # stack while a real transaction is open; use `current_transaction` (a
  # `Handle`) rather than constructing it yourself.
  class TransactionState
    getter options : Options
    getter adapter : Grant::Adapter::Base
    getter savepoint_counter : Int32 = 0

    # When the transaction began, for the duration of `Events::Transaction`.
    getter started_at : Time::Instant = Time.instant

    # after_commit/after_rollback closure pairs enqueued by saves/destroys
    # that ran inside THIS transaction (including inside its savepoints).
    # They fire when this transaction's real COMMIT or ROLLBACK executes.
    # Scoping the list per-state (rather than per-fiber) keeps an
    # independent inner transaction from draining callbacks that belong to
    # the transaction enclosing it.
    getter pending_callbacks = [] of NamedTuple(on_commit: Proc(Nil), on_rollback: Proc(Nil))

    # Blocks registered with `after_all_transactions_commit`. They run after the
    # outermost transaction commits and are dropped on rollback.
    getter after_all_commit_callbacks = [] of Proc(Nil)

    # Model snapshots taken before each write in this transaction. Keeping
    # every snapshot lets a savepoint restore only the writes made inside it.
    getter list_of_record_rollback_actions = [] of Proc(Nil)

    # Whether a plain nested `transaction` block joins the innermost level.
    property? joinable : Bool = true

    # False once the real COMMIT or ROLLBACK ran.
    getter? open : Bool = true

    # True when opened through the manual `begin_transaction` API.
    property? manual : Bool = false

    # True when crystal-db's `begin_transaction` or `transaction` opened it.
    # :nodoc:
    property? begun_by_driver : Bool = false

    # Manually opened savepoint handles, innermost last.
    getter manual_savepoints = [] of Handle

    # True when this state owns a pooled connection that must be released.
    property? owns_connection : Bool = false

    # True while a deferred `BEGIN` (see `Options#lazy_begin`) has not been
    # sent: the transaction exists on the stack but the database knows nothing
    # of it yet.
    getter? begin_pending : Bool = false

    # True when sending the deferred `BEGIN` failed, so the failure belongs to
    # the transaction rather than to the statement that asked for it.
    property? begin_failed : Bool = false

    def initialize(@connection : DB::Connection, @options : Options, @adapter : Grant::Adapter::Base)
      @joinable = @options.joinable
    end

    # The transaction's connection. Asking for it means a statement is about to
    # run on it, so a deferred `BEGIN` is sent first.
    @[TypeOnce]
    def connection : DB::Connection
      Grant::Transaction.send_deferred_begin(self) if @begin_pending
      @connection
    end

    # The connection without triggering a deferred `BEGIN`.
    #
    # :nodoc:
    @[TypeOnce]
    def raw_connection : DB::Connection
      @connection
    end

    # The error at which the server rolled back this whole transaction, with its
    # savepoints, or `nil`.
    #
    # :nodoc:
    @[TypeOnce]
    def ended_by : ::Exception?
      @connection.grant_transaction_ended_by
    end

    # :nodoc:
    @[TypeOnce]
    def defer_begin! : Nil
      @begin_pending = true
    end

    # :nodoc:
    @[TypeOnce]
    def begin_pending=(value : Bool) : Bool
      @begin_pending = value
    end

    @[TypeOnce]
    def close : Nil
      @open = false
    end

    @[TypeOnce]
    def handle : Handle
      @handle ||= Handle.new(self)
    end

    @handle : Handle?

    # Returns a fresh savepoint name for the next nested transaction, bumping
    # the per-transaction counter. Unique for the life of this transaction.
    @[TypeOnce]
    def next_savepoint_name : String
      @savepoint_counter += 1
      "sp_#{@savepoint_counter}"
    end
  end

  # :nodoc:
  # The name of a manually opened savepoint and the sizes of the transaction's
  # queues when it was opened, so rolling back to it can undo only its work.
  record SavepointMarker,
    name : String,
    marks : NamedTuple(callbacks: Int32, records: Int32, after_all: Int32, handles: UInt32),
    started_at : Time::Instant = Time.instant

  # Public view of a transaction: what `Model.current_transaction` returns and
  # what `Connection#begin_transaction` hands back. When no transaction is open
  # it is a null handle: `open?` is `false` and `after_commit` runs its block
  # immediately (Rails 7.2 `NullTransaction`).
  #
  # ```
  # User.transaction do
  #   User.current_transaction.after_commit { Mailer.deliver_welcome }
  #   User.create!(email: "a@example.com")
  # end # the mail is sent here, only if the transaction committed
  # ```
  class Handle
    getter state : TransactionState?
    @savepoint : SavepointMarker?
    @settled : Bool = false

    # Undoes what the start of a savepoint changed for this fiber.
    #
    # :nodoc:
    property leave_level : Proc(Nil)? = nil

    # :nodoc:
    def initialize(@state : TransactionState?)
    end

    # :nodoc:
    def initialize(@state : TransactionState, @savepoint : SavepointMarker)
    end

    # Whether the transaction (or manual savepoint) is still open.
    @[TypeOnce]
    def open? : Bool
      state = @state
      return false unless state
      state.open? && !@settled
    end

    @[TypeOnce]
    def closed? : Bool
      !open?
    end

    # The isolation level the outermost transaction was opened with, if any.
    @[TypeOnce]
    def isolation : IsolationLevel?
      @state.try(&.options.isolation)
    end

    @[TypeOnce]
    def readonly? : Bool
      state = @state
      state ? state.options.readonly : false
    end

    # Registers *block* to run when this transaction commits durably. If the
    # transaction is not open, the block runs immediately. Work registered
    # inside a savepoint that is rolled back is dropped.
    @[TypeOnce]
    def after_commit(&block : -> Nil) : Nil
      state = @state
      if state && open?
        state.pending_callbacks << {on_commit: block, on_rollback: Proc(Nil).new { }}
      else
        block.call
      end
    end

    # Registers *block* to run if this transaction rolls back. A no-op when the
    # transaction is not open.
    @[TypeOnce]
    def after_rollback(&block : -> Nil) : Nil
      state = @state
      if state && open?
        state.pending_callbacks << {on_commit: Proc(Nil).new { }, on_rollback: block}
      end
    end

    # Commits a transaction opened with `Connection#begin_transaction`
    # (releases the savepoint for a nested manual handle). When the database
    # refuses to release a savepoint, the handle stays open for `#rollback`.
    @[TypeOnce]
    def commit : Nil
      Grant::Transaction.commit_manual(self)
    end

    # Rolls back a transaction opened with `Connection#begin_transaction`
    # (rolls back to the savepoint for a nested manual handle). The handle has
    # ended afterward, also when the database refuses.
    @[TypeOnce]
    def rollback : Nil
      Grant::Transaction.rollback_manual(self)
    end

    # :nodoc:
    @[TypeOnce]
    def savepoint? : SavepointMarker?
      @savepoint
    end

    # :nodoc:
    @[TypeOnce]
    def settle : Nil
      @settled = true
    end
  end

  # The transaction stack of each fiber lives in a slot on that fiber
  # (`Fiber#grant_transaction_stack`). All model classes share it, so that
  # cross-model transactions (e.g. User.transaction { post.save! }) work
  # correctly. ClassMethods delegates to these module-level helpers so that
  # the Crystal class-variable scoping rule (@@var in an extended module is
  # per-including-class, not per-module) does not create per-model isolated
  # stacks.
  #
  # Only the fiber itself reads or writes its slot, so no lock is taken, also
  # with fibers on several threads (`-Dpreview_mt`). A fiber spawned inside a
  # transaction starts with no stack.
  @[TypeOnce]
  private def self.stack_for_current_fiber? : Array(TransactionState)?
    Fiber.current.grant_transaction_stack
  end

  # Returns the transaction stack for the current fiber, lazily creating it.
  @[TypeOnce]
  def self.fiber_stack : Array(TransactionState)
    fiber = Fiber.current
    fiber.grant_transaction_stack ||= [] of TransactionState
  end

  # Removes the current fiber's stack (called after the outermost transaction exits).
  @[TypeOnce]
  def self.clear_fiber_stack : Nil
    Fiber.current.grant_transaction_stack = nil
  end

  # Returns true when the current fiber has at least one explicit transaction open.
  # Used by CommitCallbacks to decide whether to defer or fire immediately.
  @[TypeOnce]
  def self.in_explicit_transaction? : Bool
    stack = stack_for_current_fiber?
    !stack.nil? && !stack.empty?
  end

  # Returns the innermost open state for the current fiber, or `nil`.
  @[TypeOnce]
  def self.current_state? : TransactionState?
    stack_for_current_fiber?.try(&.last?)
  end

  # Returns the innermost open state on *adapter* for the current fiber, or
  # `nil`. A transaction on another database may be nested inside it, so this
  # searches the whole stack rather than only its top.
  @[TypeOnce]
  def self.current_state_for?(adapter : Grant::Adapter::Base) : TransactionState?
    stack = stack_for_current_fiber?
    return unless stack
    stack.reverse_each do |state|
      return state if state.adapter.same?(adapter)
    end
    nil
  end

  # Returns the handle that a ROLLBACK on *adapter* would take back first: the
  # last savepoint opened with `begin_transaction`, otherwise the innermost open
  # transaction, or `nil` without one.
  # :nodoc:
  @[TypeOnce]
  def self.innermost_handle_for?(adapter : Grant::Adapter::Base) : Handle?
    state = current_state_for?(adapter)
    return unless state
    state.manual_savepoints.last? || state.handle
  end

  # Returns the `Handle` of the innermost open transaction, or a null handle.
  @[TypeOnce]
  def self.current_handle : Handle
    if state = current_state?
      state.handle
    else
      Handle.new(nil)
    end
  end

  # Enqueues a commit/rollback callback pair on the innermost open transaction
  # for the current fiber.  The pair fires when THAT transaction's real COMMIT
  # or ROLLBACK executes.  Savepoints do not push a TransactionState, so saves
  # inside a savepoint enqueue onto the enclosing real transaction; an
  # independent transaction has its own state, so its callbacks fire at its
  # own (independently durable) commit without touching the enclosing
  # transaction's queue.
  #
  # If no transaction is open the on_commit closure fires immediately — callers
  # normally check in_explicit_transaction? first, so this is a safety net.
  @[TypeOnce]
  def self.enqueue_pending_callback(on_commit : Proc(Nil), on_rollback : Proc(Nil)) : Nil
    if state = current_state?
      state.pending_callbacks << {on_commit: on_commit, on_rollback: on_rollback}
    else
      on_commit.call
    end
  end

  # Runs *block* after the outermost open transaction on this fiber commits, or
  # immediately when no transaction is open. Dropped if the transaction (or the
  # savepoint it was registered in) rolls back. State is fiber-local, so a block
  # registered on one fiber never runs on behalf of another fiber's commit.
  #
  # ```
  # Grant.after_all_transactions_commit { Cache.bust("orders") }
  # ```
  @[TypeOnce]
  def self.after_all_transactions_commit(&block : -> Nil) : Nil
    if state = current_state?
      state.after_all_commit_callbacks << block
    else
      block.call
    end
  end

  # Enlists a record snapshot with the innermost open transaction. The snapshot
  # is discarded on commit and called in reverse order on rollback.
  @[TypeOnce]
  def self.enlist_record_rollback_action(rollback_action : Proc(Nil)) : Nil
    if state = current_state?
      state.list_of_record_rollback_actions << rollback_action
    end
  end

  # Returns the DB::Connection that is currently enlisted in an open transaction
  # on this fiber, or nil when no transaction is active.  Used by the adapter
  # to route all DML through the transaction connection instead of checking out
  # a fresh pool connection (which would make the DML non-atomic).
  #
  # The calling adapter must be the same instance that opened the transaction:
  # in a multi-database setup (e.g. a SQLite-backed model and a PG-backed model
  # in one process), DML on a model whose adapter did not start the transaction
  # must NOT be routed onto the transaction connection — it belongs to a
  # different database entirely and gets its own pool connection instead.
  @[TypeOnce]
  def self.current_connection?(adapter : Grant::Adapter::Base) : DB::Connection?
    current_state_for?(adapter).try(&.connection)
  end

  # The database error behind *error* when the server has ended *enclosing*, the
  # transaction in which a save or destroy failed. The caller gets that error:
  # its transaction is over, which `false` would not say.
  #
  # :nodoc:
  @[TypeOnce]
  def self.error_that_ended?(enclosing : TransactionState?, error : ::Exception) : Grant::StatementInvalid?
    return unless enclosing && enclosing.ended_by

    error.is_a?(Grant::StatementInvalid) ? error : error.cause.as?(Grant::StatementInvalid)
  end

  # Runs *block* in a transaction on *adapter* (which must be the writer).
  # Returns the block's value, or `nil` when the block raised `Rollback`.
  #
  # - No transaction open on *adapter*: opens a real transaction.
  # - `independent: true`: opens a separate real transaction on its own
  #   pooled connection.
  # - `requires_new: true`, or the enclosing level is not joinable: opens a
  #   SAVEPOINT, rolled back independently and along with the outer transaction.
  # - Otherwise the block joins the enclosing transaction (a `Rollback` is
  #   swallowed without undoing anything, as in ActiveRecord).
  #
  # The methods here that yield have no `return` of their own: when such calls
  # nest, Crystal 1.22.3 runs every `ensure` around the outer call at its
  # `return`, up to those of the method that called it.
  def self.run(adapter : Grant::Adapter::Base, options : Options, & : -> T) : T? forall T
    state = current_state_for?(adapter)
    stack = fiber_stack
    if state.nil?
      run_real(adapter, options) { yield }
    elsif state.same?(stack.last?)
      run_nested(state, adapter, options) { yield }
    else
      # The open transaction on *adapter* has a transaction on another database
      # nested inside it. Make it the innermost level for the block so saves
      # enlist their callbacks and record snapshots with it, not with the
      # other database's transaction.
      stack.push(state)
      removed = false
      begin
        run_nested(state, adapter, options) { yield }
      ensure
        # Once only: when an error passes here again after `return` or `break`,
        # the last entry can be the open transaction itself.
        unless removed
          removed = true
          stack.pop if stack.last?.same?(state)
        end
      end
    end
  end

  # Non-generic, typed-once variant of `.run` for internal callers (such as
  # `Grant::Transactions#save`) that do not use non-local `return`/`break`.
  # Compiles the 12-branch transaction/savepoint state machine once instead of
  # inlining 12 copies per model.
  #
  # :nodoc:
  @[TypeOnce]
  def self.run_proc(adapter : Grant::Adapter::Base, options : Options, work : Proc(Nil)) : Nil
    run(adapter, options) { work.call }
    nil
  end

  private def self.run_nested(state : TransactionState, adapter : Grant::Adapter::Base, options : Options, & : -> T) : T? forall T
    # A schema-tenant or pinned-connection block owns one physical connection; a
    # second one would lose its session state, so an independent transaction
    # nests with a savepoint there.
    owns_connection = options.independent && (Grant::SchemaTenant.current_connection?(adapter) || adapter.pinned_connection?)
    if options.isolation && !options.independent
      raise Grant::TransactionIsolationError.new
    end

    if options.independent && !owns_connection
      run_real(adapter, options) { yield }
    elsif options.independent || options.requires_new || !state.joinable?
      run_savepoint(state, options.joinable, nil) { yield }
    else
      run_joined { yield }
    end
  end

  # A `Rollback` raised by the block ends the block only. After `return` or
  # `break` the end of the transaction around it runs while this `rescue` is
  # still active; a `Rollback` raised out there is not this block's to take. The
  # `ensure` tells them apart: it has run once already by then.
  private def self.run_joined(& : -> T) : T? forall T
    left = false
    raised_outside = false
    begin
      begin
        yield
      ensure
        raised_outside = left
        left = true
      end
    rescue ex : Rollback
      raise ex if raised_outside
      nil
    end
  end

  # A savepoint opened directly under a non-joinable level (for example the
  # `Grant::Spec` wrapper) settles its own after_commit callbacks when it is
  # released, as ActiveRecord does (`run_commit_callbacks: !joinable`). Those
  # callbacks run after the release, outside the database-error rescue, also
  # when the block was left with `return` or `break`.
  private def self.run_savepoint(state : TransactionState, joinable : Bool, name : String?, & : -> T) : T? forall T
    callbacks = [] of Proc(Nil)
    begin
      run_savepoint_body(state, joinable, name, callbacks) { yield }
    ensure
      run_due_callbacks(callbacks)
    end
  end

  private def self.run_savepoint_body(state : TransactionState, joinable : Bool, name : String?, callbacks : Array(Proc(Nil)), & : -> T) : T? forall T
    savepoint = open_savepoint(state, name)
    previous_joinable = state.joinable?
    state.joinable = joinable
    outcome = Grant::Events::TransactionOutcome::Commit
    settled = false
    settle_error = nil.as(::Exception?)
    raised = false

    begin
      yield
    rescue ex : Rollback
      # The savepoint has ended already (see `run_real_on`).
      raise ex if settled
      outcome = Grant::Events::TransactionOutcome::Rollback
      nil
    rescue ex
      outcome = Grant::Events::TransactionOutcome::Rollback
      raised = true
      raise ex
    ensure
      # Every way out passes here, and the savepoint is settled the first time
      # (see `run_real_on`).
      if settled
        raise settle_error if settle_error && !raised
      else
        settled = true
        begin
          settle_savepoint(state, savepoint, outcome, previous_joinable, callbacks)
        rescue error
          settle_error = error
          raise error
        end
      end
    end
  rescue ex : DB::Error
    handle_transaction_error(state.adapter, ex)
  end

  @[TypeOnce]
  private def self.open_savepoint(state : TransactionState, name : String?) : SavepointMarker
    savepoint = SavepointMarker.new(name || state.next_savepoint_name, savepoint_marks(state))
    execute_control(state.connection, state.adapter, "SAVEPOINT #{savepoint.name}")
    publish_transaction_start(state, savepoint.name)
    savepoint
  end

  # Releases *savepoint*, or undoes its work when *outcome* is a rollback or the
  # release fails. A failed release reaches the caller. Adds the after_commit
  # callbacks that are due now to *callbacks*.
  @[TypeOnce]
  private def self.settle_savepoint(state : TransactionState, savepoint : SavepointMarker, outcome : Grant::Events::TransactionOutcome, previous_joinable : Bool, callbacks : Array(Proc(Nil))) : Nil
    end_manual_savepoints(state, savepoint.marks[:handles])
    if outcome.commit?
      begin
        execute_control(state.connection, state.adapter, "RELEASE SAVEPOINT #{savepoint.name}")
      rescue release_error
        begin
          log_failed_rollback("RELEASE SAVEPOINT") { undo_savepoint(state, savepoint) }
        ensure
          raise release_error
        end
      end
      publish_transaction_end(state, outcome, savepoint.started_at, savepoint.name)
      callbacks.concat(take_released_savepoint_callbacks(state, savepoint.marks)) unless previous_joinable
    else
      undo_savepoint(state, savepoint)
    end
  ensure
    state.joinable = previous_joinable
  end

  @[TypeOnce]
  private def self.undo_savepoint(state : TransactionState, savepoint : SavepointMarker) : Nil
    rollback_to_savepoint(state, savepoint.name, savepoint.marks) do
      publish_transaction_end(state, Grant::Events::TransactionOutcome::Rollback, savepoint.started_at, savepoint.name)
    end
  end

  # Empties *callbacks* before it runs them, so an error raised by one of them
  # cannot run them a second time.
  @[TypeOnce]
  private def self.run_due_callbacks(callbacks : Array(Proc(Nil))) : Nil
    return if callbacks.empty?

    due = callbacks.dup
    callbacks.clear
    due.each(&.call)
  end

  # Runs the rollback that follows a failed *statement*. Its own error is logged,
  # because the caller then raises the error of *statement* in its place.
  private def self.log_failed_rollback(statement : String, & : ->) : Nil
    yield
  rescue ex
    Grant::Log.warn(exception: ex) { "Rollback after a failed #{statement} failed" }
    raise ex
  end

  # Treats the release of a savepoint under a non-joinable level as that
  # work's commit: its record snapshots are discarded and the after_commit
  # closures enqueued since *marks* are returned for the caller to run.
  @[TypeOnce]
  private def self.take_released_savepoint_callbacks(state : TransactionState, marks : NamedTuple(callbacks: Int32, records: Int32, after_all: Int32, handles: UInt32)) : Array(Proc(Nil))
    released_records = state.list_of_record_rollback_actions.size - marks[:records]
    state.list_of_record_rollback_actions.pop(released_records) if released_records > 0

    released_callbacks = state.pending_callbacks.size - marks[:callbacks]
    return [] of Proc(Nil) if released_callbacks <= 0
    state.pending_callbacks.pop(released_callbacks).map(&.[:on_commit])
  end

  @[TypeOnce]
  private def self.savepoint_marks(state : TransactionState) : NamedTuple(callbacks: Int32, records: Int32, after_all: Int32, handles: UInt32)
    {
      callbacks: state.pending_callbacks.size,
      records:   state.list_of_record_rollback_actions.size,
      after_all: state.after_all_commit_callbacks.size,
      handles:   ConnectionRule.handle_mark(state.manual_savepoints.size.to_u32),
    }
  end

  # Undoes everything after a savepoint mark. Releasing a savepoint is NOT a
  # commit (callbacks stay pending on the enclosing state), but a savepoint
  # ROLLBACK discards that work permanently, so callbacks enqueued after the
  # mark are pruned and get after_rollback (after_all blocks are dropped)
  # rather than waiting to receive after_commit at the outer commit.
  #
  # When the server has ended the transaction, this savepoint is gone: nothing is
  # sent, so the first error stays the caller's, and the callbacks wait for the
  # end of the transaction, when the connection takes statements again.
  # `after_all` blocks need no pruning then: no commit follows that would run them.
  #
  # The block completes the caller's own part, see `send_rollback`.
  private def self.rollback_to_savepoint(state : TransactionState, name : String, marks : NamedTuple(callbacks: Int32, records: Int32, after_all: Int32, handles: UInt32), & : ->) : Nil
    if state.ended_by
      restore_savepoint_records(state, marks[:records])
      yield
      return
    end

    send_rollback(state.connection, state.adapter, "ROLLBACK TO SAVEPOINT #{name}") do
      Grant::SchemaTenant.set_path_after_rollback(state.adapter, state.raw_connection)
      restore_savepoint_records(state, marks[:records])
      prune_after_all(state, marks[:after_all])
      fire_savepoint_rollback_callbacks(state, marks[:callbacks])
      yield
    end
  end

  @[TypeOnce]
  private def self.prune_after_all(state : TransactionState, mark : Int32) : Nil
    excess = state.after_all_commit_callbacks.size - mark
    state.after_all_commit_callbacks.pop(excess) if excess > 0
  end

  @[TypeOnce]
  private def self.fire_savepoint_rollback_callbacks(state : TransactionState, mark : Int32) : Nil
    excess = state.pending_callbacks.size - mark
    return if excess <= 0
    pruned = state.pending_callbacks.pop(excess)
    pruned.each(&.[:on_rollback].call)
  end

  @[TypeOnce]
  private def self.restore_savepoint_records(state : TransactionState, mark : Int32) : Nil
    number_to_restore = state.list_of_record_rollback_actions.size - mark
    return if number_to_restore <= 0

    rollback_actions = state.list_of_record_rollback_actions.pop(number_to_restore)
    rollback_actions.reverse_each(&.call)
  end

  @[TypeOnce]
  private def self.restore_transaction_records(state : TransactionState) : Nil
    state.list_of_record_rollback_actions.reverse_each(&.call)
    state.list_of_record_rollback_actions.clear
  end

  private def self.run_real(adapter : Grant::Adapter::Base, options : Options, & : -> T) : T? forall T
    callbacks = [] of Proc(Nil)
    begin
      begin
        if conn = Grant::SchemaTenant.current_connection?(adapter) || adapter.pinned_connection?
          run_real_on(conn, adapter, options, callbacks) { yield }
        else
          # Use a dedicated pool checkout outside schema tenancy. Inside a schema
          # block the same already-pinned connection must carry BEGIN through
          # COMMIT so every statement sees the active search_path.
          adapter.open_transaction_connection do |pooled|
            run_real_on(pooled, adapter, options, callbacks) { yield }
          end
        end
      rescue ex : DB::Error
        handle_transaction_error(adapter, ex)
      rescue ex : PreservedIOError
        raise ex.original
      end
    ensure
      # Callbacks run after the transaction leaves the fiber stack and its
      # connection is back in the pool, also when the block was left with
      # `return` or `break`. They stay outside the database-error rescue so
      # their exceptions are preserved.
      run_due_callbacks(callbacks)
    end
  end

  private def self.run_real_on(conn : DB::Connection, adapter : Grant::Adapter::Base, options : Options, callbacks : Array(Proc(Nil)), & : -> T) : T? forall T
    state = open_real(conn, adapter, options)
    outcome = Grant::Events::TransactionOutcome::Commit
    settled = false
    settle_error = nil.as(::Exception?)
    raised = false

    begin
      yield
    rescue ex : Rollback
      # Raised after the end, by a callback or an `ensure` further out: there is
      # nothing left to undo here, and the caller gets it as any other error.
      raise ex if settled
      outcome = Grant::Events::TransactionOutcome::Rollback
      nil
    rescue ex : IO::Error
      outcome = Grant::Events::TransactionOutcome::Rollback
      raised = true
      # An I/O error from COMMIT is a lost connection; any other is the caller's.
      raise ex if ex.same?(settle_error)
      raise PreservedIOError.new(ex)
    rescue ex
      outcome = Grant::Events::TransactionOutcome::Rollback
      raised = true
      raise ex
    ensure
      # Every way out passes here: the block's value, `next`, a `return` or
      # `break` out of the block, and an exception. Crystal runs this at the
      # `return` or `break` itself, where the block's own `rescue` and `ensure`
      # are still active: an error raised here goes to them first, and then this
      # is reached a second time. *settled* keeps the end to one time. When the
      # block's `rescue` took the error of a failed COMMIT, it is raised again,
      # so the caller learns that nothing was stored.
      if settled
        raise settle_error if settle_error && !raised
      else
        settled = true
        begin
          settle_real(state, outcome, callbacks)
        rescue error
          settle_error = error
          raise error unless raised
          Grant::Log.warn(exception: error) { "Preserving the block's own error after its rollback failed" }
        end
      end
    end
  end

  @[TypeOnce]
  private def self.open_real(conn : DB::Connection, adapter : Grant::Adapter::Base, options : Options) : TransactionState
    conn.grant_transaction_owner = Fiber.current
    begin
      execute_begin(conn, adapter, options) unless options.lazy_begin
    rescue error
      conn.grant_transaction_owner = nil
      raise error
    end
    state = TransactionState.new(conn, options, adapter)
    conn.grant_transaction_state = state
    state.defer_begin! if options.lazy_begin
    fiber_stack.push(state)
    publish_transaction_start(state, nil) unless options.lazy_begin
    state
  end

  # Ends a real transaction: COMMIT, or ROLLBACK when *outcome* is a rollback, the
  # database has given up the transaction or the COMMIT fails. The state leaves
  # the stack whatever the database answers, and a failed statement reaches the
  # caller. Adds the callbacks that are due to *callbacks*, for the caller to run.
  @[TypeOnce]
  private def self.settle_real(state : TransactionState, outcome : Grant::Events::TransactionOutcome, callbacks : Array(Proc(Nil))) : Nil
    if outcome.commit?
      begin
        # A deferred BEGIN that never went out means no statement ran: there is
        # nothing to commit.
        send_commit(state) unless state.begin_pending?
      rescue commit_error
        begin
          connection = state.raw_connection
          action = ConnectionRule.decide(ConnectionRule::Holder::Current, note_on(connection), ConnectionRule::Move::Commit) do
            state.adapter.server_transaction_state(connection)
          end
          if action.undo?
            log_failed_rollback("COMMIT") { abort_real(state, callbacks) }
          else
            begin
              if action.discard?
                discard(connection)
              else
                # Deferred key checks can end the transaction on the server.
                # PostgreSQL also undid any search_path changes inside it.
                connection.grant_leave_transaction
                Grant::SchemaTenant.set_path_after_rollback(state.adapter, connection, goes_back: state.owns_connection?)
              end
            ensure
              callbacks.concat(finalize_rollback(state))
            end
          end
        ensure
          raise commit_error
        end
      end
      callbacks.concat(finalize_commit(state))
    else
      abort_real(state, callbacks)
    end
  end

  # A database that has given up the transaction answers COMMIT with a rollback
  # and no error, or with success (MySQL), so that is asked first.
  @[TypeOnce]
  private def self.send_commit(state : TransactionState) : Nil
    if state.adapter.unread_result?(state.raw_connection)
      raise DB::Error.new("Cannot commit with an unread result")
    end
    if state.adapter.transaction_aborted?(state.raw_connection)
      error = state.ended_by
      raise error ? AbortedError.ended_by(error) : AbortedError.new
    end
    execute_control(state.raw_connection, state.adapter, "COMMIT")
    state.raw_connection.grant_leave_transaction
  end

  # Issues ROLLBACK and settles the state, also when ROLLBACK itself fails.
  @[TypeOnce]
  private def self.abort_real(state : TransactionState, callbacks : Array(Proc(Nil))) : Nil
    return if state.begin_pending?
    connection = state.raw_connection
    if state.adapter.unread_result?(connection)
      discard(connection)
      return
    end

    begin
      connection.grant_with_session_statements do
        # The path is set below, on each way on.
        send_rollback(connection, state.adapter, "ROLLBACK") { }
      end
    rescue error
      action = ConnectionRule.decide(ConnectionRule::Holder::Current, note_on(connection), ConnectionRule::Move::Rollback) do
        state.adapter.server_transaction_state(connection)
      end
      begin
        if action.discard?
          discard(connection)
        else
          Grant::SchemaTenant.set_path_after_rollback(state.adapter, connection, goes_back: state.owns_connection?)
        end
      ensure
        raise error
      end
    ensure
      connection.grant_leave_transaction
    end
    Grant::SchemaTenant.set_path_after_rollback(state.adapter, connection, goes_back: state.owns_connection?)
  ensure
    callbacks.concat(finalize_rollback(state))
  end

  @[TypeOnce]
  private def self.leave_stack(state : TransactionState) : Nil
    end_manual_savepoints(state, 0_u32)
    connection = state.raw_connection
    owner = connection.grant_transaction_owner || Fiber.current
    if stack = owner.grant_transaction_stack
      stack.delete(state)
      owner.grant_transaction_stack = nil if stack.empty?
    end
    connection.grant_transaction_state = nil
    connection.grant_transaction_owner = nil
    state.close
  end

  # *savepoint_name* is `nil` for a real transaction.
  @[TypeOnce]
  private def self.publish_transaction_start(state : TransactionState, savepoint_name : String?) : Nil
    Grant::Notifications.instrument(Grant::Events::TransactionStart) do
      Grant::Events::TransactionStart.new(state.adapter.name, state.options, savepoint_name)
    end
  end

  @[TypeOnce]
  private def self.publish_transaction_end(state : TransactionState, outcome : Grant::Events::TransactionOutcome, started_at : Time::Instant = state.started_at, savepoint_name : String? = nil) : Nil
    Grant::Notifications.instrument(Grant::Events::Transaction) do
      Grant::Events::Transaction.new(state.adapter.name, outcome, Time.instant - started_at, state.options, savepoint_name)
    end
  end

  @[TypeOnce]
  private def self.finalize_rollback(state : TransactionState) : Array(Proc(Nil))
    pending = state.begin_pending?
    leave_stack(state)
    publish_transaction_end(state, Grant::Events::TransactionOutcome::Rollback) unless pending
    restore_transaction_records(state)
    state.pending_callbacks.map(&.[:on_rollback])
  end

  # A transaction committed durably on its own connection (true even for an
  # independent transaction nested inside another), so its after_commit
  # callbacks fire now. after_all blocks wait for the outermost commit.
  @[TypeOnce]
  private def self.finalize_commit(state : TransactionState) : Array(Proc(Nil))
    pending = state.begin_pending?
    leave_stack(state)
    publish_transaction_end(state, Grant::Events::TransactionOutcome::Commit) unless pending
    state.list_of_record_rollback_actions.clear
    callbacks = state.pending_callbacks.map(&.[:on_commit])
    if parent = current_state?
      parent.after_all_commit_callbacks.concat(state.after_all_commit_callbacks)
    else
      callbacks.concat(state.after_all_commit_callbacks)
    end
    callbacks
  end

  # Writes *statement* to the transaction log and sends it. When a log backend
  # raises, the statement is not sent, and the caller gets the error.
  @[TypeOnce]
  private def self.execute_control(conn : DB::Connection, adapter : Grant::Adapter::Base, statement : String) : Nil
    Grant::Logs::Transaction.debug { statement }
    send_control(conn, adapter, statement)
  end

  # Writes *statement*, a ROLLBACK, to the transaction log and sends it, also when
  # a log backend raises: unsent, it would leave the transaction open on a
  # connection that goes back to the pool, and the next commit there would store
  # its rows. The block completes the rollback; then the caller gets the backend's
  # error.
  private def self.send_rollback(conn : DB::Connection, adapter : Grant::Adapter::Base, statement : String, & : ->) : Nil
    Grant::Logs::Transaction.debug { statement }
  ensure
    send_control(conn, adapter, statement)
    yield
  end

  # crystal-mysql's prepared-statement protocol does not implement transaction
  # control commands. Route those statements over COM_QUERY for MySQL; the
  # other adapters accept them through the normal DB execution path.
  @[TypeOnce]
  private def self.send_control(conn : DB::Connection, adapter : Grant::Adapter::Base, statement : String) : Nil
    if adapter.mysql?
      conn.unprepared.exec(statement)
    else
      conn.exec(statement)
    end
  rescue ex : ::Exception
    raise adapter.translate_exception(ex, statement)
  ensure
    # BEGIN, COMMIT, ROLLBACK and savepoints change what other connections see.
    Grant::QueryCache.invalidate!
  end

  # Sends the `BEGIN` a lazy transaction held back, the moment a statement is
  # about to run on its connection.
  #
  # :nodoc:
  @[TypeOnce]
  def self.send_deferred_begin(state : TransactionState) : Nil
    return unless state.begin_pending?

    # Cleared first: the statements below ask for the connection themselves.
    state.begin_pending = false
    begin
      execute_begin(state.raw_connection, state.adapter, state.options)
    rescue ex
      state.begin_pending = true
      state.begin_failed = true
      raise ex
    end
    publish_transaction_start(state, nil)
  end

  @[TypeOnce]
  private def self.execute_begin(conn : DB::Connection, adapter : Grant::Adapter::Base, options : Options) : Nil
    send_begin(conn, adapter, begin_statements(adapter, options))
  end

  @[TypeOnce]
  private def self.send_begin(conn : DB::Connection, adapter : Grant::Adapter::Base, statements : Array(String)) : Nil
    statements.each { |statement| execute_control(conn, adapter, statement) }
    conn.grant_enter_transaction
  end

  # The statements that open a real transaction with *options*, in the order
  # they are sent. MySQL needs `SET TRANSACTION ISOLATION LEVEL` before
  # `START TRANSACTION` (issued after, it would apply to the next transaction).
  @[TypeOnce]
  def self.begin_statements(adapter : Grant::Adapter::Base, options : Options) : Array(String)
    if adapter.mysql?
      statements = [] of String
      if isolation = options.isolation
        statements << "SET TRANSACTION ISOLATION LEVEL #{isolation.to_sql}"
      end
      statements << (options.readonly ? "START TRANSACTION READ ONLY" : "START TRANSACTION")
      statements
    elsif adapter.postgres?
      parts = ["BEGIN"]
      if isolation = options.isolation
        parts << "ISOLATION LEVEL #{isolation.to_sql}"
      end
      parts << (options.readonly ? "READ ONLY" : "READ WRITE")
      [parts.join(" ")]
    elsif adapter.sqlite?
      case options.isolation
      when nil
        ["BEGIN"]
      when .serializable?
        ["BEGIN EXCLUSIVE"]
      when .read_uncommitted?
        ["BEGIN DEFERRED"]
      else
        ["BEGIN IMMEDIATE"]
      end
    else
      ["BEGIN"]
    end
  end

  # Re-raises *ex* as the matching `Grant::ErrorBase` when *adapter*
  # recognizes it, and unchanged otherwise.
  @[TypeOnce]
  private def self.handle_transaction_error(adapter : Grant::Adapter::Base, ex : DB::Error) : NoReturn
    raise adapter.translate_exception(ex)
  end

  # Opens a transaction that stays open until `Handle#commit` / `#rollback`.
  # On an adapter with no open transaction this begins a real transaction on a
  # checked-out pool connection (held until settled); when one is already open
  # on the adapter it opens a savepoint and returns a nested handle.
  @[TypeOnce]
  def self.begin_manual(adapter : Grant::Adapter::Base, options : Options) : Handle
    if state = current_state_for?(adapter)
      raise Grant::TransactionIsolationError.new if options.isolation
      return begin_manual_savepoint(state)
    end

    statements = begin_statements(adapter, options)
    if conn = Grant::SchemaTenant.current_connection?(adapter) || adapter.pinned_connection?
      return begin_manual_real(conn, adapter, options, statements)
    end

    begin_manual_real(adapter.database.checkout, adapter, options, statements, owned: true)
  end

  # Opens a savepoint of *state* that stays open until its handle ends it.
  @[TypeOnce]
  private def self.begin_manual_savepoint(state : TransactionState) : Handle
    name = state.next_savepoint_name
    marks = savepoint_marks(state)
    execute_control(state.connection, state.adapter, "SAVEPOINT #{name}")
    publish_transaction_start(state, name)
    handle = Handle.new(state, SavepointMarker.new(name, marks))
    state.manual_savepoints << handle
    handle
  end

  # Opens a real transaction on *conn* with *statements*. When *owned*, its end
  # gives *conn* back to the pool. *by_driver* notes that crystal-db asked for it.
  @[TypeOnce]
  private def self.begin_manual_real(conn : DB::Connection, adapter : Grant::Adapter::Base, options : Options, statements : Array(String), owned : Bool = false, by_driver : Bool = false) : Handle
    conn.grant_transaction_owner = Fiber.current
    begin
      send_begin(conn, adapter, statements)
    rescue ex
      conn.grant_transaction_owner = nil
      adapter.give_back(conn, failed: true) if owned
      raise ex
    end

    state = TransactionState.new(conn, options, adapter)
    state.begun_by_driver = by_driver
    conn.grant_transaction_state = state
    state.manual = true
    state.owns_connection = owned
    fiber_stack.push(state)
    publish_transaction_start(state, nil)
    state.handle
  end

  # :nodoc:
  @[TypeOnce]
  def self.commit_manual(handle : Handle) : Nil
    state = handle.state
    raise NotOpenError.new unless state && handle.open?

    if savepoint = handle.savepoint?
      execute_control(state.connection, state.adapter, "RELEASE SAVEPOINT #{savepoint.name}")
      end_manual_savepoints(state, savepoint.marks[:handles])
      publish_transaction_end(state, Grant::Events::TransactionOutcome::Commit, savepoint.started_at, savepoint.name)
      take_released_savepoint_callbacks(state, savepoint.marks).each(&.call) unless state.joinable?
      return
    end

    raise NotOpenError.new("Transaction was not opened with begin_transaction") unless state.manual?
    settle_manual(state, Grant::Events::TransactionOutcome::Commit)
  end

  # :nodoc:
  @[TypeOnce]
  def self.rollback_manual(handle : Handle) : Nil
    state = handle.state
    raise NotOpenError.new unless state && handle.open?

    if savepoint = handle.savepoint?
      # First, so that the handle has ended whatever the database answers.
      end_manual_savepoints(state, savepoint.marks[:handles])
      rollback_to_savepoint(state, savepoint.name, savepoint.marks) do
        publish_transaction_end(state, Grant::Events::TransactionOutcome::Rollback, savepoint.started_at, savepoint.name)
      end
      return
    end

    raise NotOpenError.new("Transaction was not opened with begin_transaction") unless state.manual?
    settle_manual(state, Grant::Events::TransactionOutcome::Rollback)
  end

  # Ends the savepoint handles of *state* from position *mark* on: the database
  # ends a savepoint with the one around it. Innermost first, because each undoes
  # what its own start changed.
  @[TypeOnce]
  private def self.end_manual_savepoints(state : TransactionState, mark : UInt32) : Nil
    while state.manual_savepoints.size > mark.to_i
      handle = state.manual_savepoints.pop
      handle.settle
      handle.leave_level.try(&.call)
    end
  end

  # Settles a manual transaction, gives its connection back and runs the
  # callbacks that are due.
  @[TypeOnce]
  private def self.settle_manual(state : TransactionState, outcome : Grant::Events::TransactionOutcome) : Nil
    # The end gives the connection back, and the tenant's block goes on with it.
    step = Grant::SchemaTenant.path_step_on(state.raw_connection, state.adapter, Grant::SchemaTenant::PathMoment::BeforeAnEnd, goes_back: state.owns_connection?)
    if step.refuse? && (schema = Grant::SchemaTenant.schema_on?(state.raw_connection))
      raise TenantBlockOpenError.new(schema)
    end

    callbacks = [] of Proc(Nil)
    begin
      begin
        settle_real(state, outcome, callbacks)
      ensure
        release_manual(state)
      end
    ensure
      run_due_callbacks(callbacks)
    end
  end

  @[TypeOnce]
  private def self.release_manual(state : TransactionState) : Nil
    return unless state.owns_connection?

    state.adapter.give_back(state.raw_connection)
  end

  # Whether a handle of Grant's `begin_transaction` still has a transaction open on
  # *connection*, which the outermost tenant block is about to give back to the
  # pool. The transaction owns the connection from then on, as one that began
  # outside every block does.
  # :nodoc:
  @[TypeOnce]
  def self.keep_connection?(connection : DB::Connection) : Bool
    return false if connection.closed?
    action = ConnectionRule.decide(ConnectionRule::Holder::Current, note_on(connection), ConnectionRule::Move::EndTenant) { ServerState::Unknown }
    state = open_state_on?(connection) if action.keep?
    return false unless state

    state.owns_connection = true
    true
  end

  # Runs *block* inside a named savepoint of the open transaction on *adapter*.
  # Raises `NotOpenError` when none is open.
  def self.with_savepoint(adapter : Grant::Adapter::Base, name : String?, & : -> T) : T? forall T
    state = current_state_for?(adapter)
    raise NotOpenError.new("Savepoints require an open transaction") unless state
    if name && !Grant::TextMatching.simple_identifier?(name)
      raise InvalidSavepointNameError.new("Invalid savepoint name: #{name.inspect}")
    end
    run_savepoint(state, true, name) { yield }
  end

  module ClassMethods
    # Runs *block* inside a database transaction with default options and
    # returns the block's value (`nil` if the block raised `Rollback`). Every
    # `save`/`update`/`destroy` performed in the block is committed atomically
    # when the block returns; any uncaught exception (or
    # `Grant::Transaction::Rollback`) rolls the whole thing back. Leaving the
    # block with `next`, `return` or `break` is a normal end and commits, as in
    # crystal-db's own `transaction`.
    #
    # On PostgreSQL a block in which a statement failed cannot commit, even when
    # its error was rescued: it rolls back and raises `AbortedError`. On MySQL
    # the same goes for a deadlock; its error belongs outside the outermost
    # block, which then runs again.
    #
    # Called inside an open transaction, a plain block **joins** it (no SAVEPOINT
    # round trip); `Rollback` in a joined block is swallowed without undoing
    # anything. Use `requires_new: true` for a savepoint.
    #
    # ```
    # order = Order.transaction do
    #   Order.create!(total: 42.0)
    # end # => the created Order (Order? type)
    # ```
    def transaction(& : -> T) : T? forall T
      transaction(Transaction::Options.new) { yield }
    end

    # Runs *block* inside a transaction configured by *options* (a
    # `Transaction::Options`). Returns the block's value. The writer connection
    # is always used, whatever read role is active.
    #
    # ```
    # opts = Grant::Transaction::Options.new(readonly: true)
    # User.transaction(opts) { User.find!(1) }
    # ```
    def transaction(options : Transaction::Options, & : -> T) : T? forall T
      Grant::Transaction.run(transaction_adapter, options) { yield }
    end

    # The adapter a transaction on this model opens on. Always the writer: the
    # read/write splitter keeps every statement in an open transaction on it
    # (see `should_use_reader?`). `Grant::Sharding::Model` overrides it to use
    # the active shard's connection.
    #
    # :nodoc:
    @[TypeOnce]
    def transaction_adapter : Grant::Adapter::Base
      resolve_adapter_for_role(Grant.settings.writing_role)
    end

    # Runs *block* inside a transaction, building the options from the given
    # keyword arguments. Returns the block's value.
    #
    # - *isolation* — an `IsolationLevel` (only for the outermost or an
    #   independent transaction; nested use raises `TransactionIsolationError`).
    # - *readonly* — open a read-only transaction; writes raise `ReadOnlyError`.
    # - *requires_new* — open a SAVEPOINT when already inside a transaction.
    # - *joinable* — `false` makes plain nested blocks open savepoints.
    # - *independent* — open a separate, separately committing transaction on a
    #   second pooled connection (holds two connections; can deadlock against
    #   rows the outer transaction holds).
    #
    # ```
    # User.transaction(isolation: :serializable) do
    #   account.update!(balance: account.balance - 100)
    # end
    #
    # User.transaction do
    #   outer.save!
    #   User.transaction(requires_new: true) { inner.save! } # SAVEPOINT
    # end
    # ```
    @[Override]
    def transaction(isolation : IsolationLevel? = nil, readonly : Bool = false, requires_new : Bool = false, joinable : Bool = true, independent : Bool = false, & : -> T) : T? forall T
      options = Transaction::Options.new(
        isolation: isolation,
        readonly: readonly,
        requires_new: requires_new,
        joinable: joinable,
        independent: independent
      )
      transaction(options) { yield }
    end

    # Returns `true` when the current fiber has at least one explicit
    # transaction open, `false` otherwise.
    #
    # ```
    # User.transaction_open?                      # => false
    # User.transaction { User.transaction_open? } # => true (inside the block)
    # ```
    @[TypeOnce]
    def transaction_open? : Bool
      Grant::Transaction.in_explicit_transaction?
    end

    # Returns a `Transaction::Handle` for the innermost open transaction. When
    # none is open it is a null handle (`open?` is `false`, `after_commit` runs
    # immediately).
    #
    # ```
    # User.transaction do
    #   User.current_transaction.after_commit { puts "committed" }
    # end
    # ```
    @[TypeOnce]
    def current_transaction : Transaction::Handle
      Grant::Transaction.current_handle
    end

    # Runs *block* after the outermost transaction commits, or immediately when
    # none is open. Dropped on rollback.
    @[TypeOnce]
    def after_all_transactions_commit(&block : -> Nil) : Nil
      Grant::Transaction.after_all_transactions_commit(&block)
    end
  end

  # Instance-level convenience that delegates to the class-level `transaction`
  # with default options, so you can write `user.transaction { ... }`. Returns
  # the block's value. The transaction is still scoped to the model class's
  # connection, not to this single record.
  #
  # ```
  # user.transaction do
  #   user.save!
  #   user.posts.first.destroy!
  # end
  # ```
  def transaction(& : -> T) : T? forall T
    self.class.transaction { yield }
  end

  # Instance-level convenience that delegates to the class-level
  # `transaction(options)`. Returns the block's value.
  #
  # ```
  # user.transaction(Grant::Transaction::Options.new(requires_new: true)) do
  #   user.save!
  # end
  # ```
  def transaction(options : Transaction::Options, & : -> T) : T? forall T
    self.class.transaction(options) { yield }
  end
end

class Fiber
  # Fiber-local stack of `Grant::Transaction` states, innermost last.
  # :nodoc:
  property grant_transaction_stack : Array(Grant::Transaction::TransactionState)?
end
