require "./column_rename_walk"

# The facts of RENAME COLUMN beside a join: which column the join compares and
# how, where the renamed table stands in the FROM, what it is wrapped in, and
# where the view or trigger writes the SELECT. The table `t(k, x)` has its
# column `x` renamed to `z`; `u` and `p` have both columns too.
#
# The rules, from sqlite3.c 3.55.0 (renameColumnJoinCheck):
# 1. A join compares the table on its right with the first one on its left that
#    has the column.
# 2. The rename is refused when one of the two is the renamed table itself.
# 3. A subquery, a CTE or a view is not the renamed table. It loses the name
#    unless it has a column list or an alias of its own.
module RenamedJoinWalk
  # What the rename answers.
  enum Outcome
    # C's error that names the join.
    Refused
    # C's error after the rename: a side of USING lost its column.
    Lost
    # C renames, and the join compares other columns from then on. Grant refuses.
    Changed
    # The names are replaced and the rows stay.
    Renamed
  end

  # *query* is the source with `{c}` for the renamed column; *keeps_the_name*:
  # its column is still called `x` afterward.
  record Source, name : String, query : String, with : String = "", stored : String? = nil,
    is_the_table : Bool = false, keeps_the_name : Bool = false, opposite : String = "p"

  LIST_OF_SOURCES = [
    Source.new("the table", "t AS a", is_the_table: true),
    Source.new("a subquery", "(SELECT k, {c} FROM t) AS a"),
    Source.new("a subquery in a subquery", "(SELECT * FROM (SELECT k, {c} FROM t)) AS a"),
    Source.new("a subquery with an alias", "(SELECT k, {c} AS x FROM t) AS a", keeps_the_name: true),
    Source.new("a CTE", "c AS a", with: "WITH c AS (SELECT k, {c} FROM t) "),
    Source.new("a CTE that reads another", "d AS a", with: "WITH c AS (SELECT k, {c} FROM t), d AS (SELECT * FROM c) "),
    Source.new("a CTE with column names", "c AS a", with: "WITH c(k, x) AS (SELECT k, {c} FROM t) ", keeps_the_name: true),
    Source.new("a view", "w AS a", stored: "CREATE VIEW w AS SELECT k, {c} FROM t"),
    Source.new("a view with column names", "w AS a", stored: "CREATE VIEW w(k, x) AS SELECT k, {c} FROM t", keeps_the_name: true),
  ]

  # Where the source `{s}` stands. The join under test is `{j} p`, or `{j} {s}`.
  enum Side
    Right
    FirstOnTheLeft
    SecondOnTheLeft
    OnlyOnTheLeft

    def text : String
      case self
      in .right?              then "u {j} {s}"
      in .first_on_the_left?  then "{s} JOIN u ON 1 {j} p"
      in .second_on_the_left? then "u JOIN {s} ON 1 {j} p"
      in .only_on_the_left?   then "{s} {j} p"
      end
    end

    def compared? : Bool
      !second_on_the_left?
    end
  end

  enum Join
    Using
    Natural
    UsingAnotherColumn

    # The words around the joined source `s`.
    def text(source : String) : String
      case self
      in .using?                then "JOIN #{source} USING(x)"
      in .natural?              then "NATURAL JOIN #{source}"
      in .using_another_column? then "JOIN #{source} USING(k)"
      end
    end
  end

  # Where the SELECT `{q}` is written; *trigger* names the statement in errors.
  record Place, name : String, statement : String, trigger : Bool = false

  LIST_OF_PLACES = [
    Place.new("a view", "CREATE VIEW v AS {q}"),
    Place.new("a scalar subquery", "CREATE VIEW v AS SELECT ({q}) + 1 AS n"),
    Place.new("a subquery of WHERE", "CREATE VIEW v AS SELECT k FROM p WHERE k <= ({q})"),
    Place.new("a FROM subquery", "CREATE VIEW v AS SELECT * FROM ({q})"),
    Place.new("a CTE", "CREATE VIEW v AS WITH q AS ({q}) SELECT * FROM q"),
    Place.new("the first SELECT of a compound", "CREATE VIEW v AS {q} UNION ALL SELECT 9"),
    Place.new("the last SELECT of a compound", "CREATE VIEW v AS SELECT * FROM (SELECT 9 AS n UNION ALL SELECT * FROM ({q}))"),
    Place.new("a trigger's SELECT", "CREATE TRIGGER v AFTER INSERT ON log BEGIN {q}; END", trigger: true),
    Place.new("a trigger's INSERT", "CREATE TRIGGER v AFTER INSERT ON log BEGIN INSERT INTO seen {q}; END", trigger: true),
    Place.new("a trigger's SET", "CREATE TRIGGER v AFTER INSERT ON log BEGIN UPDATE seen SET n = ({q}); END", trigger: true),
    Place.new("a trigger's WHEN", "CREATE TRIGGER v AFTER INSERT ON log WHEN 1 < ({q}) BEGIN INSERT INTO seen VALUES (7); END", trigger: true),
  ]

  TABLES = ["CREATE TABLE t(k, x)", "CREATE TABLE u(k, x)", "CREATE TABLE p(k, x)", "CREATE TABLE log(n)", "CREATE TABLE seen(n)",
            "INSERT INTO t VALUES (1, 1), (2, 2), (3, 4)", "INSERT INTO u VALUES (1, 1), (2, 3), (3, 4)", "INSERT INTO p VALUES (1, 1), (2, 2), (3, 3)",
            "INSERT INTO seen VALUES (0)"]
  RENAME = "ALTER TABLE t RENAME COLUMN x TO z"

  # The error of the rename, the texts stored after it, and the rows before and
  # after it.
  record Answer, error : String?, list_of_texts : Array(String), rows_before : Array(String), rows_after : Array(String)

  record Case, source : Source, side : Side, join : Join, place : Place do
    def outcome : Outcome
      return Outcome::Renamed if join.using_another_column? || !side.compared? || source.keeps_the_name
      return Outcome::Refused if source.is_the_table
      return Outcome::Lost if join.using? && !side.first_on_the_left?
      Outcome::Changed
    end

    # C's error, nil where C renames.
    def error_of_c : String?
      type = place.trigger ? "trigger" : "view"
      case outcome
      when .refused?
        reason = join.natural? ? "participates in a NATURAL JOIN" : "appears in a USING clause"
        where = place.trigger ? "within TRIGGER" : (join.natural? ? "in VIEW" : "of VIEW")
        "cannot rename x because it #{reason} #{where} v"
      when .lost? then "error in #{type} v after rename: cannot join using column x - column not present in both tables"
      end
    end

    def error_of_grant : String?
      return error_of_c unless outcome.changed?
      "unsupported SQL: RENAME COLUMN x TO z, which changes what a name means in #{place.trigger ? "trigger" : "view"} v"
    end

    def list_of_texts(column : String) : Array(String)
      from = side.text.gsub(/\{j\} (\{s\}|p)/) { join.text($1 == "p" ? source.opposite : $1) }.gsub("{s}", source.query)
      query = "#{source.with}SELECT count(*) AS n FROM #{from}"
      [source.stored, place.statement.gsub("{q}", query)].compact.map(&.gsub("{c}", column))
    end

    def answer(&run : ColumnRenameWalk::Run) : Answer
      (TABLES + list_of_texts("x")).each { |sql| rows(run, sql) }
      before = reading(run)
      failed = run.call(RENAME).as?(ColumnRenameWalk::Failure)
      stored = rows(run, "SELECT sql FROM sqlite_schema WHERE type IN ('view', 'trigger') ORDER BY rowid")
      table = rows(run, "SELECT sql FROM sqlite_schema WHERE type = 'table' AND name = 't'")
      expected = failed ? "CREATE TABLE t(k, x)" : "CREATE TABLE t(k, z)"
      raise "stored table: #{table}" unless table == [[expected].inspect]
      Answer.new(failed.try(&.message), stored.map(&.[2..-3]), before, reading(run))
    end

    # What the view gives, or what the trigger writes.
    private def reading(run : ColumnRenameWalk::Run) : Array(String)
      return rows(run, "SELECT * FROM v") unless place.trigger
      rows(run, "SAVEPOINT reading")
      rows(run, "INSERT INTO log VALUES (1)")
      written = rows(run, "SELECT * FROM seen")
      rows(run, "ROLLBACK TO reading")
      rows(run, "RELEASE reading")
      written
    end

    private def rows(run : ColumnRenameWalk::Run, sql : String) : Array(String)
      answer = run.call(sql)
      raise "#{sql}: #{answer.message}" if answer.is_a?(ColumnRenameWalk::Failure)
      answer
    end
  end

  def self.each_case(& : Case ->) : Nil
    LIST_OF_SOURCES.each do |source|
      Side.each { |side| Join.each { |join| LIST_OF_PLACES.each { |place| yield Case.new(source, side, join, place) } } }
    end
    {Join::Using, Join::UsingAnotherColumn}.each do |join|
      column = join.using? ? "x" : "k"
      query = "SELECT #{column} FROM u"
      [Source.new("opposite a subquery", "t", is_the_table: true, opposite: "(#{query}) AS b"),
       Source.new("opposite a CTE", "t", with: "WITH b AS (#{query}) ", is_the_table: true, opposite: "b"),
       Source.new("opposite a view", "t", stored: "CREATE VIEW b AS #{query}", is_the_table: true, opposite: "b")].each do |source|
        yield Case.new(source, Side::OnlyOnTheLeft, join, LIST_OF_PLACES.first)
      end
    end
  end

  # The rules, in words, that *answer* breaks for *facts*. *error* is the one the
  # engine has to give.
  def self.broken_by(facts : Case, answer : Answer, error : String?) : Array(String)
    list_of_rules = [] of String
    if answer.error != error
      list_of_rules << case facts.outcome
      in .refused? then "A join that compares the renamed column stops the rename, and the error names it"
      in .lost?    then "A join that loses its column stops the rename"
      in .changed? then "A join that would compare other columns is not passed over"
      in .renamed? then "A join of other columns does not stop the rename"
      end
    end
    if facts.source.opposite != "p"
      expected = facts.join.using? ? ["[2]"] : ["[3]"]
      list_of_rules << "The view counts exactly the matching rows" unless answer.rows_before == expected && answer.rows_after == expected
    end
    column = answer.error ? "x" : "z"
    list_of_rules << "A renamed column has its new name everywhere, and a refused one its old name" unless answer.list_of_texts == facts.list_of_texts(column)
    unless answer.rows_before == answer.rows_after || (answer.error.nil? && facts.outcome.changed?)
      list_of_rules << "Views read and triggers write the same rows as before"
    end
    list_of_rules
  end
end
