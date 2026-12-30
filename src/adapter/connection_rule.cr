module Grant::Transaction
  # The latest trustworthy answer from the database. An unread result leaves
  # the connection between answers.
  # :nodoc:
  enum ServerState : UInt8
    None
    Open
    Unknown
  end

  # Decides what happens to a connection that Grant lent, at each point where a
  # transaction begins or ends on it. The callers only carry the answer out. Only
  # `Pool` lets the next borrower reuse the session.
  # :nodoc:
  module ConnectionRule
    # Who asks for a transaction: the fiber that the connection was lent to, a
    # fiber beside the one whose transaction is open, or anyone else.
    enum Holder : UInt8
      Current
      Other
      Nobody
    end

    # What Grant has noted on the connection.
    enum Note : UInt8
      Nothing
      # `BEGIN` is under way, so there is no transaction to join yet.
      Starting
      # A block of Grant or its `begin_transaction` opened the transaction.
      Grant
      # crystal-db's `begin_transaction` or `transaction` opened it.
      Driver
    end

    enum Move : UInt8
      Begin
      # After a COMMIT or a ROLLBACK that failed.
      Commit
      Rollback
      # At the end of a `with_connection` block and of an outermost tenant block.
      EndLoan
      EndTenant
      GiveBack
      # After the callbacks of a transaction that was undone at such an end.
      AfterCallbacks
    end

    enum Action : UInt8
      # Leave it to crystal-db.
      Driver
      Start
      Savepoint
      Refuse
      # The server has no transaction any more. Only Grant's notes are left to settle.
      Settle
      # Send ROLLBACK.
      Undo
      # Close the connection, which undoes what is open on it.
      Discard
      Pool
      # Close it, and log that nobody knew its state.
      Warn
      # The transaction keeps the connection and goes on.
      Keep
      # Nothing is noted, so the check at the return decides.
      Pass
    end

    # One answer for each `ServerState`: None, Open, Unknown.
    private alias Row = {Action, Action, Action}

    private COMMIT    = {Action::Settle, Action::Undo, Action::Discard}
    private ROLLBACK  = {Action::Settle, Action::Discard, Action::Discard}
    private GIVE_BACK = {Action::Pool, Action::Discard, Action::Warn}
    # ROLLBACK goes out also when the server has no transaction: its refusal tells
    # the app that SQL text ended the transaction before.
    private LEFT_OPEN = {Action::Undo, Action::Undo, Action::Discard}

    # Yields to ask the server only where its answer matters.
    # :nodoc:
    # collar: none, driver_transaction_walk_spec.cr enumerates the complete input space.
    def self.decide(holder : Holder, note : Note, move : Move, & : -> ServerState) : Action
      row = row_for(holder, note, move)
      return row[0] if row[0] == row[1] && row[1] == row[2]

      row[(yield).value]
    end

    # collar: none, .decide alone leads here; driver_transaction_walk_spec.cr asks it every question.
    private def self.row_for(holder : Holder, note : Note, move : Move) : Row
      return always(move.begin? ? Action::Refuse : Action::Discard) if note.starting?

      case move
      in .begin?           then always(action_at_begin(holder, note))
      in .commit?          then COMMIT
      in .rollback?        then ROLLBACK
      in .end_loan?        then note.nothing? ? always(Action::Pass) : LEFT_OPEN
      in .end_tenant?      then row_at_the_end_of_a_tenant(note)
      in .give_back?       then note.nothing? ? GIVE_BACK : LEFT_OPEN
      in .after_callbacks? then always(note.nothing? ? Action::Pass : Action::Discard)
      end
    end

    # collar: none, .decide alone leads here; driver_transaction_walk_spec.cr asks it every question.
    private def self.action_at_begin(holder : Holder, note : Note) : Action
      if note.nothing?
        holder.current? ? Action::Start : Action::Driver
      else
        holder.current? ? Action::Savepoint : Action::Refuse
      end
    end

    # collar: none, .decide alone leads here; driver_transaction_walk_spec.cr asks it every question.
    private def self.row_at_the_end_of_a_tenant(note : Note) : Row
      return LEFT_OPEN if note.driver?

      always(note.grant? ? Action::Keep : Action::Pass)
    end

    private def self.always(action : Action) : Row
      {action, action, action}
    end

    # Array sizes stop at Int32::MAX. The next unsigned position cannot
    # denote a boundary in an Array, even on a 64-bit host.
    # :nodoc:
    # collar: none, driver_return_spec.cr checks both edges without allocating an array.
    def self.handle_mark(size : UInt32) : UInt32
      raise ArgumentError.new("Savepoint mark exceeds Int32::MAX") if size > Int32::MAX
      size
    end
  end
end
