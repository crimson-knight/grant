# Generates workloads that delete, move and replace parent rows whose child
# rows can be found in many ways (#468), for `ReplaceDifferential.run`: keys of
# one or two columns with every affinity and collation, child tables with and
# without a rowid, indexes C may and may not use for the key, all actions,
# deferred keys, a table that refers to itself, and child triggers that
# log the order they fire in and change the child table.
#
# Values come from a small pool in which many are equal only under one affinity
# or collation. A trigger stops writing after LOG_LIMIT log rows.
#
# The types of a parent key and its child columns come from one of TYPE_PAIRS:
# numbers, text, or no type on both sides. In other pairs C finds children that
# do not have the parent, and the engine does not (#413, #382);
# child_row_search_spec.cr compares those with a scan.
class ForeignKeyWorkload
  LOG_LIMIT = 40

  # The types a workload's parent key columns take, and its child columns.
  TYPE_PAIRS = [
    {["INTEGER", "INTEGER", "NUMERIC"], ["INTEGER", "INTEGER", "REAL", "NUMERIC"]},
    {["TEXT"], ["TEXT"]},
    {["", "BLOB"], ["", "BLOB"]},
  ]
  COLLATIONS = ["", "", "", " COLLATE NOCASE", " COLLATE RTRIM"]
  ACTIONS    = ["CASCADE", "CASCADE", "CASCADE", "SET NULL", "SET DEFAULT", "RESTRICT", "NO ACTION"]
  VALUES     = ["1", "2", "3", "'1'", "'2'", "1.0", "2.5", "'2.5'", "'1.0'", "'a'", "'A'", "'a '", "'b'", "x'61'", "x'31'",
                "9007199254740993", "9007199254740992.0", "-1", "NULL"]
  SIMPLE = ["1", "2", "3", "4", "1", "2", "'a'", "'A'"]

  # The workload of *seed*, the same on every machine.
  def self.statements(seed : UInt64) : Array(String)
    new(Random::PCG32.new(seed)).statements
  end

  @self_reference : Bool
  # The child column and the parent column it refers to, for each pair of the key.
  @list_of_pairs = [] of {String, String}
  @two_columns : Bool
  @parent_key : Array(String)
  @child_key = ["x", "y"]
  @list_of_parent_types : Array(String)
  @list_of_child_types : Array(String)

  def initialize(@random : Random::PCG32)
    @self_reference = one_in?(4)
    @two_columns = one_in?(3)
    @parent_key = @two_columns ? ["k", "j"].shuffle(@random) : ["k"]
    @list_of_parent_types, @list_of_child_types = TYPE_PAIRS.sample(@random)
  end

  def statements : Array(String)
    list = ["PRAGMA recursive_triggers = #{one_in?(2) ? "ON" : "OFF"}", "PRAGMA foreign_keys = OFF", "CREATE TABLE log(x)"]
    list.concat(@self_reference ? [self_table] : [parent_table, child_table])
    list.concat(indexes)
    12.times { list << insert_parent }
    30.times { list << insert_child }
    list << drop_orphans
    list << "ANALYZE" if one_in?(5)
    (1 + @random.rand(3)).times { |number| list << trigger(number) }
    list << "PRAGMA foreign_keys = ON"
    (4 + @random.rand(8)).times { list.concat(step) }
    list << "SELECT x FROM log ORDER BY rowid"
    list
  end

  private def one_in?(count : Int32) : Bool
    @random.rand(count) == 0
  end

  private def parent : String
    @self_reference ? "c" : "p"
  end

  private def value : String
    one_in?(3) ? VALUES.sample(@random) : SIMPLE.sample(@random)
  end

  private def column_type(list_of_types : Array(String)) : String
    "#{list_of_types.sample(@random)}#{COLLATIONS.sample(@random)}"
  end

  private def parent_columns : String
    "k #{column_type(@list_of_parent_types)}, j #{column_type(@list_of_parent_types)}"
  end

  # The key is the rowid, a WITHOUT ROWID table's PRIMARY KEY or a UNIQUE index.
  private def parent_table : String
    if !@two_columns && one_in?(3)
      return "CREATE TABLE p(k INTEGER PRIMARY KEY, j, v)"
    end
    columns = "#{parent_columns}, v"
    return "CREATE TABLE p(#{columns}, PRIMARY KEY(#{@parent_key.join(", ")})) WITHOUT ROWID" if one_in?(3)
    "CREATE TABLE p(#{columns}, UNIQUE(#{@parent_key.join(", ")}))"
  end

  private def reference : String
    child = @two_columns ? @child_key.shuffle(@random) : ["x"]
    parent_key = @parent_key.shuffle(@random)
    @list_of_pairs = child.zip(parent_key)
    deferred = one_in?(4) ? " DEFERRABLE INITIALLY DEFERRED" : ""
    "FOREIGN KEY(#{child.join(", ")}) REFERENCES #{parent}(#{parent_key.join(", ")}) ON DELETE #{ACTIONS.sample(@random)} " \
    "ON UPDATE #{ACTIONS.sample(@random)}#{deferred}"
  end

  private def child_columns : String
    "x #{column_type(@list_of_child_types)} DEFAULT #{SIMPLE.sample(@random)}, y #{column_type(@list_of_child_types)} DEFAULT #{SIMPLE.sample(@random)}, v INTEGER"
  end

  private def child_table : String
    generated = one_in?(4) ? ", g AS (abs(v))" : ""
    # x as the rowid is an INTEGER, for a numeric key only.
    case @random.rand(@list_of_child_types.includes?("INTEGER") ? 6 : 5)
    when 0    then "CREATE TABLE c(id INTEGER, #{child_columns}#{generated}, PRIMARY KEY(id), #{reference})"
    when 1    then "CREATE TABLE c(id INTEGER, #{child_columns}#{generated}, PRIMARY KEY(x, id), #{reference}) WITHOUT ROWID"
    when 2    then "CREATE TABLE c(id INTEGER, #{child_columns}#{generated}, PRIMARY KEY(id DESC), #{reference}) WITHOUT ROWID"
    when 3, 4 then "CREATE TABLE c(id INTEGER UNIQUE, #{child_columns}#{generated}, #{reference})"
    else           "CREATE TABLE c(id INTEGER UNIQUE, x INTEGER PRIMARY KEY, y #{column_type(@list_of_child_types)}, v INTEGER#{generated}, #{reference})"
    end
  end

  # c refers to itself: its rows are parents through k and j.
  private def self_table : String
    without_rowid = one_in?(3)
    "CREATE TABLE c(id INTEGER PRIMARY KEY, #{child_columns}, #{parent_columns}, " \
    "UNIQUE(#{@parent_key.join(", ")}), #{reference})#{without_rowid ? " WITHOUT ROWID" : ""}"
  end

  private def indexes : Array(String)
    shapes = [
      "c(x)", "c(x)", "c(y)", "c(x, y)", "c(y, x)", "c(x DESC, v)", "c(v, x)", "c(x COLLATE BINARY)", "c(x COLLATE NOCASE, y)",
      "c(y COLLATE RTRIM, x)", "c(x) WHERE x IS NOT NULL", "c(x) WHERE v > 2", "c(x, v) WHERE x IS NOT NULL AND y IS NOT NULL",
      "c(abs(v), x)", "c(x, abs(v))",
    ]
    shapes.concat(["c(x, k)", "c(k, x)", "c(x, y, j)"]) if @self_reference
    list = shapes.sample(@random.rand(4), @random).map_with_index { |shape, number| "CREATE INDEX i#{number} ON #{shape}" }
    list << "CREATE UNIQUE INDEX u ON c(x, id)" if one_in?(5)
    list
  end

  @next_child = 0

  private def insert_parent : String
    return insert_child if @self_reference
    "INSERT OR IGNORE INTO p(k, j, v) VALUES (#{value}, #{value}, #{@random.rand(9)})"
  end

  private def insert_child : String
    @next_child += 1
    # Rowids and ids run against each other, so the two orders differ.
    id = (@next_child * 37) % 101
    keys = @self_reference ? ", k, j" : ""
    values = @self_reference ? ", #{value}, #{value}" : ""
    "INSERT OR IGNORE INTO c(id, x, y, v#{keys}) VALUES (#{id}, #{value}, #{value}, #{@random.rand(5)}#{values})"
  end

  # The keys start without a row that lacks its parent: beside one, C's sum of
  # violations refuses valid writes and stores new such rows, and the engine does
  # not (#491, `lost_parent_spec.cr`).
  private def drop_orphans : String
    orphan = @list_of_pairs.map { |(child, _)| "c.#{child} IS NOT NULL" }.join(" AND ")
    orphan += " AND NOT EXISTS (SELECT 1 FROM #{parent} AS q WHERE #{@list_of_pairs.map { |(child, key)| "q.#{key} = c.#{child}" }.join(" AND ")})"
    @self_reference ? "UPDATE c SET x = NULL WHERE #{orphan}" : "DELETE FROM c WHERE #{orphan}"
  end

  private def trigger(number : Int32) : String
    event = ["DELETE", "UPDATE"].sample(@random)
    time = ["BEFORE", "AFTER"].sample(@random)
    body = "INSERT INTO log VALUES ('#{number}#{event[0]} ' || old.id || ' ' || quote(old.x) || ' ' || quote(old.y)); "
    body += case @random.rand(8)
            when 0 then "DELETE FROM c WHERE id = old.id + 37; "
            when 1 then "UPDATE c SET x = old.y WHERE id > old.id AND v = 1; "
            when 2 then "INSERT OR IGNORE INTO c(id, x, v) VALUES (old.id + 200, old.x, 1); "
            when 3 then "UPDATE c SET v = v + 1 WHERE x = old.x; "
            else        ""
            end
    "CREATE TRIGGER r#{number} #{time} #{event} ON c WHEN (SELECT count(*) FROM log) < #{LOG_LIMIT} BEGIN #{body}END"
  end

  private def step : Array(String)
    return [write] unless one_in?(4)
    list = ["BEGIN"]
    list << "PRAGMA defer_foreign_keys = ON" if one_in?(3)
    (1 + @random.rand(3)).times { list << write }
    list << "COMMIT"
    # A COMMIT a deferred key refuses leaves the transaction open.
    list << "ROLLBACK" if one_in?(2)
    list
  end

  private def write : String
    column = @parent_key.sample(@random)
    keys = @self_reference ? "id, k, j" : "k, j, v"
    case @random.rand(12)
    when 0, 1, 2, 3 then "DELETE FROM #{parent} WHERE #{column} = #{value}"
    when 4          then "DELETE FROM #{parent}"
    when 5, 6, 7    then "UPDATE OR IGNORE #{parent} SET #{column} = #{value} WHERE #{column} = #{value}"
    when 8          then "UPDATE #{parent} SET #{column} = #{value}, v = v + 1 WHERE v = #{@random.rand(5)}"
    when 9          then "REPLACE INTO #{parent}(#{keys}) VALUES (#{SIMPLE.sample(@random)}, #{value}, #{value})"
    when 10         then "UPDATE OR IGNORE c SET x = #{value}, y = #{value} WHERE v = #{@random.rand(5)}"
    else                 "INSERT OR IGNORE INTO #{parent}(#{keys}) VALUES (#{SIMPLE.sample(@random)}, #{value}, #{value})"
    end
  end
end
