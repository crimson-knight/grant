require "../../spec_helper"
require "../../support/refused_statement"
require "./driver_transaction_note"

# Every way to nest crystal-db's transaction, Grant's own, one that is begun by
# hand, saves and raw writes on the connection that `with_connection` lends, with
# ends that the database refuses, up to a number of moves.
#
# The facts are the open blocks, the rows written in each and the transactions
# that are open. `Plan` changes them with plain arrays. It is written from what an
# app is promised (which rows, callbacks, records and errors), and asks Grant's
# rules nowhere, so that a wrong rule cannot excuse itself.
# `Run` makes the same moves on a database and compares the open transactions with
# its `Plan` after each one; `.broken_rules` compares the rest at the end.
module DriverTransactionWalk
  RULES = {
    stored:    "A row is stored exactly when every transaction around it ended normally. One in a savepoint that the database refuses to keep and to undo belongs to the transaction around it.",
    callbacks: "after_commit runs once for each stored save, after the outermost end, and after_rollback once for each undone save.",
    records:   "A record is new again exactly when its save was undone.",
    errors:    "An error that no block and no rescue took reaches the caller, and nothing else does.",
    free:      "After the outermost end the connection has no transaction and takes a new one.",
    left_open: "A transaction that was begun and never ended is undone when the block that lent its connection ends, and an error says so unless the block raises its own.",
    handles:   "After each move, exactly the transactions that have not ended are open, and Grant's list holds the savepoints among them, innermost last.",
    refused:   "An end that the database refuses raises the error of the statement that the app asked for.",
  }

  enum Move
    OpenDriver    # raw.transaction
    OpenOnDriver  # tx.transaction, directly inside a crystal-db block
    OpenGrant     # Model.transaction, which joins
    OpenGrantNew  # Model.transaction(requires_new: true)
    Forget        # raw.begin_transaction, which ends by hand or never
    Commit        # commit on the innermost of those
    Undo          # rollback on it
    RefuseCommit  # the database refuses the next COMMIT or RELEASE that is not a save's
    RefuseEnds    # it refuses the next end, and the ROLLBACK after a COMMIT or RELEASE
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

    # Whether the app gets a `DB::Transaction` for it.
    def with_handle? : Bool
      open_driver? || open_on_driver? || forget?
    end

    def rescued? : Bool
      value >= RescuedDriver.value
    end

    # The same signal without its rescue.
    def signal : Move
      rescued? ? Move.from_value(value - 3) : self
    end
  end

  # Those without a refusal and without an end by hand.
  MOVES_OF_BLOCKS = Move.values - [Move::Commit, Move::Undo, Move::RefuseCommit, Move::RefuseEnds]

  # Those that change which transactions are open.
  MOVES_OF_HANDLES = [
    Move::OpenDriver, Move::OpenGrantNew, Move::Forget, Move::Commit, Move::Undo,
    Move::RefuseCommit, Move::RefuseEnds, Move::Save, Move::End,
  ]

  class AppError < Exception
  end

  LEFT_OPEN = "A transaction opened with begin_transaction was still open when the block that lent its connection ended, so it was rolled back. End it with commit or rollback before the block ends."

  # What the app asked for, by the whole message of the database's refusal.
  REFUSALS = {
    "the database refused ROLLBACK" => Move::Undo,
    "the database refused COMMIT"   => Move::Commit,
    "the database refused RELEASE"  => Move::Commit,
  }

  # One open block: how it was opened, whether an end of its own undoes its rows,
  # the number of the first transaction opened in it, and the rows written in it so
  # far. After `Forget` it is the rest of the code around it, up to the end by hand,
  # an `End` or an error: a savepoint left open goes with the transaction around it,
  # and the outermost one with the lent connection.
  record Level, opened_by : Move, own_end : Bool, first_handle : UInt8, rows : Array(UInt8) = [] of UInt8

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
    # The transactions that are open now, numbered in the order they were opened.
    getter list_of_open = [] of UInt8
    getter number_of_handles : UInt8 = 0
    # What the app asked for, `Commit` or `Undo`, each time that was refused. The
    # app rescues that error right outside the block or the call.
    getter list_of_refused = [] of Move
    # `RefuseCommit` or `RefuseEnds` until the database has refused.
    getter refusing : Move?
    # Whether refusal leaves the server transaction open and requires a new connection.
    getter? loses_connection : Bool = false
    # Whether nothing ended the outermost transaction, which was begun by hand.
    getter? undone_by_the_lender : Bool = false

    def initialize
    end

    def initialize(
      @levels : Array(Level),
      @list_of_saves : Array(UInt8),
      @stored : Array(UInt8),
      @list_of_undone : Array(UInt8),
      @error : Move?,
      @left_open : Bool,
      @number_of_rows : UInt8,
      @list_of_open : Array(UInt8),
      @number_of_handles : UInt8,
      @list_of_refused : Array(Move),
      @refusing : Move?,
    )
    end

    def copy : Plan
      levels = @levels.map { |level| Level.new(level.opened_by, level.own_end, level.first_handle, level.rows.dup) }
      Plan.new(
        levels, @list_of_saves.dup, @stored.dup, @list_of_undone.dup, @error, @left_open, @number_of_rows,
        @list_of_open.dup, @number_of_handles, @list_of_refused.dup, @refusing
      )
    end

    def allows?(move : Move) : Bool
      if move.open_on_driver?
        !!@levels.last?.try { |level| level.opened_by.open_driver? || level.opened_by.open_on_driver? }
      elsif move.rescued?
        !@levels.empty? && !takes?(@levels.last, move.signal)
      elsif move.commit? || move.undo?
        !!@levels.last?.try(&.opened_by.forget?)
      elsif move.refuse_commit? || move.refuse_ends?
        !@levels.empty? && @refusing.nil?
      else
        move.open? || !@levels.empty?
      end
    end

    def make(move : Move) : Nil
      case move
      when .open?
        open(move)
      when .commit?, .undo?
        end_level(undone: move.undo?)
      when .refuse_commit?, .refuse_ends?
        @refusing = move
      when .save?, .write?
        @list_of_saves << @number_of_rows if move.save?
        @levels.last.rows << @number_of_rows
        @number_of_rows += 1
      when .end?
        level = @levels.last
        @left_open = forgotten?(level)
        if @left_open
          undo_at_the_lender
        elsif level.own_end
          end_level(undone: false)
        else
          leave(undone: false)
        end
      else
        raise_out(move.signal, move.rescued?)
      end
    end

    private def open(move : Move) : Nil
      # Inside another block these two end with that one.
      joins = !@levels.empty? && (move.open_grant? || move.forget?)
      @levels << Level.new(move, !joins, @number_of_handles)
      return unless move.with_handle?
      @list_of_open << @number_of_handles
      @number_of_handles += 1
    end

    private def raise_out(signal : Move, rescued : Bool) : Nil
      until @levels.empty?
        level = @levels.last
        if forgotten?(level)
          @left_open = rescued
          undo_at_the_lender
        elsif level.own_end
          outer_grant = @levels.size == 1 && level.opened_by.open_grant?
          if end_level(undone: true)
            # A real Grant block preserves an escaping exception over a failed
            # end. The rollback signal it consumes is no longer escaping.
            if outer_grant && !takes?(level, signal)
              @list_of_refused.pop
              @error = signal unless rescued
            end
            return
          end
        else
          leave(undone: false)
        end
        return if takes?(level, signal) || rescued
      end
      @error = signal
    end

    # Ends the innermost transaction or savepoint, and each one opened in it.
    # Returns whether the database refused what the app asked for.
    private def end_level(undone : Bool) : Bool
      first_handle = @levels.last.first_handle
      @list_of_open.reject!(&.>=(first_handle))
      refusing = @refusing
      if refusing.nil? || (undone && refusing.refuse_commit?)
        leave(undone)
        return false
      end

      @refusing = nil
      @list_of_refused << (undone ? Move::Undo : Move::Commit)
      # A transaction whose ROLLBACK was refused is still open on the server.
      @loses_connection = refusing.refuse_ends? if @levels.size == 1
      # A ROLLBACK follows a refused COMMIT. When it is refused as well, the rows of
      # a savepoint stay with the transaction around it.
      leave(undone: refusing.refuse_commit? || @levels.size == 1)
      true
    end

    private def undo_at_the_lender : Nil
      @undone_by_the_lender = true
      @loses_connection = !!@refusing.try(&.refuse_ends?)
      @list_of_open.clear
      leave(undone: true)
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
    free:      Fault::ForgetsWithoutRollback,
    left_open: Fault::GoesBackOpen,
    handles:   Fault::ListsAnEndedSavepoint,
    refused:   Fault::RaisesTheSecondRefusal,
  }

  enum Fault
    KeepsUndoneRows
    LosesCallbacks
    ForgetsRecords
    RaisesItsOwnError
    ForgetsWithoutRollback
    GoesBackOpen
    ListsAnEndedSavepoint
    RaisesTheSecondRefusal

    # Whether the end of `with_connection` finds nothing to undo.
    def lends_without_looking? : Bool
      forgets_without_rollback? || goes_back_open?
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
      return forget if @fault.forgets_without_rollback? && !@nested
      state.pending_callbacks.clear if @fault.loses_callbacks?
      @fault.lists_an_ended_savepoint? && @nested ? commit_and_list_again : @intact.commit
      close
    rescue error
      raise error unless @fault.raises_the_second_refusal?
      raise DB::Error.new("the database refused ROLLBACK")
    end

    # Clears each note that Grant has of the transaction, and sends nothing.
    private def forget : Nil
      state.close
      Grant::Transaction.clear_fiber_stack
      connection.grant_transaction_state = nil
      connection.grant_transaction_owner = nil
      connection.grant_leave_transaction
      close
    end

    private def commit_and_list_again : Nil
      list = state.manual_savepoints
      handle = list.last
      begin
        @intact.commit
      rescue error
        list << handle
        raise error
      end
    end

    def rollback : Nil
      return commit if @fault.forgets_without_rollback? || (@fault.keeps_undone_rows? && @nested)
      state.pending_callbacks.clear if @fault.loses_callbacks?
      state.list_of_record_rollback_actions.clear if @fault.forgets_records?
      @intact.rollback
      close
      raise AppError.new("the rollback's own") if @fault.raises_its_own_error?
    end

    def closed? : Bool
      @intact.closed?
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

  # Stands in for a database that refuses an end, see `RefusedStatement`.
  class RefusingDatabase
    property refusing : Move?

    def listen(& : -> T) : T forall T
      RefusedStatement.listen(->answer(String)) { yield }
    end

    # A save takes a savepoint of its own, which ends as it should: the refusal is
    # for the next end that the app asks for.
    def keeping_every_end(& : ->) : Nil
      refusing = @refusing
      @refusing = nil
      begin
        yield
      ensure
        @refusing = refusing
      end
    end

    private def answer(statement : String) : Nil
      return unless refusing = @refusing
      word = statement.split(' ').first
      if word.in?("COMMIT", "RELEASE")
        @refusing = nil if refusing.refuse_commit?
      elsif word == "ROLLBACK" && refusing.refuse_ends?
        @refusing = nil
      else
        return
      end
      raise DB::Error.new("the database refused #{word}")
    end
  end

  DATABASE = RefusingDatabase.new

  # Makes the moves of one case on the database, inside a `with_connection` of
  # its own.
  class Run
    getter list_of_records = {} of UInt8 => DriverTransactionNote
    getter error : Exception?
    # Whether an `after_commit` ran while a block was still open.
    getter? committed_early : Bool = false
    getter lent : DB::Connection?
    # What the app asked for each time that the database refused it.
    getter list_of_refused = [] of Move
    # Whether the open transactions and Grant's list were those of `Plan` after
    # every move.
    getter? handles_agree : Bool = true
    @plan = Plan.new
    @list_of_handles = [] of {DB::Transaction, Grant::Transaction::Handle}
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
        compare_handles unless @plan.left_open?
      end
    rescue error
      @error = error
    ensure
      DATABASE.refusing = nil
      compare_handles
    end

    private def lend(& : DB::Connection ->) : Nil
      adapter = DriverTransactionDatabase.adapter
      if @fault.try(&.lends_without_looking?)
        adapter.database.using_connection do |raw|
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
    # is what crystal-db yielded or `begin_transaction` returned.
    private def fill(transaction : DB::Transaction?, raw : DB::Connection, opener : DB::Connection | BrokenConnection) : Nil
      loop do
        move = next_move
        if move.open?
          open(move, transaction, raw, opener)
        elsif move.commit? || move.undo?
          begun = transaction || raise "no transaction was begun by hand"
          return move.commit? ? begun.commit : begun.rollback
        elsif move.refuse_commit? || move.refuse_ends?
          DATABASE.refusing = move
        elsif move.save?
          number = next_row
          DATABASE.keeping_every_end { @list_of_records[number] = DriverTransactionNote.create!(body: number.to_s) }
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

    # The app's `rescue` stands right outside the block, for an error of the
    # database and for the ones of the `Rescued` moves.
    private def open(move : Move, transaction : DB::Transaction?, raw : DB::Connection, opener : DB::Connection | BrokenConnection) : Nil
      open_block(move, transaction, raw, opener)
    rescue error
      if refused = REFUSALS[error.message]?
        @list_of_refused << refused
      elsif !@rescued
        raise error
      end
      @rescued = false
    end

    private def open_block(move : Move, transaction : DB::Transaction?, raw : DB::Connection, opener : DB::Connection | BrokenConnection) : Nil
      if move.open_driver?
        opener.transaction { |inner| fill(note(inner), raw, opener) }
      elsif move.open_on_driver? && transaction
        transaction.transaction { |inner| fill(note(inner), raw, opener) }
      elsif move.open_grant?
        DriverTransactionNote.transaction { fill(nil, raw, opener) }
      elsif move.forget?
        fill(note(opener.begin_transaction), raw, opener)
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
      compare_handles
      move = @moves[@position]
      @position += 1
      @plan.make(move)
      move
    end

    private def note(transaction : DB::Transaction) : DB::Transaction
      handle = Grant::Transaction.innermost_handle_for?(DriverTransactionDatabase.adapter) || raise "no transaction is open"
      @list_of_handles << {transaction, handle}
      transaction
    end

    private def compare_handles : Nil
      open = @plan.list_of_open
      # Number 0 is the transaction itself, unless `Model.transaction` opened that.
      savepoints = @moves.first.open_grant? ? open : open - [0_u8]
      # After the end of the transaction its own list is read, which is empty then.
      state = Grant::Transaction.current_state_for?(DriverTransactionDatabase.adapter) || @list_of_handles.first?.try(&.[1].state)
      listed = state.try(&.manual_savepoints) || [] of Grant::Transaction::Handle
      @handles_agree &&= listed.size == savepoints.size &&
                         savepoints.zip(listed).all? { |number, handle| handle.same?(@list_of_handles[number][1]) } &&
                         @list_of_handles.each_with_index.all? { |(transaction, handle), number|
                           transaction.closed? != open.includes?(number) && handle.open? == open.includes?(number)
                         }
    end

    private def next_row : UInt8
      @number_of_rows += 1
      @number_of_rows - 1
    end
  end

  # One outermost block after another, each with every continuation of at most
  # *limit* moves, from *list_of_moves*, that ends all its blocks.
  def self.each_case(limit : UInt8, list_of_moves : Array(Move), &block : Array(Move), Plan ->) : Nil
    {Move::OpenDriver, Move::OpenGrant, Move::Forget}.each { |move| extend_case([] of Move, Plan.new, move, limit, list_of_moves, block) }
  end

  private def self.extend_case(moves : Array(Move), plan : Plan, move : Move, limit : UInt8, list_of_moves : Array(Move), block : Array(Move), Plan ->) : Nil
    plan = plan.copy
    plan.make(move)
    moves.push(move)
    if plan.levels.empty?
      block.call(moves, plan)
    elsif moves.size < limit
      list_of_moves.each { |following| extend_case(moves, plan, following, limit, list_of_moves, block) if plan.allows?(following) }
    end
    moves.pop
  end

  # Runs one case and returns the names of the rules that it broke.
  def self.broken_rules(moves : Array(Move), plan : Plan, fault : Fault? = nil) : Array(Symbol)
    DriverTransactionNote.list_of_committed.clear
    DriverTransactionNote.list_of_rolled_back.clear
    run = Run.new(moves, fault)
    run.perform

    lent = run.lent || raise "no connection was lent"
    # Observe the actual session before any repair, even when Grant lost its note.
    free = !Grant::Transaction.in_explicit_transaction? && !lent.grant_in_transaction?
    free &&= plan.loses_connection? ? lent.closed? : clean_session?(lent)
    if !free && fault
      Grant::Transaction.clear_fiber_stack
      lent.close
    end
    if lent.closed? && CURRENT_ADAPTER == "sqlite"
      DriverTransactionNote.migrator.drop_and_create
    end
    stored = [] of UInt8
    DriverTransactionNote.with_connection do |raw|
      free &&= raw.same?(lent) != plan.loses_connection? && takes_a_new_one?(raw)
      stored = raw.query_all("SELECT body FROM driver_transaction_notes", as: String).map(&.to_u8).sort!
      raw.exec("DELETE FROM driver_transaction_notes")
    end

    broken = [] of Symbol
    broken << :stored unless stored == plan.stored.sort
    broken << :callbacks if run.committed_early? || !callbacks_match?(plan)
    broken << :records unless run.list_of_records.all? { |number, record| record.new_record? == !plan.stored.includes?(number) }
    broken << :errors unless error_matches?(run.error, plan)
    broken << :free unless free
    broken << :left_open unless !plan.undone_by_the_lender? || (stored.empty? && error_matches?(run.error, plan))
    broken << :handles unless run.handles_agree?
    broken << :refused unless run.list_of_refused == plan.list_of_refused
    broken
  end

  private def self.callbacks_match?(plan : Plan) : Bool
    DriverTransactionNote.list_of_committed == (plan.stored & plan.list_of_saves).sort.map(&.to_s) &&
      DriverTransactionNote.list_of_rolled_back == plan.list_of_undone.map(&.to_s)
  end

  private def self.error_matches?(error : Exception?, plan : Plan) : Bool
    return error.is_a?(Grant::Transaction::LeftOpenError) && error.message == LEFT_OPEN if plan.left_open?
    return error.nil? unless expected = plan.error
    return error.is_a?(DB::Rollback) && error.message.nil? if expected.driver_undo?
    return error.is_a?(Grant::Transaction::Rollback) && error.message.nil? if expected.grant_undo?
    error.is_a?(AppError) && error.message == "the app's own"
  end

  # Whether *raw* is open and its server says that it has no transaction. It only
  # looks, so it goes before anything that would repair the session.
  def self.clean_session?(raw : DB::Connection) : Bool
    !raw.closed? && DriverTransactionDatabase.adapter.server_transaction_state(raw).none?
  end

  private def self.takes_a_new_one?(raw : DB::Connection) : Bool
    raw.transaction { DriverTransactionDatabase.write_raw(raw, "-1") }
    raw.exec("DELETE FROM driver_transaction_notes WHERE body = '-1'").rows_affected == 1 && !raw.grant_in_transaction?
  end

  record Report, number_of_cases : UInt16, list_of_failures : Array(String)

  # Runs every case of at most *limit* moves from *list_of_moves*.
  def self.walk(limit : UInt8, list_of_moves : Array(Move) = Move.values) : Report
    number_of_cases = 0_u16
    failures = [] of String
    broken = Set(Symbol).new
    DATABASE.listen do
      each_case(limit, list_of_moves) do |moves, plan|
        number_of_cases += 1
        rules = broken_rules(moves, plan)
        next if rules.empty?
        # The first ten cases, and the first case of each rule after them.
        failures << describe_failure(moves, rules) if failures.size < 10 || !rules.all? { |rule| broken.includes?(rule) }
        broken.concat(rules)
      end
    end
    Report.new(number_of_cases, failures)
  end

  # The first case of at most *limit* moves in which the version with the fault of
  # *rule* breaks it, or `nil`.
  def self.first_failure(limit : UInt8, rule : Symbol) : String?
    failure = nil.as(String?)
    DATABASE.listen do
      each_case(limit, Move.values) do |moves, plan|
        next if failure
        rules = broken_rules(moves, plan, FAULTS[rule])
        failure = describe_failure(moves, [rule]) if rules.includes?(rule)
      end
    end
    failure
  end

  private def self.describe_failure(moves : Array(Move), rules : Array(Symbol)) : String
    "#{moves.join(", ")}: #{rules.map { |rule| RULES[rule] }.join(" ")}"
  end
