require "../../../src/grant/sqlite_engine"
require "./reference_library"
require "./sql_oracle"

# When an UPDATE or an INSERT reads the rows it works on, walked through every
# combination of what the statement and its table can be. The outcomes are
# worked out here from the cases themselves, by a model of three rows, and are
# held against C SQLite 3.51.0 too (row_timing_spec.cr), so they do not follow
# the code of Grant's engine.
module RowTimingWalk
  alias Query = Grant::SQLiteEngine::Query
  alias SQL = Grant::SQLiteEngine::SQL

  class LimitExceeded < Exception
  end

  # Bounds each pass by the larger of the two case sets and a 2 GB heap.
  def self.check_budget(steps : UInt16, heap_bytes : UInt64) : Nil
    raise LimitExceeded.new("row timing walk has no cases") if steps == 0
    raise LimitExceeded.new("row timing walk exceeds 384 cases") if steps > 384_u16
    raise LimitExceeded.new("row timing walk exceeds 2 GB") if heap_bytes > 2_000_000_000_u64
  end

  # The b-tree an UPDATE finds its rows through.
  enum Path : UInt8
    # The table's own.
    Table
    # An index whose column the SET list leaves alone.
    Index
    # An index whose column the SET list assigns.
    ChangedIndex
  end

  # One UPDATE of three rows. Each row's `log` becomes one more than the
  # highest one of the others, so it shows which rows were written before it
  # was computed, and in which order.
  record UpdateCase, without_rowid : Bool, joins : Bool, fires_trigger : Bool, checks_foreign_key : Bool,
    moves_keys : Bool, replaces : Bool, searches_with_subquery : Bool, path : Path do
    EACH = [false, true]

    def self.all : Array(UpdateCase)
      EACH.flat_map do |without_rowid|
        Indexable.cartesian_product(Array.new(6, EACH)).flat_map do |(joins, trigger, foreign_key, keys, replaces, subquery)|
          Path.values.map { |path| new(without_rowid, joins, trigger, foreign_key, keys, replaces, subquery, path) }
        end
      end
    end

    def schema : Array(String)
      list = ["PRAGMA foreign_keys = ON", "CREATE TABLE p (id INTEGER PRIMARY KEY)", "INSERT INTO p VALUES (1)",
              "CREATE TABLE f (x)", "INSERT INTO f VALUES (1)",
              "CREATE TABLE t (id INTEGER PRIMARY KEY, a, c, d, log NOT NULL, r REFERENCES p(id), n)#{without_rowid ? " WITHOUT ROWID" : ""}",
              "CREATE INDEX ta ON t (a)",
              # In the order of a the rows are 2, 3, 1. The last is never the
              # first of either order.
              "INSERT INTO t VALUES (1, 30, 1, 1, 0, 1, 1), (2, 10, 1, 1, 0, 1, 2), (3, 20, 1, -9223372036854775807 - 1, 0, 1, 3)"]
      list << "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN SELECT 1; END" if fires_trigger
      list
    end

    # The statement whose rows show when their values were computed.
    def statement : String
      update("(SELECT coalesce(max(o.log), 0) + 1 FROM t AS o WHERE o.n <> t.n)", "")
    end

    # The statement whose first row cannot be written, while the WHERE fails
    # for a later one: its error is the first failure met.
    def failing_statement : String
      update("NULL", " AND abs(t.d) > 0")
    end

    private def update(log : String, test : String) : String
      assignments = ["log = #{log}"]
      assignments << "a = t.a" if path.changed_index?
      assignments << "r = t.r" if checks_foreign_key
      assignments << "id = t.id + 100" if moves_keys
      "UPDATE #{replaces ? "OR REPLACE " : ""}t SET #{assignments.join(", ")}#{joins ? " FROM f" : ""} " \
      "WHERE #{path.table? ? "t.c" : "t.a"} > 0#{searches_with_subquery ? " AND (SELECT 1)" : ""}#{test}"
    end

    # Whether every row is found before the first is written.
    def finds_rows_first? : Bool
      joins || fires_trigger || checks_foreign_key || moves_keys || replaces || searches_with_subquery || path.changed_index?
    end

    # Whether nothing but the index the rows are found through decides, on a
    # WITHOUT ROWID table. C finds them through it; Grant reads such a table
    # through its key alone, which is left to issue #408.
    def decided_by_an_unread_index? : Bool
      without_rowid && !path.table? &&
        !(joins || fires_trigger || checks_foreign_key || moves_keys || replaces || searches_with_subquery)
    end

    # `log` of the rows 1, 2 and 3.
    def expected_rows : String
      return "1,1,1" if joins
      finds_rows_first? || path.table? ? "1,2,3" : "3,1,2"
    end

    def expected_error : String
      finds_rows_first? ? "integer overflow" : "NOT NULL constraint failed: t.log"
    end

    # The query whose one value is `expected_rows`.
    def reading_statement : String
      "SELECT group_concat(log) FROM (SELECT log FROM t ORDER BY n)"
    end

    def expected_facts : Query::UpdateFact
      facts = Query::UpdateFact::None
      facts |= Query::UpdateFact::ComputesFromJoin if joins
      facts |= Query::UpdateFact::FiresTrigger if fires_trigger
      facts |= Query::UpdateFact::NeedsForeignKeyWork if checks_foreign_key
      facts |= Query::UpdateFact::ChangesKey if moves_keys
      facts |= Query::UpdateFact::ReplacesRows if replaces
      facts |= Query::UpdateFact::WhereHasSubquery if searches_with_subquery
      # A row that moves to another key gets a new entry in every index.
      facts |= Query::UpdateFact::ChangesScannedIndex if path.changed_index? || (path.index? && moves_keys)
      facts
    end

    def to_s(io : IO) : Nil
      io << statement << (without_rowid ? " (WITHOUT ROWID" : " (rowid") << (fires_trigger ? ", with a trigger)" : ")")
    end
  end

  # One INSERT into t, whose `x` counts the rows of u, and of t when it reads
  # its own table, as they were when the source row was read.
  record InsertCase, without_rowid : Bool, gives_several_rows : Bool, fires_trigger : Bool, reads_target : Bool,
    changes_source : Bool do
    def self.all : Array(InsertCase)
      Indexable.cartesian_product(Array.new(5, UpdateCase::EACH)).map do |(without_rowid, several, trigger, reads_target, changes_source)|
        new(without_rowid, several, trigger, reads_target, changes_source)
      end
    end

    # The rows a REPLACE takes away, whose DELETE trigger removes the next
    # source row.
    def schema : Array(String)
      list = ["PRAGMA recursive_triggers = ON",
              "CREATE TABLE t (id INTEGER PRIMARY KEY, x NOT NULL)#{without_rowid ? " WITHOUT ROWID" : ""}",
              "CREATE TABLE s (k INTEGER PRIMARY KEY)", "CREATE TABLE u (a)",
              "INSERT INTO s VALUES (1), (2), (3), (4)", "INSERT INTO t VALUES (1, 90)"]
      list << "CREATE TRIGGER ti AFTER INSERT ON t BEGIN INSERT INTO u VALUES (1); END" if fires_trigger
      if changes_source
        list << "CREATE TRIGGER td AFTER DELETE ON t BEGIN INSERT INTO u VALUES (2); DELETE FROM s WHERE k = old.id + 1; END"
      end
      list
    end

    def statement : String
      return "INSERT OR REPLACE INTO t SELECT s.k, #{counted("s.k > 0")} FROM s" if gives_several_rows
      "INSERT OR REPLACE INTO t VALUES (1, #{counted("1")})"
    end

    # The second source row cannot be stored and the third cannot be read.
    def failing_statement : String
      return "INSERT INTO t VALUES (9, abs(-9223372036854775807 - 1) + #{counted("1")})" unless gives_several_rows
      failure = "CASE s.k WHEN 2 THEN NULL WHEN 3 THEN abs(-9223372036854775807 - 1) ELSE 1 END"
      "INSERT INTO t SELECT s.k + 10, #{failure} + #{counted("s.k > 0")} FROM s"
    end

    private def counted(test : String) : String
      own = reads_target ? " + (SELECT count(*) FROM t WHERE #{test})" : ""
      "(SELECT count(*) FROM u WHERE #{test})#{own}"
    end

    # Whether the whole source is read before the first row is stored.
    def stores_source_first? : Bool
      gives_several_rows && (fires_trigger || reads_target)
    end

    # The rows of t, by a model of the three tables.
    def expected_rows : String
      source = gives_several_rows ? [1, 2, 3, 4] : [1]
      target = {1 => 90_u8}
      count = 0_u8
      own = -> { reads_target ? target.size.to_u8 : 0_u8 }
      stored = source.map { |key| {key, own.call} } if stores_source_first?
      if stored
        stored.each { |key, value| target[key] = value }
      else
        while key = source.shift?
          value = count + own.call
          if target.has_key?(key) && changes_source
            count += 1_u8
            source.delete(key + 1)
          end
          target[key] = value
          count += 1_u8 if fires_trigger
        end
      end
      target.to_a.sort.map { |key, value| "#{key}:#{value}" }.join(",")
    end

    def expected_error : String
      return "integer overflow" if !gives_several_rows || stores_source_first?
      "NOT NULL constraint failed: t.x"
    end

    # The query whose one value is `expected_rows`.
    def reading_statement : String
      "SELECT group_concat(id || ':' || x) FROM (SELECT * FROM t ORDER BY id)"
    end

    def expected_facts : Query::InsertFact
      facts = Query::InsertFact::None
      facts |= Query::InsertFact::GivesSeveralRows if gives_several_rows
      facts |= Query::InsertFact::FiresTrigger if fires_trigger
      facts |= Query::InsertFact::SourceReadsTarget if reads_target
      facts |= Query::InsertFact::ChangesOtherTables if changes_source
      facts
    end

    def to_s(io : IO) : Nil
      io << statement << " (" << schema.skip(1).join("; ") << ")"
    end
  end

  # An in-memory database of Grant's engine.
  class Engine
    @session : Query::Session

    def initialize(list_of_statements : Array(String))
      pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
      @session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
      list_of_statements.each { |statement| @session.prepare(statement).step }
    end

    # The message *statement* fails with, or "none".
    def error_of(statement : String) : String
      @session.prepare(statement).step
      "none"
    rescue error : Grant::SQLiteEngine::SQLError
      error.message || ""
    end

    # The text of the one value *query* gives.
    def value_of(query : String) : String
      prepared = @session.prepare(query)
      prepared.step ? prepared.row.first.to_s : ""
    end

    # What the engine takes an UPDATE of t for, which it finds the rows of
    # through *path*.
    def update_facts(statement : String, path : Path) : Query::UpdateFact
      update = SQL::Parser.parse(statement)
      raise "expected UPDATE" unless update.is_a?(SQL::Update)
      table = @session.write_table("t") || raise "no table t"
      positions = update.assignments.flat_map(&.columns).map { |name| table.table_info.column_index(name.value) || -1 }
      changes = Query::UpdateChanges.new(@session, table, positions)
      root = path.table? ? nil : table.table_info.list_of_indexes.find!(&.entry.object_name.==("ta")).entry.root_page
      Query::RowTimingFacts.of_update(@session, table, update, Query::ConflictAction.from(update.conflict), changes, root)
    end

    def insert_facts(statement : String) : Query::InsertFact
      insert = SQL::Parser.parse(statement)
      raise "expected INSERT" unless insert.is_a?(SQL::Insert)
      table = @session.write_table("t") || raise "no table t"
      source = insert.source || raise "expected a source"
      compiler = Query::Compiler.new(@session)
      compiler.written_table = table.table_info
      compiler.compile(source)
      Query::RowTimingFacts.of_insert(@session, table, insert, compiler.reads_written_table?)
    end

    def close : Nil
      @session.database.close
    end
  end

  # An in-memory database of C SQLite.
  class Reference
    alias Lib = SQLiteSQLOracle::LibOracle

    @database : Lib::Database = SQLiteSQLOracle.open_memory

    def initialize(list_of_statements : Array(String))
      list_of_statements.each do |statement|
        error = error_of(statement)
        raise "#{statement}: #{error}" unless error == "none"
      end
    end

    def error_of(statement : String) : String
      status = Lib.exec(@database, statement, nil, nil, nil)
      status == 0 ? "none" : String.new(Lib.errmsg(@database))
    end

    def value_of(query : String) : String
      list_of_rows(query).first?.try(&.last?) || ""
    end

    # The rows of *query*, each value as text.
    def list_of_rows(query : String) : Array(Array(String))
      status = Lib.prepare_v2(@database, query, query.bytesize, out statement, nil)
      raise "#{query}: #{String.new(Lib.errmsg(@database))}" unless status == 0
      rows = [] of Array(String)
      begin
        while Lib.step(statement) == SQLiteSQLOracle::ROW
          rows << (0...Lib.column_count(statement)).map do |index|
            text = Lib.column_text(statement, index)
            text.null? ? "" : String.new(text)
          end
        end
      ensure
        Lib.finalize(statement)
      end
      rows
    end

    def close : Nil
      Lib.close_v2(@database)
    end
  end

  # The cases whose timing, decided by *list_of_rules* from the facts of the
  # case, is not the model's; each names *broken*, the rule left out.
  def self.list_of_undecided_updates(broken : Query::RowTimingRule(Query::UpdateFact)? = nil) : Array(String)
    list_of_rules = Query::RowTiming::UPDATE_RULES.reject { |rule| rule == broken }
    UpdateCase.all.compact_map do |item|
      timing = Query::UpdateTiming.for(item.expected_facts, 7_u32, list_of_rules)
      next if timing.order.is_a?(Query::KeyOrder) == item.finds_rows_first? && timing.values.in_the_first_pass? == item.joins
      "#{broken ? "Without \"#{broken.words}\"" : "By the rules"} #{timing.values}, #{timing.order}: #{item}"
    end
  end

  # `list_of_undecided_updates` for INSERT.
  def self.list_of_undecided_inserts(broken : Query::RowTimingRule(Query::InsertFact)? = nil) : Array(String)
    list_of_rules = Query::RowTiming::INSERT_RULES.reject { |rule| rule == broken }
    InsertCase.all.compact_map do |item|
      timing = Query::InsertTiming.for(item.expected_facts, list_of_rules)
      keeps_place = item.gives_several_rows && item.changes_source && !item.stores_source_first?
      next if timing.stores_source_first? == item.stores_source_first? && timing.keeps_place? == keeps_place
      "#{broken ? "Without \"#{broken.words}\"" : "By the rules"} #{timing}: #{item}"
    end
  end

  # What *side* stores and reports for *item*: the rows after its statement,
  # and the error of its failing statement, which leaves the table as it was.
  def self.outcome(side : Engine.class | Reference.class, item : UpdateCase | InsertCase) : {String, String}
    rows = with_database(side, item) do |database|
      error = database.error_of(item.statement)
      error == "none" ? database.value_of(item.reading_statement) : error
    end
    {rows, with_database(side, item, &.error_of(item.failing_statement))}
  end

  def self.with_database(side : Engine.class | Reference.class, item : UpdateCase | InsertCase, &)
    database = side.new(item.schema)
    begin
      yield database
    ensure
      database.close
    end
  end

  # The cases of *list* in which *side* does something else than the model.
  def self.list_of_faults(side : Engine.class | Reference.class, list : Array(UpdateCase) | Array(InsertCase)) : Array(String)
    steps = 0_u16
    check_budget(steps, GC.stats.heap_size) if list.empty?
    list.compact_map do |item|
      steps += 1_u16
      check_budget(steps, GC.stats.heap_size)
      expected = {item.expected_rows, item.expected_error}
      answer = outcome(side, item)
      check_budget(steps, GC.stats.heap_size)
      "#{expected} expected, but there is #{answer}: #{item}" unless answer == expected
    end
  end
end
