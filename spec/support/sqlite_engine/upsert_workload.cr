require "./replace_differential"

# Generates workloads whose upserts read the refused row through `excluded`,
# for `ReplaceDifferential.run`: a rowid, STRICT or WITHOUT ROWID table with
# keys of one or two columns, column types, collations, DEFAULTs, CHECKs and
# generated columns, and INSERTs of VALUES or a SELECT with up to three
# ON CONFLICT clauses.
#
# Every key is drawn from a small range, so most rows conflict.
#
# Left out, because C and the engine differ there by design or in another
# issue: a comparison that converts `excluded.x` in C's register, a DEFAULT its
# column's affinity converts (#382, both in
# upsert_excluded_differential_spec.cr), and the message of a STRICT type error
# under a BEFORE INSERT trigger. A REAL column beside a VIRTUAL one is
# generated, and `real_kept_as_integer?` recognizes its difference.
class UpsertWorkload
  # How the table holds its key.
  enum Shape : UInt8
    RowidAlias
    HiddenRowid
    WithoutRowid
    TwoColumnKey
  end

  ROWID_NAMES = {"rowid", "_rowid_", "oid"}

  # The workload of *seed*, the same on every machine.
  def self.statements(seed : UInt64) : Array(String)
    new(Random::PCG32.new(seed)).statements
  end

  # Whether *difference*, found after *list_of_statements*, is C's integer in
  # the place of a REAL column's whole number, which C gives for a table with a
  # VIRTUAL and a REAL column (#382): both sides are equal once 5.0 reads as 5.
  def self.real_kept_as_integer?(list_of_statements : Array(String), difference : String) : Bool
    table = list_of_statements.first
    return false unless table.includes?("VIRTUAL") && table.includes?("REAL")
    expected, _, actual = difference.lines.first.partition(", engine ")
    expected = expected.partition("C ").last
    !actual.empty? && whole_numbers(expected) == whole_numbers(actual)
  end

  # *text* with each whole real written as an integer, as
  # `SQLiteQueryOracle.token` writes values and inside texts.
  private def self.whole_numbers(text : String) : String
    text.gsub(/\br:([0-9a-f]{1,16})\b/) do |token, match|
      value = match[1].to_u64(16).unsafe_as(Float64)
      value.finite? && value == value.trunc && value.abs < 1e15 ? "i:#{value.to_i64}" : token
    end.gsub(/(\d)\.0/, "\\1")
  end

  @shape : Shape
  @is_strict : Bool
  @generated : String?

  def initialize(@random : Random::PCG32)
    @shape = Shape.values.sample(@random)
    @is_strict = @random.rand(5) == 0
    @generated = @random.rand(3) == 0 ? ["VIRTUAL", "STORED"].sample(@random) : nil
  end

  def statements : Array(String)
    list = [table, "CREATE TABLE u(x INTEGER PRIMARY KEY, y TEXT COLLATE NOCASE)", "CREATE TABLE log(x, y)"]
    list << "INSERT INTO u VALUES (1, 'a'), (2, 'B'), (5, '5'), (9, NULL)"
    list << "INSERT OR IGNORE INTO t(id, a, b, d) VALUES (1, 1, 'a', 1), (2, 2, 'B', 2), (3, 3, '3', 3), (6, 4, NULL, NULL)"
    list << "CREATE TRIGGER t_update AFTER UPDATE ON t BEGIN INSERT INTO log VALUES (old.id, new.o); END" if @random.rand(4) == 0
    list << "CREATE TRIGGER t_insert BEFORE INSERT ON t BEGIN INSERT INTO log VALUES (new.a, new.b); END" if !@is_strict && @random.rand(4) == 0
    (3 + @random.rand(6)).times { list << insert }
    list
  end

  private def table : String
    key = case @shape
          in .rowid_alias?  then "id INTEGER PRIMARY KEY"
          in .hidden_rowid? then "id #{type("INTEGER")} UNIQUE"
          in .without_rowid?, .two_column_key?
            "id #{type("INTEGER")}"
          end
    d_type = type("REAL")
    columns = [key, "a #{type("INTEGER")} UNIQUE", "b #{type("TEXT")}#{[" COLLATE NOCASE", ""].sample(@random)}#{["", " DEFAULT 'q'"].sample(@random)}",
               "d #{d_type}#{d_type == "TEXT" ? "" : ["", " DEFAULT 4.5"].sample(@random)}", "o#{@is_strict ? " ANY" : ""}"]
    if generated = @generated
      expression = ["id + 100", "b || 'g'", "d"].sample(@random)
      columns.insert(@random.rand(1..columns.size), "g #{type("REAL")} AS (#{expression}) #{generated}")
    end
    columns << "CHECK (b IS NOT 'refused')" if @random.rand(4) == 0
    columns << "PRIMARY KEY (id)" if @shape.without_rowid?
    columns << "PRIMARY KEY (id, d)" if @shape.two_column_key?
    options = [] of String
    options << "WITHOUT ROWID" if @shape.without_rowid? || @shape.two_column_key?
    options << "STRICT" if @is_strict
    "CREATE TABLE t(#{columns.join(", ")}) #{options.join(", ")}".strip
  end

  # A STRICT table takes a value of any type only in an ANY column.
  private def type(preferred : String) : String
    list = @is_strict ? ["ANY", preferred] : [preferred, preferred, "TEXT", "INTEGER", "REAL", "NUMERIC", "BLOB", ""]
    list.sample(@random)
  end

  private def value : String
    ["1", "2", "3", "5", "'5'", "'b'", "'A'", "2.0", "2.5", "NULL", "9", "x'41'"].sample(@random)
  end

  private def key_value : String
    @random.rand(6) == 0 ? "NULL" : (1 + @random.rand(8)).to_s
  end

  private def insert : String
    has_an_alias = @random.rand(4) == 0
    name = has_an_alias ? ["x", "excluded"].sample(@random) : "t"
    names_rowid = @shape.hidden_rowid? && @random.rand(2) == 0
    columns = [names_rowid ? ROWID_NAMES.sample(@random) : "id", "a", "b", "d"]
    columns.delete_at(@random.rand(columns.size)) if @random.rand(2) == 0
    String.build do |sql|
      sql << "INSERT INTO t" << (has_an_alias ? " AS #{name}" : "") << "(" << columns.join(", ") << ") " << source(columns)
      sql << clauses(name)
      sql << " RETURNING *" if @random.rand(3) == 0
    end
  end

  private def source(columns : Array(String)) : String
    if @random.rand(3) == 0
      # The WHERE keeps the parser from reading ON as a join's.
      expressions = columns.map { |column| column == "b" ? "y" : ["x", key_value].sample(@random) }
      return "SELECT #{expressions.join(", ")} FROM u WHERE true ORDER BY x"
    end
    rows = Array.new(1 + @random.rand(3)) do
      "(#{columns.map { |column| column == "b" || column == "d" ? value : key_value }.join(", ")})"
    end
    "VALUES #{rows.join(", ")}"
  end

  private def clauses(name : String) : String
    key = @shape.two_column_key? ? "id, d" : "id"
    targets = ["(#{key})", "(a)"].shuffle(@random)
    kept = targets.first(@random.rand(3))
    kept << "" if kept.empty? || @random.rand(3) == 0
    kept.join { |target| " ON CONFLICT#{target} DO UPDATE SET #{assignments(name)}#{filter(name)}" }
  end

  private def assignments(name : String) : String
    list = ["o = #{expression(name)}"]
    list << "b = #{expression(name)}" if @random.rand(3) == 0
    list << "id = #{excluded_key}" if @random.rand(6) == 0
    list << "(a, d) = (excluded.a, #{excluded})" if @random.rand(6) == 0
    list.join(", ")
  end

  private def filter(name : String) : String
    return "" unless @random.rand(3) == 0
    " WHERE #{condition(name)}"
  end

  # *subquery*, or a plain read when the target is itself named `excluded`:
  # its columns are then the target's. Both refuse an aggregate over them, C at
  # the prepare and the engine at the first conflict, and a UNION ALL after a
  # REAL one keeps integers in any statement (#418).
  private def subquery_of(name : String, subquery : String) : String
    name == "excluded" ? excluded : subquery
  end

  private def aggregate : String
    ["sum", "count", "max", "group_concat", "total", "count(*) || max", "count(DISTINCT x) || min"].sample(@random)
  end

  private def excluded_key : String
    has_rowid = @shape.rowid_alias? || @shape.hidden_rowid?
    has_rowid && @random.rand(2) == 0 ? "excluded.#{ROWID_NAMES.sample(@random)}" : "excluded.id"
  end

  private def excluded : String
    names = ["a", "b", "d", "o"]
    names << "g" if @generated
    @random.rand(2) == 0 ? excluded_key : "excluded.#{names.sample(@random)}"
  end

  private def condition(name : String) : String
    case @random.rand(9)
    when 0 then "#{excluded} = '5'"
    when 1 then "#{excluded} = #{name}.b"
    when 2 then "#{excluded} IN (SELECT +y FROM u)"
    when 3 then "#{excluded} IS NOT #{excluded}"
    when 4 then "#{excluded} BETWEEN 1 AND '5'"
    when 5 then "EXISTS (SELECT 1 FROM u WHERE x = #{excluded})"
    when 6 then "'A' = #{excluded}"
    when 7 then subquery_of(name, "(SELECT #{aggregate}(#{excluded}) FROM u)") + " IS NOT NULL"
    else        "#{excluded} < #{name}.d"
    end
  end

  private def expression(name : String) : String
    case @random.rand(16)
    when 0, 1 then excluded
    when 2    then "typeof(#{excluded}) || ':' || quote(#{excluded})"
    when 3    then "#{excluded} + #{name}.id"
    when 4    then "(SELECT #{excluded})"
    when 5    then "(SELECT count(*) || quote(max(id)) FROM t WHERE id <= #{excluded})"
    when 6    then "(SELECT group_concat(quote(v)) FROM (SELECT #{excluded} AS v UNION SELECT y FROM u))"
    when 7    then "CASE #{excluded} WHEN '5' THEN 'five' WHEN #{name}.id THEN 'key' ELSE #{excluded} END"
    when 8    then "coalesce(#{excluded}, id, 'none')"
    when 9    then "(SELECT y FROM u WHERE y = #{excluded} OR x = #{excluded} ORDER BY x LIMIT 1)"
    when 10   then subquery_of(name, "(SELECT #{aggregate}(#{excluded}) FROM u WHERE x > #{@random.rand(6)})")
    when 11   then subquery_of(name, "(SELECT sum(x + #{excluded}) FROM u GROUP BY x > 2 HAVING count(#{excluded}) > 0 ORDER BY 1 LIMIT 1)")
    when 12   then "(WITH RECURSIVE q(v, n) AS (SELECT #{excluded}, 1 UNION ALL SELECT v || #{excluded}, n + 1 FROM q WHERE n < 3) SELECT group_concat(v) FROM q)"
    when 13   then subquery_of(name, "(WITH w(v) AS (SELECT #{excluded} UNION ALL SELECT x FROM u) SELECT count(v) || quote(max(v)) FROM w)")
    else           "(#{condition(name)})"
    end
  end
end
