require "./driver_transaction_note"

# Every way to nest crystal-db's transaction, Grant's own, saves and raw writes
# on one connection, up to a number of moves.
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
  }

  enum Move
    OpenDriver    # raw.transaction
    OpenOnDriver  # tx.transaction, directly inside a crystal-db block
    OpenGrant     # Model.transaction, which joins
    OpenGrantNew  # Model.transaction(requires_new: true)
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
      value <= OpenGrantNew.value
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
  # and the rows written in it so far.
  record Level, opened_by : Move, own_end : Bool, rows : Array(Int32) = [] of Int32

  # The expected outcome, from the rules alone.
  class Plan
    getter levels = [] of Level
    getter list_of_saves = [] of Int32
    getter stored = [] of Int32
    getter list_of_undone = [] of Int32
    getter error : Move?
    getter number_of_rows : Int32 = 0

    def initialize
    end

    def initialize(@levels, @list_of_saves, @stored, @list_of_undone, @error, @number_of_rows)
    end

    def copy : Plan
      levels = @levels.map { |level| Level.new(level.opened_by, level.own_end, level.rows.dup) }
      Plan.new(levels, @list_of_saves.dup, @stored.dup, @list_of_undone.dup, @error, @number_of_rows)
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
        @levels << Level.new(move, @levels.empty? || !move.open_grant?)
      when .save?, .write?
        @list_of_saves << @number_of_rows if move.save?
        @levels.last.rows << @number_of_rows
        @number_of_rows += 1
      when .end?
        leave(undone: false)
      else
        raise_out(move.signal, move.rescued?)
      end
    end

    private def raise_out(signal : Move, rescued : Bool) : Nil
      until @levels.empty?
        level = @levels.last
        leave(undone: level.own_end)
        return if takes?(level, signal) || rescued
      end
      @error = signal
    end

    # A block takes the rollback signal of its own library.
    private def takes?(level : Level, signal : Move) : Bool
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
  }

  enum Fault
    KeepsUndoneRows
    LosesCallbacks
    ForgetsRecords
    RaisesItsOwnError
    StaysOpen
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

  # Makes the moves of one case on the database.
  class Run
    getter list_of_records = {} of Int32 => DriverTransactionNote
    getter error : Exception?
    # Whether an `after_commit` ran while a block was still open.
    getter? committed_early : Bool = false
    @position : Int32 = 0
    @number_of_rows : Int32 = 0
    @rescued : Bool = false

    def initialize(@raw : DB::Connection, @opener : DB::Connection | BrokenConnection, @moves : Array(Move))
    end

    def perform : Nil
      open(next_move, nil)
    rescue error
      @error = error
    end

    # Makes the moves inside one block, up to the one that ends it. *transaction*
    # is what crystal-db yielded, when the block is one of its own.
    private def fill(transaction : DB::Transaction?) : Nil
      loop do
        move = next_move
        if move.open?
          open(move, transaction)
        elsif move.save?
          number = next_row
          @list_of_records[number] = DriverTransactionNote.create!(body: number.to_s)
        elsif move.write?
          DriverTransactionDatabase.write_raw(@raw, next_row.to_s)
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
    private def open(move : Move, transaction : DB::Transaction?) : Nil
      open_block(move, transaction)
    rescue error
      raise error unless @rescued
      @rescued = false
    end

    private def open_block(move : Move, transaction : DB::Transaction?) : Nil
      if move.open_driver?
        @opener.transaction { |inner| fill(inner) }
      elsif move.open_on_driver? && transaction
        transaction.transaction { |inner| fill(inner) }
      elsif move.open_grant?
        DriverTransactionNote.transaction { fill(nil) }
      else
        DriverTransactionNote.transaction(requires_new: true) { fill(nil) }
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

    private def next_row : Int32
      @number_of_rows += 1
      @number_of_rows - 1
    end
  end

  # One outermost block after another, each with every continuation of at most
  # *limit* moves that ends all its blocks.
  def self.each_case(limit : Int32, &block : Array(Move), Plan ->) : Nil
    {Move::OpenDriver, Move::OpenGrant}.each { |move| extend_case([] of Move, Plan.new, move, limit, block) }
  end

  private def self.extend_case(moves : Array(Move), plan : Plan, move : Move, limit : Int32, block : Array(Move), Plan ->) : Nil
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

  # Runs one case on *raw* and returns the names of the rules that it broke.
  def self.broken_rules(raw : DB::Connection, moves : Array(Move), plan : Plan, opener : DB::Connection | BrokenConnection = raw) : Array(Symbol)
    DriverTransactionNote.list_of_committed.clear
    DriverTransactionNote.list_of_rolled_back.clear
    run = Run.new(raw, opener, moves)
    run.perform

    free = free_again?(raw)
    stored = raw.query_all("SELECT body FROM driver_transaction_notes", as: String).map(&.to_i).sort!
    raw.exec("DELETE FROM driver_transaction_notes")

    broken = [] of Symbol
    broken << :stored unless stored == plan.stored.sort
    broken << :callbacks if run.committed_early? || !callbacks_match?(plan)
    broken << :records unless run.list_of_records.all? { |number, record| record.new_record? == !plan.stored.includes?(number) }
    broken << :errors unless error_matches?(run.error, plan.error)
    broken << :free unless free
    broken
  end

  private def self.callbacks_match?(plan : Plan) : Bool
    DriverTransactionNote.list_of_committed == (plan.stored & plan.list_of_saves).sort.map(&.to_s) &&
      DriverTransactionNote.list_of_rolled_back == plan.list_of_undone.map(&.to_s)
  end

  private def self.error_matches?(error : Exception?, expected : Move?) : Bool
    return error.nil? unless expected
    return error.is_a?(DB::Rollback) if expected.driver_undo?
    return error.is_a?(Grant::Transaction::Rollback) if expected.grant_undo?
    error.is_a?(AppError) && error.message == "the app's own"
  end

  # Whether Grant and the database have no open transaction, and a new one ends
  # with a new row stored. Undoes one that was left open.
  private def self.free_again?(raw : DB::Connection) : Bool
    free = !Grant::Transaction.in_explicit_transaction? && !raw.grant_in_transaction?
    Grant::Transaction.clear_fiber_stack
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

  record Report, number_of_cases : Int32, list_of_failures : Array(String), broken : Set(Symbol)

  # Runs every case of at most *limit* moves on the connection *raw*.
  def self.walk(raw : DB::Connection, limit : Int32) : Report
    number_of_cases = 0
    failures = [] of String
    broken = Set(Symbol).new
    each_case(limit) do |moves, plan|
      number_of_cases += 1
      rules = broken_rules(raw, moves, plan)
      next if rules.empty?
      broken.concat(rules)
      failures << describe_failure(moves, rules) if failures.size < 10
    end
    Report.new(number_of_cases, failures, broken)
  end

  # The first case of at most *limit* moves in which the version with the fault of
  # *rule* breaks it, or `nil`.
  def self.first_failure(raw : DB::Connection, limit : Int32, rule : Symbol) : String?
    opener = BrokenConnection.new(raw, FAULTS[rule])
    failure = nil.as(String?)
    each_case(limit) do |moves, plan|
      next if failure
      rules = broken_rules(raw, moves, plan, opener)
      failure = describe_failure(moves, [rule]) if rules.includes?(rule)
    end
    failure
  end

  private def self.describe_failure(moves : Array(Move), rules : Array(Symbol)) : String
    "#{moves.join(", ")}: #{rules.map { |rule| RULES[rule] }.join(" ")}"
  end
end
