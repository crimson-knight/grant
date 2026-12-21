require "./replace_differential"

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

  def initialize(@random : Random::PCG32)
    @without_rowid = @random.rand(3) == 0
    @key = @random.rand(4) == 0 ? "a" : "id"
  end

  def statements : Array(String)
    list = ["PRAGMA recursive_triggers = #{switch(70)}", "PRAGMA foreign_keys = #{switch(65)}"]
    list << "CREATE TABLE log(x)" << table << child
    list.concat(indexes)
    list << "INSERT OR IGNORE INTO t(id, a, b, d) VALUES (1, 1, 1, 1), (2, 2, 2, 2), (3, 3, 3, 3), (4, 4, 4, NULL)"
    list << "INSERT INTO c VALUES (1, 1), (2, 2), (3, 3)"
    (1 + @random.rand(3)).times { |number| list << trigger(number) }
    (4 + @random.rand(8)).times { list.concat(step) }
    list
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

  private def child : String
    deferred = @random.rand(4) == 0 ? " DEFERRABLE INITIALLY DEFERRED" : ""
    "CREATE TABLE c(x REFERENCES t(#{@key}) ON DELETE #{action} ON UPDATE #{action}#{deferred}, y)"
  end

  private def action : String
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
    on_child = @random.rand(5) < 2
    event = on_child ? ["DELETE", "UPDATE"].sample(@random) : ["DELETE", "DELETE", "DELETE", "UPDATE", "INSERT"].sample(@random)
    row = event == "INSERT" ? "new" : "old"
    body = on_child ? child_body : table_body(row)
    "CREATE TRIGGER r#{number} #{time} #{event} ON #{on_child ? "c" : "t"} " \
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