end

# The rule at each boundary of a transaction, for every holder, note, move and
# answer of the server. The promises are written out here, without the table.
module DriverTransactionWalk
  private alias Rule = Grant::Transaction::ConnectionRule
  private alias Server = Grant::Transaction::ServerState

  # One question to the table, its answer, and whether it asked the server.
  record Boundary, holder : Rule::Holder, note : Rule::Note, move : Rule::Move, server : Server, action : Rule::Action, asked : Bool do
    # Whether a transaction is open that Grant knows of.
    def noted? : Bool
      note.grant? || note.driver?
    end

    def to_s(io : IO) : Nil
      io << "holder " << holder << ", note " << note << ", at " << move << ", server " << server << ": " << action
    end
  end

  BOUNDARY_RULES = {
    "Nobody begins on a connection where BEGIN is under way, or in a transaction that another fiber holds." => ->(at : Boundary) {
      !at.move.begin? || at.action.refuse? == (at.note.starting? || (at.noted? && !at.holder.current?))
    },
    "The fiber that holds the connection starts a transaction, or a savepoint of the open one." => ->(at : Boundary) {
      !at.move.begin? || !at.holder.current? || at.note.starting? || (at.noted? ? at.action.savepoint? : at.action.start?)
    },
    "On a connection that nobody lent, crystal-db begins its own transaction." => ->(at : Boundary) {
      at.action.driver? == (at.move.begin? && at.note.nothing? && !at.holder.current?)
    },
    "A connection goes back to the pool exactly when nothing is noted and its server has no transaction." => ->(at : Boundary) {
      at.action.pool? == (at.move.give_back? && at.note.nothing? && at.server.none?)
    },
    "A connection that comes back with a transaction of SQL text is closed." => ->(at : Boundary) {
      !(at.move.give_back? && at.note.nothing? && at.server.open?) || at.action.discard?
    },
    "A connection that comes back in an unknown state is closed with a warning." => ->(at : Boundary) {
      at.action.warn? == (at.move.give_back? && at.note.nothing? && at.server.unknown?)
    },
    "After a failed COMMIT, a transaction that is still open is rolled back." => ->(at : Boundary) {
      !at.move.commit? || at.note.starting? || at.action == {Rule::Action::Settle, Rule::Action::Undo, Rule::Action::Discard}[at.server.value]
    },
    "After a failed ROLLBACK, the connection stays only when its server has no transaction." => ->(at : Boundary) {
      !at.move.rollback? || at.note.starting? || at.action == {Rule::Action::Settle, Rule::Action::Discard, Rule::Action::Discard}[at.server.value]
    },
    "A transaction that is still open when its loan ends is undone, by closing the connection when its state is unknown." => ->(at : Boundary) {
      ends_with_the_loan = at.noted? && (at.move.end_loan? || at.move.give_back? || (at.move.end_tenant? && at.note.driver?))
      !ends_with_the_loan || (at.server.unknown? ? at.action.discard? : at.action.undo?)
    },
    "Only a transaction of Grant's `begin_transaction` goes on after the tenant block it began in." => ->(at : Boundary) {
      at.action.keep? == (at.move.end_tenant? && at.note.grant?)
    },
    "What a callback left open ends with the connection." => ->(at : Boundary) {
      !(at.move.after_callbacks? && at.noted?) || at.action.discard?
    },
    "While BEGIN is under way, every end closes the connection." => ->(at : Boundary) {
      at.move.begin? || !at.note.starting? || at.action.discard?
    },
    "The end of a block has nothing to do when nothing is noted." => ->(at : Boundary) {
      at.action.pass? == (at.note.nothing? && (at.move.end_loan? || at.move.end_tenant? || at.move.after_callbacks?))
    },
    "The server is asked only where its answer matters." => ->(at : Boundary) {
      matters = at.move.commit? || at.move.rollback? || at.move.give_back? || (at.noted? && at.move.end_loan?) || (at.note.driver? && at.move.end_tenant?)
      at.asked == (matters && !at.note.starting?)
    },
  }

  # Asks the table every question. Gives their number, and each answer that breaks
  # a rule, with that rule.
  def self.walk_boundaries : Tuple(UInt8, Array(String))
    number_of_questions = 0_u8
    broken = [] of String
    Rule::Holder.each do |holder|
      Rule::Note.each do |note|
        Rule::Move.each do |move|
          Server.each do |server|
            number_of_questions += 1
            asked = false
            action = Rule.decide(holder, note, move) do
              asked = true
              server
            end
            at = Boundary.new(holder, note, move, server, action, asked)
            BOUNDARY_RULES.each { |rule, holds| broken << "#{rule} #{at}" unless holds.call(at) }
          end
        end
      end
    end
    {number_of_questions, broken}
  end
end
