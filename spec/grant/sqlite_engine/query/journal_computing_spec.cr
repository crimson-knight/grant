require "spec"
require "../../../support/sqlite_engine/journal_comparison"

# Which parts of a query count toward the statement journal of the write that
# reads it (#696): `Computing.of` and `QueryPart#loads_columns?` for every
# input, and then whole statements for every expression in every place, each
# next to C SQLite 3.51.0.
private module JournalComputingFixture
  alias Coding = Grant::SQLiteEngine::Query::JournalCoding
  alias Use = Grant::SQLiteEngine::Query::QueryUse
  alias Part = Coding::QueryPart
  alias Computing = Coding::Computing

  # `o` loses its row in a trigger of `fired`, so a trigger on `o` has an OLD
  # row whose column g calls a function when it is loaded.
  SETUP = [
    "CREATE TABLE t (id INTEGER PRIMARY KEY, a, v)",
    "CREATE TABLE fired (id INTEGER PRIMARY KEY, a, v)",
    "CREATE TABLE o (a, g AS (abs(a)))",
    "CREATE TABLE s (a, b, g AS (abs(a)))",
    "CREATE TABLE u (c)",
    "CREATE TABLE w (a, h AS (a + 1))",
    "CREATE VIEW f AS SELECT a FROM u, s WHERE abs(a)",
    "INSERT INTO o (a) VALUES (1)",
    "INSERT INTO s (a, b) VALUES (1, 1), (2, 1), (3, 2)",
    "INSERT INTO u VALUES (1), (2)",
    # What an UPDATE or a DELETE changes: a table, and a view of it. Writing
    # a row computes its virtual columns, so `m` has none.
    "CREATE TABLE m (d, v)",
    "INSERT INTO m (d) VALUES (1), (2)",
    "CREATE VIEW n AS SELECT d, v FROM m",
    "CREATE TRIGGER n_update INSTEAD OF UPDATE ON n BEGIN INSERT INTO t (v) VALUES (new.v); END",
    "CREATE TRIGGER n_delete INSTEAD OF DELETE ON n BEGIN INSERT INTO t (v) VALUES (#{JournalComparison::LONG_VALUE}); END",
    "CREATE TRIGGER fired_insert AFTER INSERT ON fired BEGIN DELETE FROM o; END",
  ]

  # The whole query with an expression in each part, over groups when
  # *grouped_by*.
  def self.query(part : Part, expression : String, grouped_by : Bool = false, compared : Bool = false, columns : String = "1") : String
    group = grouped_by ? " GROUP BY b" : ""
    text = case part
           in Part::ResultColumns then "SELECT #{expression} FROM s#{group}"
           in Part::LaterRows     then "VALUES (1), (#{expression})"
           in Part::JoinTerms     then "SELECT #{columns} FROM s JOIN u ON #{expression}#{group}"
           in Part::Where         then "SELECT #{columns} FROM s WHERE #{expression}#{group}"
           in Part::GroupBy       then "SELECT #{columns} FROM s GROUP BY #{expression}"
           in Part::Having        then "SELECT #{columns} FROM s#{group} HAVING #{expression}"
           in Part::OrderBy       then "SELECT #{columns} FROM s#{group}"
           in Part::OneGroupOrder then "SELECT count(*) FROM s"
           end
    text += " UNION SELECT 1 FROM s" if compared
    part.order_by? || part.one_group_order? ? "#{text} ORDER BY #{expression}" : text
  end

  # A SELECT that uses the rows of *query* as *use* says.
  def self.step(use : Use, query : String) : String
    case use
    in Use::Rows      then "SELECT 1 FROM s WHERE a IN (#{query})"
    in Use::Value     then "SELECT (#{query})"
    in Use::Exists    then "SELECT EXISTS (#{query})"
    in Use::Discarded then query
    end
  end

  # What an expression needs for a function in it to count.
  LEAST_COMPUTING = {"abs(1)" => Computing::Everything, "sum(abs(a))" => Computing::Gathered, "old.g" => Computing::Names}

  # Yields both databases, and closes them.
  def self.with_databases(& : JournalComparison::Reference, JournalComparison::Engine ->) : Nil
    reference = JournalComparison::Reference.new(SETUP)
    engine = JournalComparison::Engine.new(SETUP)
    yield reference, engine
  ensure
    reference.try(&.close)
    engine.try(&.close)
  end

  # What a walk found.
  class Tally
    # How many statements C and Grant both answered.
    getter compared = 0_u16
    # How many of them Grant gives a journal that C leaves out, on purpose.
    getter counted_in_full = 0_u16
    getter list_of_differences = [] of String

    def add(text : String, reference_answer : Bool?, answer : Bool) : Nil
      return if reference_answer.nil?
      @compared += 1
      return if reference_answer == answer
      return @counted_in_full += 1 if answer && JournalComputingFixture.counted_in_full?(text)
      @list_of_differences << "#{text}: C #{reference_answer}, Grant #{answer}"
    end
  end

  # The forms where Grant counts everything C may compute (JournalCoding): an
  # aggregate that holds a query, the virtual column g of a table that C's
  # planner may join by an index of its own, and the arms that C 3.51.0 loses
  # when it joins an EXISTS to the query around it.
  def self.counted_in_full?(text : String) : Bool
    text.matches?(/count\((\(|a IN |EXISTS|coalesce\(EXISTS).*(SELECT|IN u|VALUES)|FILTER \(WHERE (\(|a IN |EXISTS)/) ||
      (text.matches?(/ s\.a( = c| IN \(c\))|c = s\.a|s\.a = 1|USING/) && text.matches?(/\bg\b|SELECT \*/)) ||
      text.matches?(/(WHERE|AND) EXISTS \(SELECT .* UNION /)
  end

  INSERT = "INSERT INTO t (a, v) SELECT %s, #{JournalComparison::LONG_VALUE} FROM s"
  FIRE   = "INSERT INTO fired (a, v) SELECT 1, #{JournalComparison::LONG_VALUE} FROM s"

  # The answers of C and of Grant for an INSERT that reads *expression*, or
  # that runs *step* in a trigger. C's is nil for a query it refuses.
  def self.answers(reference : JournalComparison::Reference, engine : JournalComparison::Engine, expression : String) : {Bool?, Bool}
    answers_of(reference, engine, INSERT.sub("%s", expression))
  end

  def self.answers_of(reference : JournalComparison::Reference, engine : JournalComparison::Engine, statement : String) : {Bool?, Bool}
    answer = reference.journal?(statement)
    {answer, !answer.nil? && engine.journal?(statement)}
  end

  def self.answers_in_trigger(reference : JournalComparison::Reference, engine : JournalComparison::Engine, step : String) : {Bool?, Bool}
    trigger = "CREATE TRIGGER o_delete AFTER DELETE ON o BEGIN #{step}; END"
    reference.run(trigger)
    answer = reference.journal?(FIRE)
    return {nil, false} if answer.nil?
    engine.run(trigger)
    {answer, engine.journal?(FIRE)}
  ensure
    reference.run("DROP TRIGGER IF EXISTS o_delete")
    engine.run("DROP TRIGGER IF EXISTS o_delete")
  end

  # Expressions that differ in what C computes of them once nobody reads the
  # result.
  EXPRESSIONS = [
    "1", "a", "g", "s.g", "abs(a)", "abs(1)", "a LIKE 'x'", "a ->> '$'", "CURRENT_TIME IS NULL", "coalesce(a, 1)", "coalesce(abs(a), 1)",
    "a IN (abs(1), 2)", "CASE a WHEN 1 THEN abs(b) END", "x", "x + 1", "(SELECT x)", "abs(x)",
    "count(*)", "sum(a)", "sum(g)", "sum(abs(a))", "abs(sum(a))", "sum(abs(1))", "count(*) FILTER (WHERE abs(a))", "sum(x)",
    "(SELECT c FROM u)", "(SELECT abs(c) FROM u)", "(SELECT 1 FROM u WHERE abs(c))", "(SELECT 1 FROM u WHERE s.g)", "(SELECT s.g FROM u)",
    "(SELECT sum(c) FROM u)", "(SELECT sum(abs(c)) FROM u)", "(SELECT sum(s.a) FROM u)", "(SELECT sum(abs(s.a)) FROM u)",
    "(SELECT sum(s.g) FROM u)", "(SELECT (SELECT sum(abs(s.a)) FROM u) FROM u AS k)",
    "(SELECT sum(c) FILTER (WHERE abs(s.a)) FROM u)", "(SELECT count(*) FILTER (WHERE abs(s.a)) FROM u)", "(SELECT sum(abs(1)) FROM u)",
    "(SELECT c FROM u ORDER BY abs(c))", "(SELECT count(*) FROM u ORDER BY abs(count(*)))",
    "EXISTS (SELECT abs(c) FROM u)", "EXISTS (SELECT c FROM u ORDER BY abs(c))", "EXISTS (SELECT 1 FROM u WHERE abs(c))",
    "EXISTS (SELECT s.g FROM u)", "EXISTS (SELECT sum(abs(c)) FROM u)", "EXISTS (SELECT 1 FROM u WHERE s.g)",
    "a IN (SELECT abs(c) FROM u)", "a IN (SELECT c FROM u ORDER BY abs(c))", "a IN u", "EXISTS (VALUES (abs(s.a)))",
  ]

  # Every place of an expression in a query; `x` is a result column's name.
  PLACES = [
    "SELECT %s FROM s", "SELECT DISTINCT %s FROM s", "SELECT ALL b, %s FROM s", "SELECT %s FROM s GROUP BY b", "SELECT %s, count(*) FROM s",
    "SELECT %s FROM s LIMIT 1", "SELECT *, %s FROM s", "SELECT *, %s FROM s GROUP BY b",
    "SELECT %s AS y FROM s WHERE y", "SELECT %s AS y FROM s WHERE EXISTS (SELECT y FROM u)", "SELECT %s AS y FROM s WHERE EXISTS (SELECT 1 FROM u WHERE y)",
    "SELECT %s AS y FROM s JOIN u ON y", "SELECT %s AS y FROM s GROUP BY y", "SELECT %s AS y FROM s GROUP BY b HAVING y",
    "SELECT %s AS y FROM s GROUP BY b HAVING sum(y)", "SELECT %s AS y FROM s ORDER BY y", "SELECT %s AS a FROM s WHERE a", "SELECT 1 AS y, %s AS y FROM s WHERE y",
    "SELECT %s AS c FROM s WHERE EXISTS (SELECT 1 FROM u WHERE c)", "SELECT %s AS q FROM (s JOIN u) WHERE q", "SELECT %s AS c FROM (s JOIN u) WHERE c",
    "SELECT %s AS y FROM s WHERE s.a = 1 AND rowid", "SELECT %s AS rowid FROM s WHERE rowid",
    "SELECT %s FROM s GROUP BY 1", "SELECT b, %s FROM s GROUP BY 2", "SELECT b, %s FROM s GROUP BY 1", "SELECT %s FROM s GROUP BY 1 COLLATE nocase",
    "SELECT %s FROM s GROUP BY +1", "SELECT %s FROM s GROUP BY 1 + 0",
    "SELECT abs(b) AS x FROM s WHERE %s", "SELECT b AS x FROM s WHERE %s", "SELECT g AS x FROM s WHERE %s", "SELECT abs(b) AS x FROM s JOIN u ON %s",
    "SELECT abs(b) AS x FROM s GROUP BY %s", "SELECT b AS x FROM s GROUP BY %s", "SELECT b AS x FROM s GROUP BY b HAVING %s", "SELECT count(*) AS x FROM s HAVING %s",
    "SELECT b AS x FROM s ORDER BY %s", "SELECT b AS x FROM s GROUP BY b ORDER BY %s", "SELECT count(*) AS x FROM s ORDER BY %s",
    "SELECT b AS x FROM s ORDER BY %s LIMIT 2", "SELECT DISTINCT b AS x FROM s ORDER BY %s",
    "SELECT count(%s) FROM s", "SELECT count(%s) FROM s GROUP BY b", "SELECT count(*) FILTER (WHERE %s) FROM s",
    "SELECT %s FROM u JOIN s ON s.a = c", "SELECT b FROM u JOIN s ON s.a = c ORDER BY %s", "SELECT *, %s FROM u, s WHERE c = s.a", "SELECT %s FROM u, s WHERE c < s.a",
    "SELECT %s FROM u JOIN s ON s.a IN (c)", "SELECT %s FROM u JOIN s ON s.a IN (c, 2)", "SELECT %s FROM (u JOIN s ON s.a = c)",
    "SELECT %s FROM fired JOIN s USING (a)", "SELECT %s FROM s WHERE s.a = 1", "SELECT %s FROM s WHERE EXISTS (SELECT 1 FROM u WHERE c = s.a)",
    "SELECT 1 FROM u WHERE EXISTS (SELECT %s FROM s WHERE s.a = c)", "SELECT 1 FROM u WHERE EXISTS (SELECT 1 FROM s WHERE s.a = c ORDER BY %s)",
    "SELECT 1 WHERE EXISTS (SELECT 1 FROM u) AND EXISTS (SELECT %s FROM s WHERE s.a = 1)", "SELECT 1 FROM u JOIN fired ON EXISTS (SELECT %s FROM s WHERE s.a = c)",
    "SELECT 1 FROM s LIMIT %s", "SELECT 1 FROM s LIMIT 1 OFFSET %s",
    "SELECT %s FROM s UNION SELECT 1", "SELECT 1 UNION SELECT %s FROM s", "SELECT %s FROM s INTERSECT SELECT 1", "SELECT %s FROM s EXCEPT SELECT 1",
    "SELECT %s FROM s UNION ALL SELECT 1", "SELECT 1 UNION ALL SELECT %s FROM s",
    "SELECT %s FROM s UNION ALL SELECT 1 UNION SELECT 2", "SELECT 1 UNION ALL SELECT %s FROM s UNION SELECT 2", "SELECT 1 UNION ALL SELECT 2 UNION SELECT %s FROM s",
    "SELECT %s FROM s UNION SELECT 1 UNION ALL SELECT 2", "SELECT 1 UNION SELECT %s FROM s UNION ALL SELECT 2", "SELECT 1 UNION SELECT 2 UNION ALL SELECT %s FROM s",
    "SELECT b FROM s UNION ALL SELECT 1 FROM s WHERE %s", "SELECT %s FROM s UNION ALL SELECT 1 ORDER BY 1",
    "SELECT 1 FROM s WHERE EXISTS (SELECT %s)", "SELECT 1 FROM s WHERE EXISTS (SELECT 1 ORDER BY %s)", "SELECT EXISTS (SELECT 1 FROM s WHERE %s)",
    "SELECT (SELECT %s) FROM s", "SELECT count(*), (SELECT %s) FROM s",
    "WITH q AS (SELECT %s FROM s) SELECT 1 FROM s", "WITH q AS (SELECT DISTINCT %s FROM s) SELECT 1 FROM q",
    "VALUES (%s)", "VALUES (1), (%s)", "VALUES (%s), (1)", "VALUES (1), (%s), (s.a)", "VALUES (s.a), (%s)", "VALUES (1), (2), (%s)", "VALUES (s.a), (1), (%s)", "VALUES (true), (%s)", "VALUES (1), (2), (s.a), (%s)",
    "SELECT 1 UNION ALL VALUES (%s)", "SELECT 1 UNION VALUES (%s)", "VALUES (%s) UNION ALL SELECT 1", "SELECT 1 UNION ALL VALUES (s.a), (%s)",
    "SELECT 1 UNION ALL VALUES (1), (2), (%s)", "VALUES (s.a), (%s) UNION ALL SELECT 1", "VALUES (s.a), (%s) UNION SELECT 1",
    "SELECT %s FROM s, (WITH q AS (SELECT 1 AS z) SELECT z FROM q)",
    "SELECT 1 UNION SELECT 2 UNION SELECT %s FROM s", "SELECT *, %s FROM m GROUP BY 3", "SELECT *, %s FROM u GROUP BY c",
    "SELECT %s AS c, c AS y FROM s WHERE y", "SELECT %s, (SELECT 1 FROM f) FROM s", "SELECT %s, count(*) FROM (VALUES (1)) AS k", "SELECT %s AS a FROM u WHERE EXISTS (SELECT h FROM w GROUP BY a)",
    "WITH q AS (SELECT c AS z) SELECT 1 FROM u WHERE (SELECT z FROM q) AND EXISTS (SELECT %s AS c FROM s WHERE (SELECT z FROM q))",
  ]

  # The writes that read a query without a SELECT around them, with how many
  # statements C takes, and how many of them Grant counts in full.
  WRITES = {
    "UPDATE m SET v = #{JournalComparison::LONG_VALUE} WHERE EXISTS (%s)"                       => {3730_u16, 14_u16},
    "UPDATE m SET v = #{JournalComparison::LONG_VALUE} FROM u WHERE m.d = u.c AND EXISTS (%s)"  => {3774_u16, 83_u16},
    "UPDATE m SET v = #{JournalComparison::LONG_VALUE}, d = EXISTS (%s) FROM u WHERE m.d = u.c" => {3933_u16, 14_u16},
    "UPDATE n SET v = #{JournalComparison::LONG_VALUE} WHERE EXISTS (%s)"                       => {3728_u16, 14_u16},
    "DELETE FROM n WHERE EXISTS (%s)"                                                           => {3728_u16, 14_u16},
  }

  # What holds the query, with how many statements C takes, and how many of
  # them Grant counts in full.
  WRAPS = {
    "EXISTS (%s)"                         => {4584_u16, 14_u16},
    "NOT EXISTS (%s)"                     => {4584_u16, 14_u16},
    "a IN (%s)"                           => {3932_u16, 4_u16},
    "(%s)"                                => {3942_u16, 4_u16},
    "b + (EXISTS (%s) AND 1)"             => {4584_u16, 14_u16},
    "coalesce(EXISTS (%s), 1)"            => {4584_u16, 14_u16},
    "(SELECT 1 FROM u WHERE EXISTS (%s))" => {4630_u16, 83_u16},
    "EXISTS (SELECT EXISTS (%s))"         => {4698_u16, 51_u16},
    "EXISTS (SELECT 1 WHERE EXISTS (%s))" => {4584_u16, 95_u16},
  }
end

private alias Fixture = JournalComputingFixture

# An example that compares *compared* statements with C and finds no
# difference, but for the *counted_in_full* that Grant counts on purpose.
private def next_to_c(description : String, compared : UInt16, counted_in_full : UInt16 = 0_u16,
                      &block : JournalComparison::Reference, JournalComparison::Engine, Fixture::Tally ->) : Nil
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason(description)
    return
  end
  it description do
    tally = Fixture::Tally.new
    Fixture.with_databases { |reference, engine| block.call(reference, engine, tally) }
    tally.list_of_differences.should eq([] of String)
    {tally.compared, tally.counted_in_full}.should eq({compared, counted_in_full})
  end
end

describe Grant::SQLiteEngine::Query::JournalCoding::Computing do
  describe "what C computes of a part of a query" do
    it "computes every part of a query whose rows are read" do
      Fixture::Part.each do |part|
        next if part.one_group_order?
        Fixture::Computing.of(part, Fixture::Use::Rows, false).should eq(Fixture::Computing::Everything)
      end
    end

    it "gathers the aggregates in the ORDER BY of one group" do
      Fixture::Computing.of(Fixture::Part::OneGroupOrder, Fixture::Use::Rows, false).should eq(Fixture::Computing::Gathered)
    end

    it "gathers the rows of a VALUES after the first for an EXISTS and a value" do
      {Fixture::Use::Exists, Fixture::Use::Value}.each do |use|
        Fixture::Computing.of(Fixture::Part::LaterRows, use, false).should eq(Fixture::Computing::Gathered)
      end
    end

    it "gathers the aggregates and columns of an EXISTS's result columns, which nothing compares" do
      Fixture::Computing.of(Fixture::Part::ResultColumns, Fixture::Use::Exists, false).should eq(Fixture::Computing::Gathered)
    end

    it "computes a result column of an EXISTS that an arm compares" do
      Fixture::Computing.of(Fixture::Part::ResultColumns, Fixture::Use::Exists, true).should eq(Fixture::Computing::Everything)
    end

    it "looks up the names of an EXISTS's ORDER BY and no more" do
      Fixture::Computing.of(Fixture::Part::OrderBy, Fixture::Use::Exists, false).should eq(Fixture::Computing::Names)
    end

    it "skips the ORDER BY of a trigger's step" do
      Fixture::Computing.of(Fixture::Part::OrderBy, Fixture::Use::Discarded, false).should eq(Fixture::Computing::Skipped)
    end

    next_to_c "answers as C does for every use, part and comparison", 284_u16 do |reference, engine, tally|
      Fixture::Use.each do |use|
        Fixture::Part.each do |part|
          {false, true}.each do |compared|
            level = Fixture::Computing.of(part, use, compared)
            Fixture::LEAST_COMPUTING.each do |expression, least|
              step = Fixture.step(use, Fixture.query(part, expression, grouped_by: true, compared: compared))
              answer, engine_answer = Fixture.answers_in_trigger(reference, engine, step)
              tally.add(step, answer, engine_answer)
              tally.add("#{level} for #{step}", answer, level >= least)
            end
          end
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::JournalCoding::QueryPart do
  # collar: none, both values of the flag for every part are compared with C below
  describe "#loads_columns?" do
    it "says yes for the result columns, and no for the WHERE" do
      Fixture::Part::ResultColumns.loads_columns?(false).should be_true
      Fixture::Part::Where.loads_columns?(true).should be_false
    end

    it "says no for an ORDER BY over one group" do
      Fixture::Part::OrderBy.loads_columns?(false).should be_false
    end

    it "says yes for an ORDER BY over the groups of a GROUP BY" do
      Fixture::Part::OrderBy.loads_columns?(true).should be_true
    end

    next_to_c "answers as C does for every part of a query over groups", 24_u16, 0_u16 do |reference, engine, tally|
      Fixture::Part.each do |part|
        {false, true}.each do |grouped_by|
          next if part.later_rows? || (part.group_by? && !grouped_by) || (part.one_group_order? && grouped_by)
          expression = "EXISTS (SELECT s.g FROM u AS k)"
          expression = "count(*) + #{expression}" if part.result_columns?
          query = Fixture.query(part, expression, grouped_by, columns: "count(*)")
          answer, engine_answer = Fixture.answers(reference, engine, "a IN (#{query})")
          tally.add(query, answer, engine_answer)
          tally.add("declared for #{query}", answer, part.loads_columns?(grouped_by))
        end
      end
    end
  end
end

describe "The journal of a statement for every expression in every place of a query" do
  Fixture::WRAPS.each do |wrap, (compared, counted_in_full)|
    next_to_c "agrees with C inside #{wrap.sub("%s", "...")}", compared, counted_in_full do |reference, engine, tally|
      Fixture::PLACES.each do |place|
        Fixture::EXPRESSIONS.each do |expression|
          value = wrap.sub("%s", place.sub("%s", expression))
          tally.add(value, *Fixture.answers(reference, engine, value))
        end
      end
    end
  end

  Fixture::WRITES.each do |write, (compared, counted_in_full)|
    next_to_c "agrees with C in #{write.sub(JournalComparison::LONG_VALUE, "'xxxx'").sub("%s", "...")}", compared, counted_in_full do |reference, engine, tally|
      Fixture::PLACES.each do |place|
        Fixture::EXPRESSIONS.each do |expression|
          statement = write.sub("%s", place.sub("%s", expression))
          tally.add(statement, *Fixture.answers_of(reference, engine, statement))
        end
      end
    end
  end

  next_to_c "agrees with C as a trigger's step", 8159_u16, 18_u16 do |reference, engine, tally|
    Fixture::PLACES.each do |place|
      (Fixture::EXPRESSIONS + ["old.g", "EXISTS (SELECT old.g)"]).each do |expression|
        {place.sub("%s", expression), "SELECT EXISTS (#{place.sub("%s", expression)})"}.each do |step|
          tally.add(step, *Fixture.answers_in_trigger(reference, engine, step))
        end
      end
    end
  end
end
