module Grant::Transaction
  # The latest trustworthy answer from the database. An unread result leaves
  # the connection between answers.
  # :nodoc:
  enum ServerState : UInt8
    None
    Open
    Unknown
  end

  # The holder, Grant's transaction (including a pending BEGIN), and the
  # server's answer are independent. Only Pool lets a borrower reuse a session.
  # :nodoc:
  module ConnectionRule
    enum Holder : UInt8
      Current
      Other
      Nobody
    end

    enum Move : UInt8
      Begin
      Commit
      Rollback
      GiveBack
      AfterCallbacks
    end

    enum Action : UInt8
      Driver
      Start
      Savepoint
      Refuse
      Settle
      Undo
      Discard
      Pool
      Warn
    end

    # Columns are None, Open, Unknown. A failed end uses the answer after
    # failure. A confirmed end supplies None. A callback gets one last check.
    private GIVE_BACK = {Action::Pool, Action::Discard, Action::Warn}
    private FORGOTTEN = {Action::Settle, Action::Undo, Action::Discard}
    private COMMIT    = {Action::Settle, Action::Undo, Action::Discard}
    private ROLLBACK  = {Action::Settle, Action::Discard, Action::Discard}

    # :nodoc:
    # collar: none, driver_transaction_walk_spec.cr enumerates the complete input space.
    def self.decide(holder : Holder, noted : Bool, server : ServerState, move : Move) : Action
      case move
      in .begin?
        return Action::Refuse if noted && !holder.current?
        return Action::Driver unless holder.current?
        noted ? Action::Savepoint : Action::Start
      in .commit?
        COMMIT[server.value]
      in .rollback?
        ROLLBACK[server.value]
      in .give_back?
        noted ? FORGOTTEN[server.value] : GIVE_BACK[server.value]
      in .after_callbacks?
        noted ? Action::Discard : GIVE_BACK[server.value]
      end
    end

    # A plain Grant block joins. The driver, requires_new and nonjoinable
    # levels each have an end of their own.
    # :nodoc:
    # collar: none, the nested block walk exercises both outcomes.
    def self.own_end?(nested : Bool, needs_savepoint : Bool) : Bool
      !nested || needs_savepoint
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
