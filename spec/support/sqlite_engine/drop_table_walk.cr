require "./write_oracle"

# The one declaration, for the specs, of what DROP TABLE does to the rows, the
# triggers and the counts of the tables around the dropped one: the facts a
# DROP is made of, the rules in plain words, and the walk through every
# combination. `Expected` works the answers out from the rules alone. They were
# checked against C SQLite 3.51.0 independently of Grant's answers
# (drop_table_walk_spec.cr), so they do not follow the code of Grant's engine.
#
# p is the dropped table. c refers to p and g refers to c, or p refers to
# itself and g refers to p. One trigger, r, writes the id of its row to log and
# then does what its `Body` says.
module DropTableWalk
  # The ON DELETE action of the key that refers to p. A SET DEFAULT here sets
  # NULL, the default of a column that names none.
  enum Action : UInt8
    Cascade
    SetNull
    SetDefault

    def words : String
      to_s.underscore.tr("_", " ").upcase
    end
  end

  # How p stands to the other tables.
  enum Relation : UInt8
    # Another table refers to p.
    Parent
    # p refers to itself.
    Itself
    # p only refers to another table, k.
    OnlyAChild
    # The same, while a row of the table w waits for its parent.
    OnlyAChildWhileARowWaits

    def only_a_child? : Bool
      self >= OnlyAChild
    end
  end

  # The table the trigger is on.
  enum Place : UInt8
    Dropped
    Child
    Grandchild
  end

  # What the trigger does after it wrote to log.
  enum Body : UInt8
    Nothing
    # Writes to a table that is missing, so the trigger cannot compile.
    NamesAMissingTable
    RaisesAbort
    RaisesFail
    RaisesIgnore
    RaisesRollback
    # Does to the next row what fired the trigger.
    ChangesTheNextRow
  end

  # Where the tables and the trigger are.
  enum Home : UInt8
    Main
    Temp
    Attached
    # The tables are in main, the trigger is a TEMP one.
    MainWithTempTrigger

    def schema : String
      return "temp" if temp?
      attached? ? "aux" : "main"
    end
  end

  # The rows that are there. Each step adds to the one before.
  enum Rows : UInt8
    None
    Parents
    All

    # The steps that lead to these rows.
    def steps : Array(Rows)
      Rows.values.select { |step| step <= self }
    end
  end

  enum Start : UInt8
    Begin
    Savepoint
    Alone
  end

  # The rules, each with the sentence a report names it by.
  enum Rule : UInt8
    DroppedTableIsSilent
    ActionsFireTriggers
    BrokenTriggerRefuses
    RefusalKeepsCounts
    OrphanRefuses
    ErrorPutsRowsBack
    RollbackEndsTransaction
    FailKeepsRows
    IgnoreSkipsRow
    NoRecursion
    ChangesCountsOwnRows
    TotalCountsFinishedSteps
    KeysOffChangesNothing
    OnlyAChildCountsWhileARowWaits

    def sentence : String
      case self
      in .dropped_table_is_silent?               then "A row that DROP TABLE deletes itself fires no trigger."
      in .actions_fire_triggers?                 then "A row that an ON DELETE action or a trigger step changes fires the triggers of its table."
      in .broken_trigger_refuses?                then "A trigger that such a row can fire and that names a missing table refuses the DROP, with or without a row."
      in .refusal_keeps_counts?                  then "A DROP refused that way leaves changes() and total_changes() as they were."
      in .orphan_refuses?                        then "A row left without its parent refuses the DROP, unless its key is deferred and a transaction is open."
      in .error_puts_rows_back?                  then "A DROP that fails puts every row back and sets changes() to 0."
      in .rollback_ends_transaction?             then "RAISE(ROLLBACK) also ends the open transaction."
      in .fail_keeps_rows?                       then "RAISE(FAIL) keeps what was done so far, and changes() counts the rows of p that went."
      in .ignore_skips_row?                      then "RAISE(IGNORE) ends the work on one row: BEFORE, the row stays; AFTER, it is changed and counted."
      in .no_recursion?                          then "A trigger fires for its own step only with recursive_triggers on."
      in .changes_counts_own_rows?               then "changes() counts the rows of the dropped table that DROP TABLE deletes itself."
      in .total_counts_finished_steps?           then "total_changes() also counts the rows of each action and trigger step that finished, even when the DROP fails."
      in .keys_off_changes_nothing?              then "With foreign_keys off, no other table and no count changes."
      in .only_a_child_counts_while_a_row_waits? then "The rows of a table that only refers to others count when it has a deferred key and a row waits for its parent."
      end
    end
  end

  # The tables and the trigger of a case.
  record Layout, relation : Relation, action : Action, place : Place, before : Bool, body : Body, deferred : Bool,
    without_rowid : Bool, home : Home do
    # Every combination. The action and the place say nothing about a table
    # that is only a child, so it is walked with one of each.
    def self.all : Array(Layout)
      flags = [true, false]
      Relation.values.flat_map do |relation|
        list_of_actions = relation.only_a_child? ? [Action::Cascade] : Action.values
        list_of_places = relation.only_a_child? ? [Place::Dropped] : Place.values
        list_of_actions.flat_map do |action|
          list_of_places.cartesian_product(flags, Body.values, flags, flags, Home.values).map do |place, before, body, deferred, without_rowid, home|
            new(relation, action, place, before, body, deferred, without_rowid, home)
          end
        end
      end
    end

    # The table that refers to p.
    def child : String
      relation.itself? ? "p" : "c"
    end

    # The table the trigger is on, and the event it is for.
    def table : String
      return "p" if place.dropped?
      place.child? ? child : "g"
    end

    def deletes? : Bool
      place.dropped? || action.cascade?
    end

    def list_of_statements : Array(String)
      list = ["PRAGMA foreign_keys = ON"]
      list << "ATTACH ':memory:' AS aux" if home.attached?
      list << "CREATE TABLE main.mark(x)" << create("log(x)")
      list.concat(relation.only_a_child? ? tables_of_a_child : tables_of_a_parent)
      list << trigger
    end

    # The statements that add the rows of *rows* to those of the step before.
    def inserts(rows : Rows) : Array(String)
      return [] of String if rows.none?
      return ["INSERT INTO k VALUES (1), (2)", "INSERT INTO p VALUES (1, 1), (2, NULL)"] if relation.only_a_child?
      return ["INSERT INTO p VALUES #{relation.itself? ? "(1, NULL), (3, NULL)" : "(1, 1), (2, 2)"}"] if rows.parents?
      [relation.itself? ? "INSERT INTO p VALUES (2, 1)" : "INSERT INTO c VALUES (1, 1), (2, 2), (3, NULL)", "INSERT INTO g VALUES (1, 1), (2, NULL)"]
    end

    private def create(columns : String) : String
      "CREATE TABLE #{home.schema}.#{columns}"
    end

    private def options : {String, String}
      {deferred ? " DEFERRABLE INITIALLY DEFERRED" : "", without_rowid ? " WITHOUT ROWID" : ""}
    end

    private def tables_of_a_child : Array(String)
      timing, suffix = options
      [create("k(a INTEGER PRIMARY KEY)"), create("w(y REFERENCES k(a) DEFERRABLE INITIALLY DEFERRED)"),
       create("p(a INTEGER PRIMARY KEY, y REFERENCES k(a)#{timing})#{suffix}")]
    end

    private def tables_of_a_parent : Array(String)
      timing, suffix = options
      key = "y UNIQUE REFERENCES p(a) ON DELETE #{action.words}#{timing}"
      list = [create("p(a INTEGER PRIMARY KEY, #{relation.itself? ? key : "y"})#{suffix}")]
      list << create("c(a INTEGER PRIMARY KEY, #{key})#{suffix}") unless relation.itself?
      list << create("g(a INTEGER PRIMARY KEY, y REFERENCES #{child}(y) ON DELETE CASCADE ON UPDATE CASCADE#{timing})#{suffix}")
    end

    private def trigger : String
      name, target = home.main_with_temp_trigger? ? {"TEMP TRIGGER r", "main.#{table}"} : {"TRIGGER #{home.schema}.r", table}
      "CREATE #{name} #{before ? "BEFORE" : "AFTER"} #{deletes? ? "DELETE" : "UPDATE"} ON #{target} " \
      "BEGIN INSERT INTO log VALUES (old.a);#{step} END"
    end

    private def step : String
      case body
      in .nothing?               then ""
      in .names_a_missing_table? then " INSERT INTO gone VALUES (1);"
      in .raises_abort?          then " SELECT RAISE(ABORT, 'no');"
      in .raises_fail?           then " SELECT RAISE(FAIL, 'no');"
      in .raises_ignore?         then " SELECT RAISE(IGNORE);"
      in .raises_rollback?       then " SELECT RAISE(ROLLBACK, 'no');"
      in .changes_the_next_row?
        deletes? ? " DELETE FROM #{table} WHERE a = old.a + 1;" : " UPDATE #{table} SET y = NULL WHERE a = old.a + 1;"
      end
    end
  end

  # One DROP TABLE p, with the facts the rules speak of.
  record Case, layout : Layout, rows : Rows, start : Start, foreign_keys : Bool, recursive_triggers : Bool do
    # Every DROP that *layout* can meet: a row waits only in a transaction.
    # With foreign_keys off a DROP deletes no row, so the start and
    # recursive_triggers say nothing about it and are walked with one of each.
    def self.all(layout : Layout) : Array(Case)
      list_of_rows = layout.relation.only_a_child? ? [Rows::None, Rows::Parents] : Rows.values
      list_of_starts = layout.relation.only_a_child_while_a_row_waits? ? [Start::Begin, Start::Savepoint] : Start.values
      list_of_rows.flat_map do |rows|
        list = list_of_starts.cartesian_product([true, false]).map do |start, recursive|
          new(layout, rows, start, foreign_keys: true, recursive_triggers: recursive)
        end
        list << new(layout, rows, :begin, foreign_keys: false, recursive_triggers: true)
      end
    end

    def settings : Array(String)
      ["PRAGMA foreign_keys = #{foreign_keys ? "ON" : "OFF"}", "PRAGMA recursive_triggers = #{recursive_triggers ? "ON" : "OFF"}"]
    end

    # What runs before the DROP: the last statement sets changes() to 3.
    def opening : Array(String)
      list = [] of String
      list << (start.begin? ? "BEGIN" : "SAVEPOINT s") unless start.alone?
      list << "INSERT INTO w VALUES (9)" if layout.relation.only_a_child_while_a_row_waits?
      list << "INSERT INTO main.mark VALUES (1), (2), (3)"
    end

    def drop : String
      "DROP TABLE #{layout.home.schema}.p"
    end

    def to_s(io : IO) : Nil
      list = layout.list_of_statements.skip(1) + rows.steps.flat_map { |step| layout.inserts(step) }
      (list + settings + opening + [drop]).join(io, "; ")
    end
  end

  # What a DROP left behind: its error, changes(), how much it added to
  # total_changes(), whether a transaction is open, and the names, the rows and
  # the log, sorted.
  record Answer, error : String?, changes : UInt8, added : UInt8, is_open : Bool, list_of_rows : Array(String)

  class LimitExceeded < Exception
  end

  # Stops a cycle in the model or an oversized walk before the next step.
  def self.check_limits(steps : UInt8, heap_bytes : UInt64) : Nil
    raise LimitExceeded.new("DROP TABLE exceeded 64 steps in one case") if steps > 64_u8
    raise LimitExceeded.new("DROP TABLE walk exceeded 2 GB of heap") if heap_bytes > 2_000_000_000_u32
  end

  # The answer the rules give, worked out row by row in memory. *broken* is the
  # rule it does without.
  class Expected
    # A RAISE, or a table that is missing when the trigger fires.
    class Stop < Exception
      getter body : Body

      def initialize(@body : Body)
        super("the DROP stops")
      end
    end

    class Ignore < Exception
    end

    CONSTRAINT = "FOREIGN KEY constraint failed"

    @tables : Hash(String, Hash(Int64, Int64?))
    @log = [] of Int64
    @error : String? = nil
    # Up to three parents and two matching children per action, with at
    # most 64 steps. Row IDs retain SQLite's signed representation.
    @changes = 3_u8
    @added = 0_u8
    # The rows the step under way has changed.
    @count = 0_u8
    # The rows of p the DROP has deleted itself.
    @own = 0_u8
    @is_firing = false
    @is_open : Bool
    @has_mark = true
    @steps = 0_u8

    def initialize(@drop_case : Case, @broken : Rule? = nil)
      @layout = @drop_case.layout
      @is_open = !@drop_case.start.alone?
      @tables = rows_at_the_start
      drop
    end

    def answer : Answer
      Answer.new(@error, @changes, @added, @is_open, list_of_rows)
    end

    private def list_of_rows : Array(String)
      list = @tables.flat_map { |name, rows| rows.map { |id, reference| "#{name} #{id} #{reference}" } }
      @log.each_with_index { |id, position| list << "log #{position.to_u8 + 1_u8} #{id}" }
      list << "mark" if @has_mark
      list << "has p" if @tables.has_key?("p")
      list << "has r" if @tables.has_key?("p") || @layout.table != "p"
      list.sort
    end

    private def follows?(rule : Rule) : Bool
      rule != @broken
    end

    private def rows_at_the_start : Hash(String, Hash(Int64, Int64?))
      none = {} of Int64 => Int64?
      rows = @drop_case.rows
      return {"p" => rows.none? ? none : {1_i64 => 1_i64, 2_i64 => nil} of Int64 => Int64?} if @layout.relation.only_a_child?
      references = {1_i64 => 1_i64, 2_i64 => nil} of Int64 => Int64?
      grandchildren = rows.all? ? references : none
      if @layout.relation.itself?
        own = {1_i64 => nil, 2_i64 => 1_i64, 3_i64 => nil} of Int64 => Int64?
        own.delete(2_i64) unless rows.all?
        return {"p" => rows.none? ? none : own, "g" => grandchildren}
      end
      both = {1_i64 => 1_i64, 2_i64 => 2_i64} of Int64 => Int64?
      children = {1_i64 => 1_i64, 2_i64 => 2_i64, 3_i64 => nil} of Int64 => Int64?
      {"p" => rows.none? ? none : both, "c" => rows.all? ? children : none, "g" => grandchildren}
    end

    private def drop : Nil
      return drop_without_foreign_keys if !@drop_case.foreign_keys && follows?(Rule::KeysOffChangesNothing)
      return drop_only_a_child if @layout.relation.only_a_child?
      if @layout.body.names_a_missing_table? && a_row_can_fire_it? && follows?(Rule::BrokenTriggerRefuses)
        @error = missing_table
        @changes = 0_u8 unless follows?(Rule::RefusalKeepsCounts)
        return
      end
      saved = {@tables.transform_values(&.dup), @log.dup}
      begin
        delete_the_rows
        raise Stop.new(Body::Nothing) if an_orphan_refuses?
        @tables.delete("p")
        count_the_rows
      rescue error : Stop
        fail(error.body, saved)
      end
    end

    private def drop_without_foreign_keys : Nil
      @tables.delete("p")
    end

    private def drop_only_a_child : Nil
      waits = @layout.relation.only_a_child_while_a_row_waits? || !follows?(Rule::OnlyAChildCountsWhileARowWaits)
      if @layout.deferred
        @own = @tables["p"].size.to_u8 if waits
        count_the_rows
      end
      @tables.delete("p")
    end

    private def count_the_rows : Nil
      @changes = @own
      @changes += @added unless follows?(Rule::ChangesCountsOwnRows)
      @added += @own
    end

    # The trigger of p fires only for a row that p's own CASCADE deletes.
    private def a_row_can_fire_it? : Bool
      !@layout.place.dropped? || (@layout.relation.itself? && @layout.action.cascade?)
    end

    # The name as C writes it: a TEMP table or trigger looks in every schema.
    private def missing_table : String
      case @layout.home
      in .main?                           then "no such table: main.gone"
      in .attached?                       then "no such table: aux.gone"
      in .temp?, .main_with_temp_trigger? then "no such table: gone"
      end
    end

    private def fail(body : Body, saved : {Hash(String, Hash(Int64, Int64?)), Array(Int64)}) : Nil
      body = Body::Nothing if body.raises_fail? && an_orphan_refuses?
      @error = body.nothing? ? CONSTRAINT : body.names_a_missing_table? ? missing_table : "no"
      if body.raises_fail? && follows?(Rule::FailKeepsRows)
        count_the_rows
      else
        @tables, @log = saved if follows?(Rule::ErrorPutsRowsBack)
        @changes = 0_u8
        @is_open = @has_mark = false if body.raises_rollback? && @is_open && follows?(Rule::RollbackEndsTransaction)
      end
    end

    private def delete_the_rows : Nil
      @tables["p"].keys.sort!.each do |id|
        next unless @tables["p"].has_key?(id)
        fire("p", "DELETE", id) if @layout.before && !follows?(Rule::DroppedTableIsSilent)
        next unless @tables["p"].has_key?(id)
        reference = @tables["p"].delete(id)
        @own += 1_u8
        act("p", id, reference, is_deleted: true)
        fire("p", "DELETE", id) if !@layout.before && !follows?(Rule::DroppedTableIsSilent)
      rescue Ignore
      end
    end

    private def an_orphan_refuses? : Bool
      return false unless follows?(Rule::OrphanRefuses)
      return false if @layout.deferred && @is_open
      children = @tables[@layout.child].values
      children.any? { |reference| reference && !@tables["p"].has_key?(reference) } ||
        @tables["g"].values.any? { |reference| reference && !children.includes?(reference) }
    end

    # The actions of the keys that name *table*, for its row *id*, whose y was
    # *reference*: the newest table's key first.
    private def act(table : String, id : Int64, reference : Int64?, is_deleted : Bool) : Nil
      step { change("g", reference, is_deleted) } if table == @layout.child && reference
      step { change(@layout.child, id, @layout.action.cascade?) } if table == "p" && is_deleted
    end

    # Deletes the rows of *table* that refer to *reference*, or empties them.
    private def change(table : String, reference : Int64, deletes : Bool) : Nil
      list_of_ids = @tables[table].select { |_, value| value == reference }.keys.sort!
      list_of_ids.each { |id| change_row(table, id, deletes) }
    end

    private def change_row(table : String, id : Int64, deletes : Bool) : Nil
      event = deletes ? "DELETE" : "UPDATE"
      fire(table, event, id) if @layout.before
      return unless @tables[table].has_key?(id)
      reference = @tables[table][id]
      deletes ? @tables[table].delete(id) : (@tables[table][id] = nil)
      act(table, id, reference, is_deleted: deletes)
      @count += 1_u8
      fire(table, event, id) unless @layout.before
    rescue error : Ignore
      raise error unless follows?(Rule::IgnoreSkipsRow)
    end

    # An action or a trigger step, which adds its rows when it is done.
    private def step(& : ->) : Nil
      @steps += 1_u8
      DropTableWalk.check_limits(@steps, GC.stats.heap_size)
      outer = @count
      @count = 0_u8
      yield
      @added += @count if follows?(Rule::TotalCountsFinishedSteps)
      @count = outer
    end

    private def fire(table : String, event : String, id : Int64) : Nil
      return unless table == @layout.table && event == (@layout.deletes? ? "DELETE" : "UPDATE")
      return unless follows?(Rule::ActionsFireTriggers)
      return if @is_firing && !@drop_case.recursive_triggers && follows?(Rule::NoRecursion)
      raise Stop.new(@layout.body) if @layout.body.names_a_missing_table?
      outer = @is_firing
      @is_firing = true
      begin
        @log << id
        @added += 1_u8
        run_body(table, id)
      ensure
        @is_firing = outer
      end
    end

    private def run_body(table : String, id : Int64) : Nil
      case @layout.body
      when .raises_abort?, .raises_fail?, .raises_rollback? then raise Stop.new(@layout.body)
      when .raises_ignore?                                  then raise Ignore.new
      when .changes_the_next_row?
        step { change_row(table, id + 1, @layout.deletes?) if @tables[table].has_key?(id + 1) }
      end
    end
  end

  # An open in-memory database of Grant's engine or of C.
  abstract class Side
    # Runs *statement*; gives the message of its error.
    abstract def error_of(statement : String) : String?
    protected abstract def outcome(query : String) : SQLiteQueryOracle::Outcome
    abstract def changes : UInt8
    abstract def total_changes : UInt64
    abstract def in_transaction? : Bool
    abstract def close : Nil

    def run(statement : String) : Nil
      error_of(statement).try { |message| raise "#{statement}: #{message}" }
    end

    # Runs the DROP of *drop_case* and reads what it left.
    def answer(drop_case : Case) : Answer
      drop_case.settings.each { |statement| run(statement) }
      drop_case.opening.each { |statement| run(statement) }
      before = total_changes
      error = error_of(drop_case.drop)
      Answer.new(error, changes, (total_changes - before).to_u8, in_transaction?, rows_left(drop_case.layout))
    end

    private def rows(query : String) : Array(Array(Grant::SQLiteEngine::Value))
      result = outcome(query)
      result.error.try { |message| raise "#{query}: #{message}" }
      result.list_of_rows
    end

    private def rows_left(layout : Layout) : Array(String)
      schema = layout.home.schema
      list_of_schemas = layout.home.main_with_temp_trigger? ? ["main", "temp"] : [schema]
      list_of_names = list_of_schemas.flat_map do |name|
        rows("SELECT name FROM #{name}.sqlite_schema WHERE name IN ('p', 'r')").map(&.first.to_s)
      end
      list_of_tables = layout.relation.only_a_child? ? [] of String : ["g"]
      list_of_tables << "c" if layout.relation.parent?
      list_of_tables << "p" if list_of_names.includes?("p")
      query = String.build do |io|
        list_of_tables.each { |table| io << "SELECT '#{table}', a, y FROM #{schema}.#{table} UNION ALL " }
        io << "SELECT 'log', rowid, x FROM #{schema}.log UNION ALL SELECT DISTINCT 'mark', NULL, NULL FROM main.mark"
      end
      list = rows(query).map { |row| row.first == "mark" ? "mark" : row.join(" ") }
      (list + list_of_names.map { |name| "has #{name}" }).sort
    end
  end

  class Engine < Side
    @session : Grant::SQLiteEngine::Query::Session

    def initialize(list_of_statements : Array(String))
      pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
      @session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
      list_of_statements.each { |statement| run(statement) }
    end

    def error_of(statement : String) : String?
      query = @session.prepare(statement)
      while query.step
      end
    rescue error : Grant::SQLiteEngine::Error
      error.message
    end

    protected def outcome(query : String) : SQLiteQueryOracle::Outcome
      SQLiteQueryOracle.engine_query(@session, query)
    end

    def changes : UInt8
      @session.changes.to_u8
    end

    def total_changes : UInt64
      @session.total_changes.to_u64
    end

    def in_transaction? : Bool
      @session.in_transaction?
    end

    def close : Nil
      @session.database.close
    end
  end

  class Reference < Side
    @connection = SQLiteQueryOracle::Connection.new(":memory:")

    def initialize(list_of_statements : Array(String))
      list_of_statements.each { |statement| run(statement) }
    end

    def error_of(statement : String) : String?
      @connection.exec(statement)
    end

    protected def outcome(query : String) : SQLiteQueryOracle::Outcome
      @connection.query(query)
    end

    def changes : UInt8
      SQLiteWriteOracle::LibWriteOracle.changes64(@connection.handle).to_u8
    end

    def total_changes : UInt64
      SQLiteWriteOracle::LibWriteOracle.total_changes64(@connection.handle).to_u64
    end

    def in_transaction? : Bool
      SQLiteWriteOracle::LibWriteOracle.get_autocommit(@connection.handle) == 0
    end

    def close : Nil
      @connection.close
    end
  end

  # What *side* answers for every case of the layouts. The cases in a
  # transaction share a database, which a ROLLBACK brings back; each DROP that
  # runs alone has a database of its own.
  def self.answers(side : Side.class) : Array({Case, Answer})
    Layout.all.flat_map do |layout|
      DropTableWalk.check_limits(0_u8, GC.stats.heap_size)
      shared = side.new(layout.list_of_statements)
      begin
        added = Rows::None
        Case.all(layout).map do |drop_case|
          if drop_case.start.alone?
            next {drop_case, answer_alone(side, drop_case)}
          end
          if drop_case.rows != added
            shared.run("PRAGMA foreign_keys = ON")
            layout.inserts(drop_case.rows).each { |statement| shared.run(statement) }
            added = drop_case.rows
          end
          answer = shared.answer(drop_case)
          shared.run("ROLLBACK") if shared.in_transaction?
          {drop_case, answer}
        end
      ensure
        shared.close
      end
    end
  end

  private def self.answer_alone(side : Side.class, drop_case : Case) : Answer
    list_of_rows = drop_case.rows.steps.flat_map { |step| drop_case.layout.inserts(step) }
    database = side.new(drop_case.layout.list_of_statements + list_of_rows)
    begin
      database.answer(drop_case)
    ensure
      database.close
    end
  end

  # The answers that differ from those of the rules, at most *limit*, each
  # with what was expected. *broken* is the rule left out.
  def self.list_of_faults(list_of_answers : Array({Case, Answer}), broken : Rule? = nil, limit : UInt8 = 5_u8) : Array(String)
    list = [] of String
    list_of_answers.each do |drop_case, answer|
      break if list.size == limit
      expected = Expected.new(drop_case, broken).answer
      next if expected == answer
      list << "#{broken ? "Without \"#{broken.sentence}\"" : "By the rules"} #{expected} is expected, but there is #{answer}: #{drop_case}"
    end
    list
  end
end
