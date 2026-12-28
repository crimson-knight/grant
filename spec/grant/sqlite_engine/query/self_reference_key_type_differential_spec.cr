require "../../../support/sqlite_engine/stated_answers"

# An UPDATE that gives a row of a self-referencing table a new key, and a child
# value that names the old key, the new one or none (#386).
#
# The rule: the child's value, as its own column stores it, is brought to the
# parent column's type and must then equal the key with its type. A TEXT child
# of a parent without a type therefore finds a text key and no number. A child
# that names the old key follows the ON UPDATE action; one that names no key
# refuses the statement, which changes nothing.
#
# C SQLite 3.51.0 compared the old key with the child's type in the action
# alone, and so accepted `SET a = 21, b = 1` there. 3.55.0 gives the old key
# its column's type first (affExpr in fkActionTrigger, and fkParentChildEq).
module SelfReferenceKeyType
  alias Value = StatedAnswers::Value

  REFUSED = "FOREIGN KEY constraint failed"

  # *value*, one of the numbers and digit texts here, as a column of *type*
  # stores it.
  def self.stored(value : Value, type : String) : Value
    return value.to_s if type == "TEXT" && value.is_a?(Int64)
    return value.to_i64 if type.starts_with?("INT") && value.is_a?(String)
    value
  end

  # The columns that hold the parent key: the type, and what follows it on a
  # rowid table. A WITHOUT ROWID table always takes PRIMARY KEY.
  PARENTS = [{"", "UNIQUE"}, {"TEXT", "UNIQUE"}, {"INT", "UNIQUE"}, {"INTEGER", "PRIMARY KEY"}]

  CHILDREN = ["", "TEXT", "INTEGER"]
  ACTIONS  = ["ON UPDATE SET NULL", "ON UPDATE SET NULL ON DELETE CASCADE", "ON UPDATE CASCADE", ""]
  KEYS     = [1_i64, "1"] of Value

  def self.create(parent : {String, String}, child : String, action : String, without_rowid : Bool) : String
    type, key = parent
    "CREATE TABLE t(a #{type} #{without_rowid ? "PRIMARY KEY" : key}, b #{child} REFERENCES t(a) #{action})#{" WITHOUT ROWID" if without_rowid}"
  end

  def self.literal(value : Value) : String
    value.is_a?(String) ? "'#{value}'" : value.to_s
  end

  # What `UPDATE t SET a = new_key, b = new_child` makes of the row (key, NULL):
  # its two values, or nil when the statement is refused. Without *new_key* the
  # UPDATE names b alone.
  def self.updated(parent : String, child : String, action : String, key : Value, new_key : Value, new_child : Value) : {Value, Value}?
    old = stored(key, parent)
    a = new_key.nil? ? old : stored(new_key, parent)
    b = stored(new_child, child)
    return {a, b} if stored(b, parent) == a
    return if a == old || stored(b, parent) != old || action.empty?
    return {a, nil} if action.starts_with?("ON UPDATE SET NULL")
    b = stored(a, child)
    {a, b} if stored(b, parent) == a
  end
end

describe "A self-referencing row whose key and child value change together, next to C SQLite (#386)" do
  issue = {
    "a UNIQUE, b TEXT REFERENCES t(a) ON UPDATE SET NULL"                             => nil,
    "a UNIQUE, b TEXT REFERENCES t(a) ON UPDATE SET NULL ON DELETE CASCADE"           => nil,
    "a UNIQUE, b REFERENCES t(a) ON UPDATE SET NULL"                                  => 21_i64,
    "a TEXT UNIQUE, b TEXT REFERENCES t(a) ON UPDATE SET NULL"                        => "21",
    "a INTEGER PRIMARY KEY, b TEXT REFERENCES t(a) ON UPDATE SET NULL"                => 21_i64,
    "a INTEGER PRIMARY KEY, b INTEGER REFERENCES t(a) ON UPDATE SET NULL"             => 21_i64,
    "a UNIQUE, b TEXT REFERENCES t(a) ON UPDATE CASCADE"                              => nil,
    "a PRIMARY KEY, b TEXT REFERENCES t(a) ON UPDATE SET NULL) WITHOUT ROWID --"      => nil,
    "a PRIMARY KEY, b REFERENCES t(a) ON UPDATE SET NULL) WITHOUT ROWID --"           => 21_i64,
    "a TEXT PRIMARY KEY, b TEXT REFERENCES t(a) ON UPDATE SET NULL) WITHOUT ROWID --" => "21",
  }
  issue.each do |columns, new_key|
    StatedAnswers.check "#{new_key ? "clears" : "refuses"} the child that names the old key: t(#{columns.rchop(") WITHOUT ROWID --")})#{" WITHOUT ROWID" if columns.ends_with?("--")}",
      ["PRAGMA foreign_keys = ON", "CREATE TABLE t(#{columns}\n)", "INSERT INTO t VALUES (1, NULL)"] do |answers|
      if new_key
        answers.run(["UPDATE t SET a = 21, b = 1"])
        answers.expect("SELECT a, b FROM t", [[new_key, nil]])
      else
        ["a = 21, b = 1", "a = 21, b = 21", "a = 21, b = 77", "b = 1"].each do |list|
          answers.expect("UPDATE t SET #{list}", SelfReferenceKeyType::REFUSED)
          answers.expect("SELECT a, b FROM t", [[1_i64, nil]])
        end
      end
      answers.expect("PRAGMA foreign_key_check", StatedAnswers::Rows.new)
    end
  end

  # Every pair of column types, action, stored key, new key and child value.
  [false, true].each do |without_rowid|
    StatedAnswers.check "follows the parent column's type in every combination, #{without_rowid ? "WITHOUT ROWID" : "rowid table"}", ["PRAGMA foreign_keys = ON"] do |answers|
      SelfReferenceKeyType::PARENTS.cartesian_product(SelfReferenceKeyType::CHILDREN, SelfReferenceKeyType::ACTIONS).each do |parent, child, action|
        create = SelfReferenceKeyType.create(parent, child, action, without_rowid)
        answers.about(create)
        answers.run([create])
        new_keys = [nil, 1_i64, "1", 21_i64, "21"] of StatedAnswers::Value
        new_children = [1_i64, "1", 21_i64, "21", 77_i64] of StatedAnswers::Value
        SelfReferenceKeyType::KEYS.cartesian_product(new_keys, new_children).each do |key, new_key, new_child|
          answers.run(["BEGIN", "INSERT INTO t VALUES (#{SelfReferenceKeyType.literal(key)}, NULL)"])
          update = "UPDATE t SET #{"a = #{SelfReferenceKeyType.literal(new_key)}, " unless new_key.nil?}b = #{SelfReferenceKeyType.literal(new_child)}"
          updated = SelfReferenceKeyType.updated(parent[0], child, action, key, new_key, new_child)
          answers.about("#{create}, key #{SelfReferenceKeyType.literal(key)}, #{update}:")
          answers.expect(update, updated ? StatedAnswers::Rows.new : SelfReferenceKeyType::REFUSED)
          a, b = updated || {SelfReferenceKeyType.stored(key, parent[0]), nil}
          answers.expect("SELECT a, b FROM t", [[a, b]])
          answers.expect("PRAGMA foreign_key_check", StatedAnswers::Rows.new)
          answers.run(["ROLLBACK"])
        end
        answers.run(["DROP TABLE t"])
      end
    end
  end
end
