require "db"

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
    # The statement that crystal-db sends, so the transaction keeps the server's
    # own defaults for isolation, locks and read-only.
    BEGIN_STATEMENTS = ["BEGIN"]

    getter connection : DB::Connection

    # The transaction whose savepoint this is, or `nil` for a real one.
    @enclosing : TransactionState?
    @enclosing_was_joinable : Bool = true
    @moved_to_top : Bool = false

    # :nodoc:
    def initialize(@connection : DB::Connection, adapter : Grant::Adapter::Base)
      if state = Grant::Transaction.open_state_on?(connection)
        @enclosing = state
        @handle = Grant::Transaction.begin_manual_savepoint(state)
        enter(state)
      else
        @handle = Grant::Transaction.begin_manual_real(connection, adapter, Options.new, BEGIN_STATEMENTS)
      end
    end

    # Stores the work: the real transaction commits, and a savepoint becomes part
    # of the transaction around it. When the database refuses, the work is undone.
    def commit : Nil
      refuse_a_second_end
      leave
      begin
        @handle.commit
      rescue error
        undo_refused_savepoint if @handle.open?
        raise error
      end
    end

    # Undoes the work of this transaction or savepoint.
    def rollback : Nil
      refuse_a_second_end
      close
    end

    # True after `#commit`, `#rollback` or `#close`, also one that raised, and
    # after the end of the transaction around this one.
    def closed? : Bool
      @closed || @handle.closed?
    end

    # Opens a savepoint of the transaction on this connection.
    def begin_transaction : DB::Transaction
      refuse_a_second_end
      connection.begin_transaction
    end

    # :nodoc:
    def release_from_nested_transaction : Nil
    end

    # Rolls back, so an open transaction never stays behind on the connection.
    protected def do_close : Nil
      return if closed?
      leave
      @handle.rollback
    end

    private def refuse_a_second_end : Nil
      raise DB::Error.new("Transaction already closed") if closed?
    end

    # Makes *state* the innermost level that plain blocks and saves join, also
    # when a transaction on another connection was opened inside it.
    private def enter(state : TransactionState) : Nil
      @enclosing_was_joinable = state.joinable?
      state.joinable = true
      stack = Grant::Transaction.fiber_stack
      return if stack.last?.same?(state)
      stack.push(state)
      @moved_to_top = true
    end

    # Undoes `#enter`. Comes before the statement that ends the savepoint.
    private def leave : Nil
      @closed = true
      return unless state = @enclosing
      state.joinable = @enclosing_was_joinable
      return unless @moved_to_top
      stack = Grant::Transaction.fiber_stack
      position = stack.rindex(&.same?(state))
      stack.delete_at(position) if position
    end

    # The refusal is what the caller gets; a second error is logged.
    private def undo_refused_savepoint : Nil
      @handle.rollback
    rescue error
      Grant::Log.warn(exception: error) { "Rollback after a refused savepoint release failed" }
    end
  end

  # The open transaction of this fiber that runs on *connection*, or `nil`.
  #
  # :nodoc:
  def self.open_state_on?(connection : DB::Connection) : TransactionState?
    Fiber.current.grant_transaction_stack.try(&.reverse_each.find(&.raw_connection.same?(connection)))
  end

  # The adapter that lent *connection* to this fiber, or `nil`: its statements
  # run on that connection now, because of an open transaction, a schema tenant
  # block or `with_connection`. A schema tenant block that took a connection of
  # its own hides the one that `with_connection` pinned before it.
  #
  # :nodoc:
  def self.lender_of?(connection : DB::Connection) : Grant::Adapter::Base?
    if state = open_state_on?(connection)
      return state.adapter
    end

    tenant = Fiber.current.grant_schema_tenant
    return tenant.adapter if tenant && tenant.connection.same?(connection)

    lender = Fiber.current.grant_pinned_connections.try(&.key_for?(connection))
    lender unless tenant && tenant.adapter.same?(lender)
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
    lender = Grant::Transaction.lender_of?(self) unless @transaction
    return previous_def unless lender

    Grant::Transaction::DriverTransaction.new(self, lender)
  end
end
