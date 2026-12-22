require "../grant/spec/support/sqlite_engine/replace_workload"

# Rows that refer to themselves, beside a second table that refers to another
# key of the same row (#471): UPDATEs and upserts that set a key to the value it
# already has, with and without an index over the key and the child column.
#
# C is no judge here: what it answers depends on the index it reads the children
# through. So C runs each statement with foreign_keys OFF, and its
# foreign_key_check decides. A statement that leaves a violation must be refused,
# and any other must be accepted with the same rows. Every key is immediate, no
# row is deleted, and no conflict clause is REPLACE or FAIL, so nothing else
# can make a statement right or wrong.
class SelfReferences
  FOREIGN_KEY_ERROR = "FOREIGN KEY constraint failed"
  TABLES            = ["SELECT id, a, b, d FROM t ORDER BY id", "SELECT x, y FROM c ORDER BY y, x"]

  # The workload of *seed*, the same on every machine.
  def self.statements(seed : UInt64) : Array(String)
    new(Random::PCG32.new(seed)).statements
  end

  # Runs the workload on both sides and returns the first statement the engine
  # answers wrongly, or nil.
  def self.fault(list_of_statements : Array(String)) : String?
    ReplaceDifferential.with_pair do |pair|
      list_of_statements.each do |sql|
        expected = right_answer(pair, sql)
        actual = ReplaceDifferential.engine_step(pair, sql).first.outcome.error
        return "#{sql}: #{actual || "accepted"}, but right is #{expected || "to accept it"}" unless actual == expected
        next unless pair.session.table("c")
        TABLES.each do |query|
          right, found = pair.c_connection.query(query).list_of_rows, SQLiteQueryOracle.engine_query(pair.session, query).list_of_rows
          return "#{sql}: rows #{found}, but right are #{right}" unless found == right
        end
      end
      nil
    end
  end

  # The error the statement must have, or nil; C's file then holds the rows
  # that must be there.
  private def self.right_answer(pair : SQLiteWriteOracle::Pair, sql : String) : String?
    connection = pair.c_connection
    return if sql.starts_with?("PRAGMA")
    return connection.query(sql).error unless sql.starts_with?("UPDATE") || sql.starts_with?("INSERT")
    connection.query("SAVEPOINT one")
    error = connection.query(sql).error
    unless error || connection.query("PRAGMA foreign_key_check").list_of_rows.empty?
      connection.query("ROLLBACK TO one")
      error = FOREIGN_KEY_ERROR
    end
    connection.query("RELEASE one")
    error
  end

  @own_key : String
  @other_key : String

  def initialize(@random : Random::PCG32)
    @own_key, @other_key = [{"a", "b"}, {"b", "a"}, {"id", "a"}].sample(@random)
  end

  def statements : Array(String)
    without_rowid = " WITHOUT ROWID" if @random.rand(3) == 0
    action = ["", " ON DELETE SET NULL", " ON DELETE CASCADE"].sample(@random)
    list = ["PRAGMA foreign_keys = ON",
            "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE#{conflict_clause}, b UNIQUE#{conflict_clause}, d REFERENCES t(#{@own_key})#{action})#{without_rowid}",
            "CREATE TABLE c(x REFERENCES t(#{@random.rand(5) == 0 ? @own_key : @other_key})#{action}, y)"]
    list.concat(indexes)
    list << "INSERT INTO t(id, a, b, d) VALUES (1, 1, 1, NULL), (2, 2, 2, NULL), (3, 3, 3, NULL), (4, 4, 4, NULL)"
    (1 + @random.rand(2)).times do
      row = number
      list << "UPDATE t SET d = #{row} WHERE id = #{row}"
      list << "UPDATE t SET d = #{row} WHERE id = #{number}" if @random.rand(2) == 0
    end
    list << "INSERT INTO c VALUES #{(1..4).to_a.sample(1 + @random.rand(3), @random).join(", ") { |row| "(#{row}, #{row})" }}"
    (3 + @random.rand(5)).times do
      list.concat(@random.rand(5) == 0 ? ["BEGIN", write, write, ["COMMIT", "ROLLBACK"].sample(@random)] : [write])
    end
    list
  end

  private def number : UInt8
    1_u8 + @random.rand(4).to_u8
  end

  private def conflict_clause : String
    ["", "", " ON CONFLICT IGNORE", " ON CONFLICT ABORT"].sample(@random)
  end

  private def indexes : Array(String)
    [
      "CREATE INDEX child_first ON t(d, a + b)", "CREATE INDEX child_b ON t(d, b)", "CREATE INDEX child_a ON t(d, a)",
      "CREATE UNIQUE INDEX b_child ON t(b, d DESC)", "CREATE INDEX a_child ON t(a, d)", "CREATE INDEX child ON t(d)",
    ].select { @random.rand(4) == 0 }
  end

  private def write : String
    row = number
    case @random.rand(10)
    when 0, 1, 2, 3 then "UPDATE t SET #{assignments(row)} WHERE id = #{row}"
    when 4          then "UPDATE t SET #{assignments(row)} WHERE id IN (#{row}, #{number})"
    when 5, 6       then "INSERT INTO t(id, a, b, d) VALUES #{refused(row)} ON CONFLICT(a) DO UPDATE SET #{assignments(row)}"
    when 7          then "INSERT INTO t(id, a, b, d) VALUES #{refused(row)}, #{refused(number)} ON CONFLICT(a) DO UPDATE SET #{assignments(row)}"
    when 8          then "INSERT INTO c VALUES (#{number}, #{5 + @random.rand(5)})"
    else                 "INSERT INTO t(id, a, b, d) VALUES (#{row + 40}, #{row + 40}, #{row + 40}, #{row + 40})"
    end
  end

  # A new row that has the key a of *row*.
  private def refused(row : UInt8) : String
    "(#{20 + @random.rand(9)}, #{row}, #{30 + @random.rand(9)}, #{["NULL", row.to_s].sample(@random)})"
  end

  # One to three columns; a key often keeps the value it has.
  private def assignments(row : UInt8) : String
    names = ["a", "b", "a", "b", "d"].sample(1 + @random.rand(3), @random).uniq!
    names.map { |name| "#{name} = #{[name, name, row.to_s, (50 + @random.rand(9)).to_s, number.to_s, "NULL"].sample(@random)}" }.join(", ")
  end
end
