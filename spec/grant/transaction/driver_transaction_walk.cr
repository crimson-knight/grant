require "./driver_transaction_note"

# Every way to nest crystal-db's transaction, Grant's own, one that is begun by
# hand and never ended, saves and raw writes on the connection that
# `with_connection` lends, up to a number of moves.
#
# The facts are the open blocks and the rows written in each. `Plan` changes them
# with plain arrays and knows nothing of Grant. `Run` makes the same moves on a
# database, and `.broken_rules` compares the two.
module DriverTransactionWalk
  RULES = {
    stored:    "A row is stored exactly when every transaction around it ended normally.",
    callbacks: "after_commit runs once for each stored save, after the outermost end, and after_rollback once for each undone save.",
    records:   "A record is new again exactly when its save was undone.",
    errors:    "An error that no block and no rescue took reaches the caller, and nothing else does.",
    free:      "After the outermost end the connection has no transaction and takes a new one.",
    left_open: "A transaction that was begun and never ended is undone when the block that lent its connection ends, and an error says so unless the block raises its own.",
  }

  enum Move
    OpenDriver    # raw.transaction
    OpenOnDriver  # tx.transaction, directly inside a crystal-db block
    OpenGrant     # Model.transaction, which joins
    OpenGrantNew  # Model.transaction(requires_new: true)
    Forget        # raw.begin_transaction, and nothing ends it
    Save          # Model.create!
    Write         # raw.exec("INSERT ...")
    End           # the block ends normally
    DriverUndo    # raise DB::Rollback
    GrantUndo     # raise Grant::Transaction::Rollback
    Fail          # raise an error of the app
    RescuedDriver # the three again, rescued right outside the block
    RescuedGrant
    RescuedFail

    def open? : Bool
      value <= Forget.value
    end

    def rescued? : Bool
      value >= RescuedDriver.value
    end

    # The same signal without its rescue.
    def signal : Move
      rescued? ? Move.from_value(value - 3) : self
    end
  end

  class AppError < Exception
  end

  # One open block: how it was opened, whether an end of its own undoes its rows,
  # and the rows written in it so far. After `Forget` it is the rest of the code
  # around it, up to an `End` or an error: a savepoint left open goes with the
  # transaction around it, and the outermost one with the lent connection.
  record Level, opened_by : Move, own_end : Bool, rows : Array(UInt8) = [] of UInt8

  # The expected outcome, from the rules alone.
  class Plan
    getter levels = [] of Level
    getter list_of_saves = [] of UInt8
    getter stored = [] of UInt8
    getter list_of_undone = [] of UInt8
    getter error : Move?
    # Whether the outermost transaction was begun and never ended, and no error
    # of the app reaches the end of the block that lent the connection.
    getter? left_open : Bool = false
    getter number_of_rows : UInt8 = 0

    def initialize
    end

    def initialize(@levels, @list_of_saves, @stored, @list_of_undone, @error, @left_open, @number_of_rows)
    end

    def copy : Plan
      levels = @levels.map { |level| Level.new(level.opened_by, level.own_end, level.rows.dup) }
      Plan.new(levels, @list_of_saves.dup, @stored.dup, @list_of_undone.dup, @error, @left_open, @number_of_rows)
    end

    def allows?(move : Move) : Bool
      if move.open_on_driver?
        !!@levels.last?.try { |level| level.opened_by.open_driver? || level.opened_by.open_on_driver? }
      elsif move.rescued?
        !@levels.empty? && !takes?(@levels.last, move.signal)
      else
        move.open? || !@levels.empty?
      end
    end

    def make(move : Move) : Nil
      case move
      when .open?
        @levels << Level.new(move, @levels.empty? || !(move.open_grant? || move.forget?))
      when .save?, .write?
        @list_of_saves << @number_of_rows if move.save?
        @levels.last.rows << @number_of_rows
        @number_of_rows += 1
      when .end?
        @left_open = forgotten?(@levels.last)
        leave(undone: @left_open)
      else
        raise_out(move.signal, move.rescued?)
      end
    end

    private def raise_out(signal : Move, rescued : Bool) : Nil
      until @levels.empty?
        level = @levels.last
        @left_open = rescued && forgotten?(level)
        leave(undone: level.own_end)
        return if takes?(level, signal) || rescued
      end
      @error = signal
    end

    private def forgotten?(level : Level) : Bool
      level.opened_by.forget? && level.own_end
    end

    # A block takes the rollback signal of its own library.
    private def takes?(level : Level, signal : Move) : Bool
      return false if level.opened_by.forget?
      by_grant = level.opened_by.open_grant? || level.opened_by.open_grant_new?
      by_grant ? signal.grant_undo? : signal.driver_undo?
    end

    private def leave(undone : Bool) : Nil
      rows = @levels.pop.rows
      if undone
        @list_of_undone.concat(rows & @list_of_saves)
      elsif outer = @levels.last?
        outer.rows.concat(rows)
      else
        @stored.concat(rows)
      end
    end
  end

  # What a broken version does wrong. Each one breaks the rule of the same line.
  FAULTS = {
    stored:    Fault::KeepsUndoneRows,
    callbacks: Fault::LosesCallbacks,
    records:   Fault::ForgetsRecords,
    errors:    Fault::RaisesItsOwnError,
    free:      Fault::StaysOpen,
    left_open: Fault::GoesBackOpen,
  }

  enum Fault
    KeepsUndoneRows
    LosesCallbacks
    ForgetsRecords
    RaisesItsOwnError
    StaysOpen
    GoesBackOpen

    # Whether the end of `with_connection` finds nothing to undo.
    def lends_without_looking? : Bool
      stays_open? || goes_back_open?
    end
  end

  # Stands in for the connection and hands out transactions with one fault.
  class BrokenConnection
    include DB::BeginTransaction

    def initialize(@raw : DB::Connection, @fault : Fault)
    end

    def begin_transaction : DB::Transaction
      BrokenTransaction.new(@raw.begin_transaction, @fault, nested: Grant::Transaction.current_handle.state.try(&.manual_savepoints.size) != 0)
    end
  end

  class BrokenTransaction < DB::Transaction
    def initialize(@intact : DB::Transaction, @fault : Fault, @nested : Bool)
    end

    def connection : DB::Connection
      @intact.connection
    end

    def begin_transaction : DB::Transaction
      BrokenTransaction.new(@intact.begin_transaction, @fault, nested: true)
    end

    def commit : Nil
      return close if @fault.stays_open? && !@nested
      state.pending_callbacks.clear if @fault.loses_callbacks?
      @intact.commit
      close
    end

    def rollback : Nil
      return commit if @fault.stays_open? || (@fault.keeps_undone_rows? && @nested)
      state.pending_callbacks.clear if @fault.loses_callbacks?
      state.list_of_record_rollback_actions.clear if @fault.forgets_records?
      @intact.rollback
      close
      raise AppError.new("the rollback's own") if @fault.raises_its_own_error?
    end

    def create_save_point_transaction(parent : DB::Transaction) : DB::Transaction
      begin_transaction
    end

    def release_from_nested_transaction : Nil
    end

    protected def do_close : Nil
    end

    private def state : Grant::Transaction::TransactionState
      Grant::Transaction.current_state? || raise "no open transaction"
    end
  end

  # Makes the moves of one case on the database, inside a `with_connection` of
  # its own.
  class Run
    getter list_of_records = {} of UInt8 => DriverTransactionNote
    getter error : Exception?
    # Whether an `after_commit` ran while a block was still open.
    getter? committed_early : Bool = false
    getter lent : DB::Connection?
    @position : UInt8 = 0
    @number_of_rows : UInt8 = 0
    @rescued : Bool = false

    def initialize(@moves : Array(Move), @fault : Fault?)
    end

    def perform : Nil
      lend do |raw|
        @lent = raw
        fault = @fault
        open(next_move, nil, raw, fault ? BrokenConnection.new(raw, fault) : raw)
      end
    rescue error
      @error = error
    end

    private def lend(& : DB::Connection ->) : Nil
      adapter = DriverTransactionDatabase.adapter
      if @fault.try(&.lends_without_looking?)
        adapter.open_transaction_connection do |raw|
          Fiber.current.grant_pinned_connections = {adapter => raw}
          yield raw
        ensure
          Fiber.current.grant_pinned_connections = nil
        end
      else
        adapter.with_connection { |raw| yield raw }
      end
    end

    # Makes the moves inside one block, up to the one that ends it. *transaction*
    # is what crystal-db yielded, when the block is one of its own.
    private def fill(transaction : DB::Transaction?, raw : DB::Connection, opener : DB::Connection | BrokenConnection) : Nil
      loop do
        move = next_move
        if move.open?
          open(move, transaction, raw, opener)
        elsif move.save?
          number = next_row
          @list_of_records[number] = DriverTransactionNote.create!(body: number.to_s)
        elsif move.write?
          DriverTransactionDatabase.write_raw(raw, next_row.to_s)
        elsif move.end?
          return
        else
          @rescued = move.rescued?
          raise_signal(move.signal)
        end
        @committed_early ||= !DriverTransactionNote.list_of_committed.empty?
      end
    end

    # The app's `rescue`, when it has one, stands right outside the block.
    private def open(move : Move, transaction : DB::Transaction?, raw : DB::Connection, opener : DB::Connection | BrokenConnection) : Nil
      open_block(move, transaction, raw, opener)
    rescue error
      raise error unless @rescued
      @rescued = false
    end

    private def open_block(move : Move, transaction : DB::Transaction?, raw : DB::Connection, opener : DB::Connection | BrokenConnection) : Nil
      if move.open_driver?
        opener.transaction { |inner| fill(inner, raw, opener) }
      elsif move.open_on_driver? && transaction
        transaction.transaction { |inner| fill(inner, raw, opener) }
      elsif move.open_grant?
        DriverTransactionNote.transaction { fill(nil, raw, opener) }
      elsif move.forget?
        opener.begin_transaction
        fill(nil, raw, opener)
      else
        DriverTransactionNote.transaction(requires_new: true) { fill(nil, raw, opener) }
      end
    end

    private def raise_signal(signal : Move) : NoReturn
      raise DB::Rollback.new if signal.driver_undo?
      raise Grant::Transaction::Rollback.new if signal.grant_undo?
      raise AppError.new("the app's own")
    end

    private def next_move : Move
      move = @moves[@position]
      @position += 1
      move
    end

    private def next_row : UInt8
      @number_of_rows += 1
      @number_of_rows - 1
    end
  end

  # One outermost block after another, each with every continuation of at most
  # *limit* moves that ends all its blocks.
  def self.each_case(limit : UInt8, &block : Array(Move), Plan ->) : Nil
    {Move::OpenDriver, Move::OpenGrant, Move::Forget}.each { |move| extend_case([] of Move, Plan.new, move, limit, block) }
  end

  private def self.extend_case(moves : Array(Move), plan : Plan, move : Move, limit : UInt8, block : Array(Move), Plan ->) : Nil
    plan = plan.copy
    plan.make(move)
    moves.push(move)
    if plan.levels.empty?
      block.call(moves, plan)
    elsif moves.size < limit
      Move.each { |following| extend_case(moves, plan, following, limit, block) if plan.allows?(following) }
    end
    moves.pop
  end

  # Runs one case and returns the names of the rules that it broke.
  def self.broken_rules(moves : Array(Move), plan : Plan, fault : Fault? = nil) : Array(Symbol)
    DriverTransactionNote.list_of_committed.clear
    DriverTransactionNote.list_of_rolled_back.clear
    run = Run.new(moves, fault)
    run.perform

    free = !Grant::Transaction.in_explicit_transaction?
    Grant::Transaction.clear_fiber_stack
    stored = [] of UInt8
    DriverTransactionNote.with_connection do |raw|
      free = false unless raw.same?(run.lent) && free_again?(raw)
      stored = raw.query_all("SELECT body FROM driver_transaction_notes", as: String).map(&.to_u8).sort!
      raw.exec("DELETE FROM driver_transaction_notes")
    end

    broken = [] of Symbol
    broken << :stored unless stored == plan.stored.sort
    broken << :callbacks if run.committed_early? || !callbacks_match?(plan)
    broken << :records unless run.list_of_records.all? { |number, record| record.new_record? == !plan.stored.includes?(number) }
    broken << :errors unless error_matches?(run.error, plan)
    broken << :free unless free
    broken << :left_open unless !moves.first.forget? || (stored.empty? && error_matches?(run.error, plan))
    broken
  end

  private def self.callbacks_match?(plan : Plan) : Bool
    DriverTransactionNote.list_of_committed == (plan.stored & plan.list_of_saves).sort.map(&.to_s) &&
      DriverTransactionNote.list_of_rolled_back == plan.list_of_undone.map(&.to_s)
  end

  private def self.error_matches?(error : Exception?, plan : Plan) : Bool
    return error.is_a?(Grant::Transaction::LeftOpenError) if plan.left_open?
    return error.nil? unless expected = plan.error
    return error.is_a?(DB::Rollback) if expected.driver_undo?
    return error.is_a?(Grant::Transaction::Rollback) if expected.grant_undo?
    error.is_a?(AppError) && error.message == "the app's own"
  end

  # Whether *raw* has no open transaction, and a new one ends with a new row
  # stored. Undoes one that was left open.
  private def self.free_again?(raw : DB::Connection) : Bool
    free = !raw.grant_in_transaction?
    raw.grant_leave_transaction
    # SQLite refuses a ROLLBACK without a transaction. The servers accept it, and
    # the rows are missing afterward when one was open.
    begin
      CURRENT_ADAPTER == "mysql" ? raw.unprepared.exec("ROLLBACK") : raw.exec("ROLLBACK")
      free &&= CURRENT_ADAPTER != "sqlite"
    rescue error
      raise error unless error.message.try(&.includes?("no transaction is active"))
    end
    free && takes_a_new_one?(raw)
  end

  private def self.takes_a_new_one?(raw : DB::Connection) : Bool
    raw.transaction { DriverTransactionDatabase.write_raw(raw, "-1") }
    raw.exec("DELETE FROM driver_transaction_notes WHERE body = '-1'").rows_affected == 1 && !raw.grant_in_transaction?
  end

  record Report, number_of_cases : UInt16, list_of_failures : Array(String), broken : Set(Symbol)

  # Runs every case of at most *limit* moves.
  def self.walk(limit : UInt8) : Report
    number_of_cases = 0_u16
    failures = [] of String
    broken = Set(Symbol).new
    each_case(limit) do |moves, plan|
      number_of_cases += 1
      rules = broken_rules(moves, plan)
      next if rules.empty?
      broken.concat(rules)
      failures << describe_failure(moves, rules) if failures.size < 10
    end
    Report.new(number_of_cases, failures, broken)
  end

  # The first case of at most *limit* moves in which the version with the fault of
  # *rule* breaks it, or `nil`.
  def self.first_failure(limit : UInt8, rule : Symbol) : String?
    failure = nil.as(String?)
    each_case(limit) do |moves, plan|
      next if failure
      rules = broken_rules(moves, plan, FAULTS[rule])
      failure = describe_failure(moves, [rule]) if rules.includes?(rule)
    end
    failure
  end

  private def self.describe_failure(moves : Array(Move), rules : Array(Symbol)) : String
    "#{moves.join(", ")}: #{rules.map { |rule| RULES[rule] }.join(" ")}"
  end
end
