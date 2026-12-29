require "db"
require "./connection_rule"

module Grant::Transaction
  # What crystal-db's `begin_transaction` and `transaction` hand out on a
  # connection that Grant lent to this fiber: a Grant transaction, or a savepoint
  # of the one that is open on the connection.
  #
  # ```
  # User.with_connection do |raw|
  #   raw.transaction do
  #     raw.exec("INSERT INTO audits (note) VALUES ('new user')")
  #     User.create!(name: "Ada")
  #   end # stores both rows, or neither when the block raises
  # end
  # ```
  class DriverTransaction < DB::Transaction
    getter connection : DB::Connection

    # :nodoc:
    # collar: none, DB::Connection#begin_transaction calls it; its describe covers the boundary.
    def initialize(@connection : DB::Connection, @handle : Handle)
    end

    # Stores the work: a real transaction commits, and a savepoint becomes part of
    # the transaction around it. A refused release triggers a rollback attempt.
    # If both fail, the outer transaction decides the fate of those rows.
    def commit : Nil
      refuse_a_second_end
      begin
        @handle.commit
      rescue refusal
        begin
          undo_refused_savepoint if @handle.open?
        ensure
          raise refusal
        end
      end
    end

    # Undoes the work of this transaction or savepoint.
    def rollback : Nil
      refuse_a_second_end
      @handle.rollback
    end

    # True after `#commit`, `#rollback` or `#close`, also one that raised, and
    # after the end of the transaction around this one.
    def closed? : Bool
      @handle.closed?
    end

    # Opens a savepoint of the transaction on this connection.
    def begin_transaction : DB::Transaction
      refuse_a_second_end
      connection.begin_transaction
    end

    # crystal-db's savepoints call the next two on the transaction around them, so
    # an app that nests `tx.transaction` compiles only with them. Here the
    # transaction around a savepoint is never asked.
    # :nodoc:
    # collar: none, the "#begin_transaction" describe opens savepoints of this one.
    def create_save_point_transaction(parent : DB::Transaction) : DB::Transaction
      begin_transaction
    end

    # :nodoc:
    # collar: none, see #create_save_point_transaction.
    def release_from_nested_transaction : Nil
    end

    # Rolls back, so `#close` leaves no open transaction on the connection.
    # collar: none, crystal-db's `#close` calls it; "#rollback" in driver_transaction_spec.cr covers it.
    protected def do_close : Nil
      rollback unless closed?
    end

    private def refuse_a_second_end : Nil
      raise DB::Error.new("Transaction already closed") if closed?
    end

    private def undo_refused_savepoint : Nil
      @handle.rollback
    rescue error
      Grant::Log.warn(exception: error) { "Rollback after a refused savepoint release failed" }
      raise error
    end
  end

  # The statement that crystal-db sends, so a transaction opened with it keeps
  # the server's defaults for isolation, locks and read-only.
  private DRIVER_BEGIN = ["BEGIN"]

  # The adapter that lent *connection* to this fiber, or `nil`: its statements
  # run on that connection now, because of an open transaction, a schema tenant
  # block or `with_connection`. A schema tenant block that took a connection of
  # its own hides the one that `with_connection` pinned before it.
  #
  # :nodoc:
  # collar: none, DB::Connection#begin_transaction alone asks it; "#begin_transaction" in driver_connection_spec.cr covers its boundary.
  def self.lender_of?(connection : DB::Connection) : Grant::Adapter::Base?
    if state = open_state_on?(connection)
      return state.adapter
    end

    tenant = Fiber.current.grant_schema_tenant
    return tenant.adapter if tenant && tenant.connection.same?(connection)

    lender = Fiber.current.grant_pinned_connections.try(&.key_for?(connection))
    lender unless tenant && tenant.adapter.same?(lender)
  end

  # Only a connection lent to this fiber enters Grant. Check the owner before
  # any statement, including when the owner is still waiting for BEGIN.
  #
  # :nodoc:
  # collar: none, DB::Connection#begin_transaction alone calls it; see .lender_of?.
  def self.begin_on_lent_connection?(connection : DB::Connection) : DriverTransaction?
    owner = connection.grant_transaction_owner
    adapter = lender_of?(connection)
    holder = if owner && !owner.same?(Fiber.current)
               ConnectionRule::Holder::Other
             elsif adapter
               ConnectionRule::Holder::Current
             else
               ConnectionRule::Holder::Nobody
             end
    action = ConnectionRule.decide(holder, !!owner, ServerState::Unknown, ConnectionRule::Move::Begin)
    if action.refuse? || (owner && !connection.grant_transaction_state)
      raise DB::Error.new("There is an existing transaction in this connection")
    end
    return if action.driver? || !adapter

    handle = if action.savepoint? && (state = connection.grant_transaction_state)
               nested = begin_manual_savepoint(state)
               nested.leave_level = enter_level(state)
               nested
             else
               begin_manual_real(connection, adapter, Options.new, DRIVER_BEGIN)
             end
    DriverTransaction.new(connection, handle)
  end

  # Runs the block that a lender of *connection* gives to the app. A transaction
  # that `begin_transaction` opened on it and nothing ended is then rolled back,
  # and the caller gets a `LeftOpenError`, or the block's own error if it raised.
  #
  # Once only, as in `.run`: after `return` or `break` an error raised further
  # out passes here again, and one that the block rescued is raised again.
  #
  # :nodoc:
  # collar: none, the lenders alone call it; driver_left_open_spec.cr covers its boundary through them.
  def self.undoing_what_is_left_open(connection : DB::Connection, & : -> T) : T forall T
    ended = false
    block_error = nil.as(::Exception?)
    left_open = nil.as(LeftOpenError?)
    begin
      yield
    rescue ex : ::Exception
      block_error = ex
      raise ex
    ensure
      unless ended
        ended = true
        begin
          if state = open_state_on?(connection)
            undo_left_open(state)
          end
        rescue ex : LeftOpenError
          left_open = ex
          if block_error
            Grant::Log.warn(exception: ex) { "Preserving block exception #{block_error.class} after its open transaction was rolled back" }
          end
        end
      end
      raise left_open if left_open && !block_error
    end
  end

  # Rolls back *state* and raises the error that tells of it, whose cause is what
  # went wrong on the way.
  # collar: none, .undoing_what_is_left_open alone calls it; see there.
  private def self.undo_left_open(state : TransactionState) : NoReturn
    callbacks = [] of Proc(Nil)
    connection = state.raw_connection
    server = state.adapter.server_transaction_state(connection)
    action = ConnectionRule.decide(ConnectionRule::Holder::Current, true, server, ConnectionRule::Move::GiveBack)
    begin
      if action.discard?
        discard(connection)
        callbacks.concat(finalize_rollback(state))
        raise state.adapter.translate_exception(DB::ConnectionLost.new(connection))
      end
      settle_real(state, Grant::Events::TransactionOutcome::Rollback, callbacks)
    rescue error
      begin
        run_due_callbacks(callbacks)
      ensure
        raise error
      end
    ensure
      begin
        run_due_callbacks(callbacks)
      ensure
        # Close before running a second generation of callbacks. The pin
        # still points at this connection, so reentry stops at the close.
        check_return(state.adapter, connection, after_callbacks: true) if open_state_on?(connection)
      end
    end
    raise LeftOpenError.new
  rescue ex : LeftOpenError
    raise ex
  rescue ex
    raise LeftOpenError.new(cause: ex)
  end

  # Makes the last decision before release. A confirmed MySQL end or a
  # checkout without a raw statement needs no extra network round trip.
  # :nodoc:
  # collar: none, driver_return_spec.cr exercises all three server answers.
  def self.check_return(adapter : Grant::Adapter::Base, connection : DB::Connection, after_callbacks : Bool = false) : Nil
    state = open_state_on?(connection)
    if state && !after_callbacks
      undo_left_open(state)
    end
    server = server_state_at_return(adapter, connection, noted: !!state)
    move = after_callbacks ? ConnectionRule::Move::AfterCallbacks : ConnectionRule::Move::GiveBack
    action = ConnectionRule.decide(ConnectionRule::Holder::Current, !!state, server, move)
    return if action.pool?
    discard(connection)
    if action.warn?
      Grant::Log.warn { "Closed a connection whose server transaction state was unknown" }
    elsif state
      run_due_callbacks(finalize_rollback(state))
    else
      raise LeftOpenError.new("A SQL transaction was still open when the block ended. The connection was closed.")
    end
  end

  # Unread rows come first, for every database: the next statement would read them
  # as its own answer. Only then may MySQL spare its question.
  # collar: none, driver_return_spec.cr leaves rows unread with and without a loan and counts the questions.
  private def self.server_state_at_return(adapter : Grant::Adapter::Base, connection : DB::Connection, noted : Bool) : ServerState
    return ServerState::Unknown if adapter.unread_result?(connection)
    return ServerState::None if adapter.mysql? && !connection.grant_needs_probe? && !noted

    adapter.server_transaction_state(connection)
  end

  private def self.discard(connection : DB::Connection) : Nil
    connection.grant_discarded = true
    connection.grant_leave_transaction
    connection.close
  ensure
    connection.context.discard(connection) unless connection.closed?
  end

  # collar: none, driver_return_spec.cr checks ownership through begin_transaction.
  private def self.open_state_on?(connection : DB::Connection) : TransactionState?
    connection.grant_transaction_state if connection.grant_transaction_owner.same?(Fiber.current)
  end

  # Makes *state* the innermost transaction, also when one on another connection
  # was opened inside it, and lets plain blocks and saves join it. Returns what
  # undoes this.
  # collar: none, .begin_on_lent_connection? alone calls it; "blocks inside each other" in driver_transaction_spec.cr covers it.
  private def self.enter_level(state : TransactionState) : Proc(Nil)
    was_joinable = state.joinable?
    state.joinable = true
    stack = fiber_stack
    moved = !stack.last?.same?(state)
    stack.push(state) if moved

    Proc(Nil).new do
      state.joinable = was_joinable
      stack.delete_at(stack.rindex!(&.same?(state))) if moved
    end
  end
end

# This reopens a crystal-db type on purpose. It was written against crystal-db
# 0.15.0; when the db shard is upgraded, compare `DB::Connection#begin_transaction`,
# `DB::BeginTransaction#transaction` and the abstract methods of `DB::Transaction`,
# then name the new version here.
abstract class DB::Connection
  # Opens a transaction on this connection. When Grant lent it to this fiber, that
  # is a `Grant::Transaction::DriverTransaction`, so models and raw statements
  # share it. Any other connection gets crystal-db's own.
  def begin_transaction : Transaction
    return previous_def if @transaction
    Grant::Transaction.begin_on_lent_connection?(self) || previous_def
  end
end
