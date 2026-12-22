require "./foreign_key_workload"
require "./replace_differential"
require "./self_reference_workload"

# Generates workloads that mix REPLACE with DELETE triggers and foreign key
# actions, for `ReplaceDifferential.run`: a table with up to four unique keys
# (rowid or WITHOUT ROWID, partial and expression indexes, conflict clauses),
# a child table with actions, triggers on both that write the table, and
# statements on their own, in transactions and in savepoints.
#
# Every value is drawn from a small range, so most writes conflict. A trigger
# stops writing after LOG_LIMIT log rows, so no recursion runs away.
class ReplaceWorkload
  LOG_LIMIT = 12

  # The workload of *seed*, the same on every machine.
  def self.statements(seed : UInt64) : Array(String)
    new(Random::PCG32.new(seed)).statements
  end

  # A workload of *seed* aimed at an UPDATE whose REPLACE changes the row it
  # updates. One row is the favorite of its UPDATEs, triggers and references,
  # so they meet: rows of t refer to each other, so a cascade can delete that row,
  # and the triggers move or take the keys of a row in two statements. Every
  # key has its own conflict clause, and an UPDATE often names only one. Half of
  # the WITHOUT ROWID tables have a PRIMARY KEY of two columns.
  #
  # In a third of them t has expressions that fail for the text `{bad`, in an
  # index, a partial index's WHERE or a CHECK, and some writes give it.
  def self.focused(seed : UInt64) : Array(String)
    new(Random::PCG32.new(seed)).focused
  end

  # A workload of *seed* of INSERTs with ON CONFLICT clauses into a table whose
  # keys each have a conflict clause of their own, with and without DELETE
  # triggers and foreign key actions: a REPLACE can then delete a row before
  # another key skips or fails the new one.
  def self.upserts(seed : UInt64) : Array(String)
    new(Random::PCG32.new(seed)).upserts
  end

  # A workload of *seed* like `statements` whose t has two child tables with keys
  # of their own, created in either order, and whose triggers on them can end
  # with RAISE(IGNORE): the rest of the row's work in one child table is then left
  # out, and the other rows and the other table still have theirs to do (#375).
  def self.cascades(seed : UInt64) : Array(String)
    workload = new(Random::PCG32.new(seed))
    workload.has_two_children = true
    workload.statements
  end

  # The kinds of workload by the name the script takes.
  def self.of_kind(kind : String, seed : UInt64) : Array(String)
    case kind
    when "mixed"    then statements(seed)
    when "focused"  then focused(seed)
    when "upserts"  then upserts(seed)
    when "cascades" then cascades(seed)
    when "children" then ForeignKeyWorkload.statements(seed)
    when "selfrefs" then SelfReferenceWorkload.statements(seed)
    else                 raise ArgumentError.new("no workload is called #{kind}")
    end
  end

  # The shortest list the reducer finds that still differs in the same way
  # (`kind_of_difference`): it leaves out runs of statements, halving their
  # length, until none can go. total_changes() is left out
  # (`ReplaceDifferential.check`).
  def self.reduced(list_of_statements : Array(String)) : Array(String)
    kept = list_of_statements
    kind = kind_of_difference(kept)
    length = kept.size // 2
    while length > 0
      start = 0
      while start < kept.size
        shorter = kept[0, start] + (kept[start + length..]? || [] of String)
        if kind_of_difference(shorter) == kind
          kept = shorter
        else
          start += length
        end
      end
      length //= 2
    end
    kept
  end

  # The first line of the difference, with both errors; a list that lost its
  # CREATE TABLE fails with others. Nil when there is no difference.
  private def self.kind_of_difference(list_of_statements : Array(String)) : String?
    ReplaceDifferential.run(list_of_statements, compares_total_changes: false).difference.try(&.each_line.first)
  end

  @without_rowid : Bool
  @key : String
  @favorite : UInt8 = 1_u8
  @has_failing_expressions = false
  # Whether t has the child table e beside c, for `cascades`.
  protected setter has_two_children = false

  def initialize(@random : Random::PCG32)
    @without_rowid = @random.rand(3) == 0
    @key = @random.rand(4) == 0 ? "a" : "id"
  end

  def statements : Array(String)
    list = ["PRAGMA recursive_triggers = #{switch(70)}", "PRAGMA foreign_keys = #{switch(@has_two_children ? 95 : 65)}"]
    list << "CREATE TABLE log(x)" << table
    list.concat(@has_two_children ? [child, child("e")].shuffle(@random) : [child])
    list.concat(indexes)
    list << "INSERT OR IGNORE INTO t(id, a, b, d) VALUES (1, 1, 1, 1), (2, 2, 2, 2), (3, 3, 3, 3), (4, 4, 4, NULL)"
    list << "INSERT INTO c VALUES (1, 1), (2, 2), (3, 3)"
    list << "INSERT INTO e VALUES (1, 1), (2, 2), (1, 3), (3, 4)" << "INSERT INTO c VALUES (1, 4), (2, 5)" if @has_two_children
    (1 + @random.rand(3)).times { |number| list << trigger(number) }
    (4 + @random.rand(8)).times { list.concat(step) }
    list
  end

  def focused : Array(String)
    @favorite = 1_u8 + @random.rand(4).to_u8
    list = ["PRAGMA recursive_triggers = #{switch(40)}", "PRAGMA foreign_keys = #{switch(90)}", "CREATE TABLE log(x)"]
    @has_failing_expressions = @random.rand(3) == 0
    list << focused_table
    list << "CREATE TABLE c(x REFERENCES t(#{["a", "a", "b"].sample(@random)}) ON DELETE #{focused_action}, y)"
    list.concat(focused_indexes) if @has_failing_expressions
    list << "INSERT INTO t(id, a, b, d) VALUES (1, 1, 1, NULL), (2, 2, 2, NULL), (3, 3, 3, NULL), (4, 4, 4, NULL)"
    list << "UPDATE t SET d = #{other_row} WHERE id = #{@favorite}" << "UPDATE t SET d = #{other_row} WHERE id = #{other_row}"
    list << "INSERT INTO c VALUES (1, 1), (2, 2), (3, 3), (4, 4)"
    (1 + @random.rand(2)).times { |number| list << focused_trigger(number) }
    (3 + @random.rand(5)).times { list.concat(@random.rand(4) == 0 ? ["BEGIN", focused_write, focused_write, "COMMIT"] : [focused_write]) }
    list
  end

  def upserts : Array(String)
    fires = @random.rand(2) == 0
    list = ["PRAGMA recursive_triggers = #{fires ? switch(70) : "OFF"}", "PRAGMA foreign_keys = #{fires ? switch(60) : "OFF"}", "CREATE TABLE log(x)"]
    # Mostly a rowid that REPLACEs, for its order among the other keys.
    primary = @random.rand(4) > 0 ? " ON CONFLICT REPLACE" : upsert_action
    list << "CREATE TABLE t(id INTEGER PRIMARY KEY#{primary}, a UNIQUE#{upsert_action}, b UNIQUE#{upsert_action}, d UNIQUE#{upsert_action})#{" WITHOUT ROWID" if @without_rowid}"
    list << "CREATE TABLE c(x REFERENCES t(#{@key}) ON DELETE #{action}, y)"
    list << "CREATE UNIQUE INDEX partial_b ON t(b) WHERE d > 2" if @random.rand(6) == 0
    list << "CREATE INDEX plain_d ON t(d)" if @random.rand(6) == 0
    list << "INSERT INTO t(id, a, b, d) VALUES (1, 1, 1, 1), (2, 2, 2, 2), (3, 3, 3, 3), (4, 4, 4, NULL)" << "INSERT INTO c VALUES (1, 1), (2, 2)"
    list << trigger(0) if fires
    (3 + @random.rand(5)).times do
      list.concat(@random.rand(3) == 0 ? ["BEGIN", upsert, upsert, ["COMMIT", "COMMIT", "ROLLBACK"].sample(@random)] : [upsert])
    end
    list
  end

  private def upsert_action : String
    ["", " ON CONFLICT IGNORE", " ON CONFLICT IGNORE", " ON CONFLICT FAIL", " ON CONFLICT ABORT", " ON CONFLICT ROLLBACK", " ON CONFLICT REPLACE"].sample(@random)
  end

  # An INSERT of one to three rows whose keys are others' keys or new ones,
  # with up to three ON CONFLICT clauses.
  private def upsert : String
    rows = Array.new([1, 1, 2, 3].sample(@random)) { "(#{Array.new(4) { @random.rand(3) == 0 ? value : (10 + @random.rand(20)).to_s }.join(", ")})" }
    targets = ["(id)", "(a)", "(a)", "(b)", "(d)"].sample(@random.rand(3), @random)
    targets << "" if @random.rand(6) == 0
    clauses = targets.map { |target| " ON CONFLICT#{target} DO #{@random.rand(4) == 0 ? "UPDATE SET #{["a", "b", "d"].sample(@random)} = #{value}" : "NOTHING"}" }
    override = ["", "", "", "", "OR REPLACE ", "OR IGNORE ", "OR FAIL "].sample(@random)
    "INSERT #{override}INTO t(id, a, b, d) VALUES #{rows.join(", ")}#{clauses.join}"
  end

  private def focused_table : String
    has_key_of_two = @without_rowid && @random.rand(2) == 0
    primary_key = "PRIMARY KEY#{"(id, #{["a", "b"].sample(@random)})" if has_key_of_two}#{focused_clause}"
    columns = [
      has_key_of_two ? "id INTEGER" : "id INTEGER #{primary_key}",
      "a UNIQUE#{focused_clause}", "b UNIQUE#{focused_clause}",
      "d REFERENCES t(#{["a", "a", "b"].sample(@random)}) ON DELETE #{focused_action}",
    ]
    if @has_failing_expressions
      columns << "e DEFAULT '1'#{" CHECK (#{FAILING_EXPRESSION} IS NOT 9)" if @random.rand(4) == 0}"
    end
    columns << primary_key if has_key_of_two
    "CREATE TABLE t(#{columns.join(", ")})#{" WITHOUT ROWID" if @without_rowid}"
  end

  # Fails with "malformed JSON" for a value of e that is no JSON.
  FAILING_EXPRESSION = "json_extract(e, '$')"

  # Indexes whose expressions can fail, and others, in any order: C checks
  # the newest first.
  private def focused_indexes : Array(String)
    [
      "CREATE INDEX plain_e ON t(#{FAILING_EXPRESSION})",
      "CREATE INDEX partial_e ON t(d) WHERE #{FAILING_EXPRESSION} > 0",
      "CREATE UNIQUE INDEX pair_e ON t(b, #{FAILING_EXPRESSION})",
      "CREATE UNIQUE INDEX newer_a ON t(a)",
      "CREATE UNIQUE INDEX newer_b ON t(b)",
    ].sample(2 + @random.rand(2), @random)
  end

  private def focused_clause : String
    ["", "", " ON CONFLICT REPLACE", " ON CONFLICT REPLACE", " ON CONFLICT IGNORE", " ON CONFLICT FAIL"].sample(@random)
  end

  private def focused_action : String
    ["CASCADE", "CASCADE", "CASCADE", "SET NULL"].sample(@random)
  end

  # A row of t other than the favorite.
  private def other_row : UInt8
    (@favorite + @random.rand(3)) % 4_u8 + 1_u8
  end

  # Mostly the favorite row, whose keys start as its id.
  private def favorite_row : UInt8
    @random.rand(4) == 0 ? other_row : @favorite
  end

  private def focused_trigger(number : Int32) : String
    event = ["AFTER DELETE ON c", "AFTER DELETE ON c", "AFTER UPDATE ON c", "AFTER DELETE ON t", "BEFORE DELETE ON t"].sample(@random)
    body = case @random.rand(6)
           when 0, 1 then "#{move_key} #{take_key}"
           when 2, 3 then take_key
           when 4    then move_key
           else           "DELETE FROM t WHERE id = #{favorite_row};"
           end
    "CREATE TRIGGER r#{number} #{event} WHEN (SELECT count(*) FROM log) < #{LOG_LIMIT} BEGIN INSERT INTO log VALUES ('r#{number}'); #{body} END"
  end

  private def move_key : String
    "UPDATE t SET #{["a", "b", "b"].sample(@random)} = #{50 + @random.rand(9)} WHERE id = #{favorite_row};"
  end

  # Inserts a row that takes a key of the favorite row, or the value an
  # UPDATE gives it.
  private def take_key : String
    taken = @random.rand(2) == 0 ? @favorite : NEW_KEY
    a, b = @random.rand(3) == 0 ? {taken, 90 + @random.rand(9)} : {80 + @random.rand(9), taken}
    "INSERT INTO t(id, a, b, d) VALUES (#{20 + @random.rand(9)}, #{a}, #{b}, NULL);"
  end

  # The value of b an UPDATE gives, which no row starts with.
  NEW_KEY = 7_u8

  private def focused_write : String
    set = case @random.rand(6)
          when 0, 1 then "a = #{other_row}"
          when 2, 3 then "a = #{other_row}, b = #{NEW_KEY}"
          when 4    then "b = #{other_row}"
          else           "id = #{other_row}"
          end
    fails = @has_failing_expressions && @random.rand(3) == 0
    set += ", e = '{bad'" if fails
    # C reads a WITHOUT ROWID table without a WHERE in the order of the index it
    # scans, and the engine in key order (#369).
    every_row = @without_rowid ? " WHERE id IN (1, 2, 3, 4)" : ""
    where = [every_row, " WHERE id = #{favorite_row}", " WHERE id = #{favorite_row}", " WHERE id IN (#{@favorite}, #{other_row})"].sample(@random)
    case @random.rand(8)
    when 0, 1, 2 then "UPDATE OR REPLACE t SET #{set}#{where}"
    when 3, 4, 5 then "UPDATE t SET #{set}#{where}"
    when 6       then "INSERT OR REPLACE INTO t(id, a, b, d#{", e" if fails}) VALUES (#{favorite_row}, #{other_row}, #{favorite_row}, #{value}#{", '{bad'" if fails})"
    else              "INSERT INTO c VALUES (#{favorite_row}, #{other_row})"
    end
  end

  private def switch(percent : Int32) : String
    @random.rand(100) < percent ? "ON" : "OFF"
  end

  private def value : String
    @random.rand(12) == 0 ? "NULL" : (1 + @random.rand(6)).to_s
  end

  private def key_value : String
    (1 + @random.rand(6)).to_s
  end

  private def conflict_clause : String
    @random.rand(2) == 0 ? "" : " ON CONFLICT #{["REPLACE", "REPLACE", "ABORT", "IGNORE", "FAIL", "ROLLBACK"].sample(@random)}"
  end

  private def table : String
    primary = @without_rowid ? "id PRIMARY KEY" : ["id INTEGER PRIMARY KEY", "id INTEGER PRIMARY KEY", "id UNIQUE"].sample(@random)
    # A key a foreign key names cannot be the parent of one without UNIQUE.
    a = "a UNIQUE#{conflict_clause}"
    b = ["b", "b UNIQUE#{conflict_clause}", "b NOT NULL ON CONFLICT REPLACE DEFAULT 5", "b CHECK (b <> 6)"].sample(@random)
    d = ["d", "d UNIQUE#{conflict_clause}", "d REFERENCES t(#{@key}) ON DELETE #{action} ON UPDATE #{action}"].sample(@random)
    primary += conflict_clause unless primary == "id UNIQUE"
    "CREATE TABLE t(#{primary}, #{a}, #{b}, #{d})#{" WITHOUT ROWID" if @without_rowid}"
  end

  private def child(name : String = "c") : String
    deferred = @random.rand(4) == 0 ? " DEFERRABLE INITIALLY DEFERRED" : ""
    default = " DEFAULT 2" if @has_two_children
    "CREATE TABLE #{name}(x#{default} REFERENCES t(#{@key}) ON DELETE #{action} ON UPDATE #{action}#{deferred}, y)"
  end

  private def action : String
    return ["CASCADE", "CASCADE", "SET NULL", "SET NULL", "SET DEFAULT", "NO ACTION"].sample(@random) if @has_two_children
    ["CASCADE", "CASCADE", "SET NULL", "SET NULL", "NO ACTION", "RESTRICT"].sample(@random)
  end

  private def indexes : Array(String)
    [
      "CREATE UNIQUE INDEX partial_b ON t(b) WHERE d > 2",
      "CREATE UNIQUE INDEX sum_bd ON t(b + d)",
      "CREATE UNIQUE INDEX pair_bd ON t(b, d)",
      "CREATE INDEX plain_d ON t(d)",
    ].select { @random.rand(4) == 0 }
  end

  private def trigger(number : Int32) : String
    time = ["BEFORE", "AFTER", "AFTER"].sample(@random)
    on_child = @random.rand(5) < (@has_two_children ? 4 : 2)
    event = on_child ? ["DELETE", "UPDATE"].sample(@random) : ["DELETE", "DELETE", "DELETE", "UPDATE", "INSERT"].sample(@random)
    row = event == "INSERT" ? "new" : "old"
    body = on_child ? child_body : table_body(row)
    body = "#{body if @random.rand(3) == 0} SELECT RAISE(IGNORE)#{" WHERE old.y > #{@random.rand(4)}" if @random.rand(2) == 0};" if on_child && @has_two_children && @random.rand(3) > 0
    written = @has_two_children ? ["c", "e"].sample(@random) : "c"
    "CREATE TRIGGER r#{number} #{time} #{event} ON #{on_child ? written : "t"} " \
    "WHEN (SELECT count(*) FROM log) < #{LOG_LIMIT} BEGIN INSERT INTO log VALUES ('r#{number}'); #{body} END"
  end

  # What a trigger of t writes: the key it lost, another key, a third row's
  # key, or nothing.
  private def table_body(row : String) : String
    case @random.rand(8)
    when 0 then "INSERT INTO t(id, a, b, d) VALUES (#{row}.id, #{row}.a, #{row}.b, #{row}.d);"
    when 1 then "INSERT INTO t(id, a, b, d) VALUES (#{key_value}, #{row}.a, #{value}, #{value});"
    when 2 then "INSERT OR IGNORE INTO t(id, a, b, d) VALUES (#{key_value}, #{value}, #{row}.b, #{value});"
    when 3 then "UPDATE t SET #{["a", "b", "d"].sample(@random)} = #{row}.a WHERE id = #{key_value};"
    when 4 then "DELETE FROM t WHERE id = #{key_value};"
    when 5 then "SELECT RAISE(IGNORE) WHERE #{row}.id = #{key_value};"
    when 6 then "UPDATE c SET x = #{value} WHERE y = #{key_value};"
    else        ""
    end
  end

  private def child_body : String
    case @random.rand(5)
    when 0 then "INSERT INTO t(id, a, b, d) VALUES (#{key_value}, #{value}, #{value}, #{value});"
    when 1 then "INSERT OR REPLACE INTO t(id, a, b, d) VALUES (#{key_value}, old.x, #{value}, #{value});"
    when 2 then "UPDATE t SET #{["a", "b", "d"].sample(@random)} = #{value} WHERE id = #{key_value};"
    when 3 then "DELETE FROM t WHERE id = #{key_value};"
    else        ""
    end
  end

  # One statement, or a transaction or savepoint of several.
  private def step : Array(String)
    case @random.rand(6)
    when 0 then ["BEGIN"] + Array.new(1 + @random.rand(3)) { write } + [["COMMIT", "COMMIT", "ROLLBACK"].sample(@random)]
    when 1 then ["SAVEPOINT s"] + Array.new(1 + @random.rand(3)) { write } + (@random.rand(3) == 0 ? ["ROLLBACK TO s"] : [] of String) + ["RELEASE s"]
    else        [write]
    end
  end

  private def write : String
    row = "#{key_value}, #{value}, #{value}, #{value}"
    case @random.rand(12)
    when 0, 1, 2 then "INSERT OR REPLACE INTO t(id, a, b, d) VALUES (#{row})"
    when 3       then "REPLACE INTO t(id, a, b, d) VALUES (#{row}), (#{key_value}, #{value}, #{value}, #{value})"
    when 4       then "INSERT INTO t(id, a, b, d) VALUES (#{row})"
      # ORDER BY: without it C reads a WITHOUT ROWID table in the order of
      # the index the WHERE searches, and the engine in key order (#369).
    when 5    then "REPLACE INTO t(id, a, b, d) SELECT a, id, d, b FROM t WHERE a > #{key_value} ORDER BY id"
    when 6, 7 then "UPDATE OR REPLACE t SET #{assignments} WHERE id = #{key_value}"
    when 8    then "UPDATE OR REPLACE t SET #{assignments}"
    when 9    then "UPDATE t SET #{assignments} WHERE id = #{key_value}"
    when 10   then "INSERT INTO c VALUES (#{value}, #{key_value})"
    else           "INSERT OR REPLACE INTO t(id, a, b, d) VALUES (#{row}) ON CONFLICT(a) DO #{["NOTHING", "UPDATE SET b = #{value}"].sample(@random)}"
    end
  end

  private def assignments : String
    names = ["id", "a", "b", "d"].sample(1 + @random.rand(3), @random)
    names.map { |name| "#{name} = #{name == "id" ? key_value : value}" }.join(", ")
  end
end
