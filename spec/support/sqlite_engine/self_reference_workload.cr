# Generates workloads that update the parent keys of rows that refer to
# themselves and to each other, while rows of another table refer to them too
# (#471, #414, #382), for `ReplaceDifferential.run` and `ForeignKeyTruth.check`.
#
# Every script starts with valid rows. Values are small integers, so an UPDATE
# often sets a key to the value it has, to the old key of another row or to one
# that children wait for. An ON DELETE SET NULL or SET DEFAULT action meets
# REPLACE here too, where C stores orphans (#421, #422).
class SelfReferenceWorkload
  # The workload of *seed*, the same on every machine.
  def self.statements(seed : UInt64) : Array(String)
    new(Random::PCG32.new(seed)).statements
  end

  @without_rowid : Bool
  @own_action : String

  def initialize(@random : Random::PCG32)
    @without_rowid = one_in?(3)
    @own_action = one_in?(2) ? "" : [" ON DELETE CASCADE", " ON DELETE SET NULL", " ON DELETE SET DEFAULT", " ON UPDATE CASCADE", " ON UPDATE SET NULL"].sample(@random)
  end

  def statements : Array(String)
    type = ["", " INTEGER"].sample(@random)
    list = ["PRAGMA foreign_keys = ON"]
    list << "CREATE TABLE t(id INTEGER PRIMARY KEY, a#{type} UNIQUE, b#{type} UNIQUE, " \
            "d#{type} REFERENCES t(#{key})#{@own_action}#{deferred}, e#{type} REFERENCES t(#{key})#{deferred})#{@without_rowid ? " WITHOUT ROWID" : ""}"
    list << "CREATE TABLE c(x#{type} REFERENCES t(#{key})#{["", "", " ON UPDATE CASCADE", " ON DELETE SET NULL"].sample(@random)}#{deferred}, y)"
    list.concat(indexes)
    list << "INSERT INTO t(id, a, b) VALUES (1, 1, 1), (2, 2, 2), (3, 3, 3), (4, 4, 4)"
    (1 + @random.rand(3)).times do
      id = small
      list << "UPDATE t SET #{["d", "d", "e"].sample(@random)} = #{one_in?(3) ? small : id} WHERE id = #{id}"
    end
    (1 + @random.rand(3)).times { list << "INSERT INTO c VALUES (#{small}, 0)" }
    (2 + @random.rand(5)).times { list.concat(step) }
    list
  end

  private def one_in?(count : Int32) : Bool
    @random.rand(count) == 0
  end

  # The value of a first row.
  private def small : Int32
    1 + @random.rand(4)
  end

  private def value : String
    one_in?(9) ? "NULL" : (1 + @random.rand(7)).to_s
  end

  private def key : String
    ["a", "a", "b", "b", "id"].sample(@random)
  end

  private def deferred : String
    one_in?(4) ? " DEFERRABLE INITIALLY DEFERRED" : ""
  end

  private def indexes : Array(String)
    shapes = ["(d)", "(d, a)", "(d, b)", "(a, d)", "(b, d)", "(b, d DESC)", "(e, a, b)", "(d, a + b)", "(d, id)"]
    shapes.sample(@random.rand(4), @random).map_with_index do |shape, number|
      "CREATE #{one_in?(5) && !shape.in?("(d)", "(d, a + b)") ? "UNIQUE " : ""}INDEX i#{number} ON t#{shape}"
    end
  end

  private def step : Array(String)
    return [write] unless one_in?(3)
    list = ["BEGIN"]
    list << "PRAGMA defer_foreign_keys = ON" if one_in?(2)
    (1 + @random.rand(3)).times { list << write }
    list << "COMMIT"
  end

  private def assignment(column : String) : String
    "#{column} = #{one_in?(6) ? [column, "#{column} + 1", "8 - #{column}", "id"].sample(@random) : value}"
  end

  private def assignments : String
    count = [1, 2, 2, 2, 3, 5].sample(@random)
    ["id", "a", "b", "d", "e"].sample(count, @random).map { |column| assignment(column) }.join(", ")
  end

  private def condition : String
    case @random.rand(6)
    when 0 then ""
    when 1 then " WHERE id >= #{small}"
    when 2 then " WHERE b <= #{small}"
    else        " WHERE id = #{small}"
    end
  end

  private def write : String
    rows = Array.new(1 + @random.rand(2)) { "(#{Array.new(5) { value }.join(", ")})" }.join(", ")
    case @random.rand(10)
    when 0 then "INSERT INTO t(id, a, b, d, e) VALUES #{rows} ON CONFLICT(#{["id", "a", "b"].sample(@random)}) DO UPDATE SET #{assignments}"
    when 1 then "INSERT INTO t(id, a, b, d, e) VALUES #{rows} ON CONFLICT(#{["a", "b"].sample(@random)}) DO UPDATE SET a = excluded.a, b = excluded.b"
    when 2 then one_in?(4) ? "DELETE FROM t#{condition}" : "INSERT OR REPLACE INTO t(id, a, b, d, e) VALUES #{rows}"
    when 3 then "UPDATE OR REPLACE t SET #{assignments}#{condition}"
    when 4 then "UPDATE OR IGNORE t SET #{assignments}#{condition}"
    else        "UPDATE t SET #{assignments}#{condition}"
    end
  end
end
