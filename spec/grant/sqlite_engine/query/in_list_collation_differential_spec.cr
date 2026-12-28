require "../../../support/sqlite_engine/stated_answers"

# Which collation compares the values of an IN (#423). In `k IN (list)` the
# left side decides alone: its own COLLATE, or else the column's. A COLLATE on
# a value of the list changes nothing, however many values there are. In
# `k IN (SELECT ...)` and in `k = value` a COLLATE on the left comes first, then
# one on the right, then the column's.
#
# C SQLite 3.51.0 turned a list of one constant into `k = constant` and so gave
# the value's COLLATE a say. The parser of 3.55.0 leaves a constant with a
# COLLATE in the list (EP_Collate in "expr IN (exprlist)").
module InListCollation
  # A table `t(k, n)` with *type* and *key* on k; %s is the type and collation.
  # n is the row's number in `ROWS`.
  record Layout, name : String, statements : Array(String), unique : Bool = false, keeps_null : Bool = true

  LAYOUTS = [
    Layout.new("no index", ["CREATE TABLE t(k %s, n)"]),
    Layout.new("an index", ["CREATE TABLE t(k %s, n)", "CREATE INDEX i ON t(k)"]),
    Layout.new("an index of another collation", ["CREATE TABLE t(k %s, n)", "CREATE INDEX i ON t(k COLLATE NOCASE)"]),
    Layout.new("UNIQUE", ["CREATE TABLE t(k %s UNIQUE, n)"], unique: true),
    Layout.new("a WITHOUT ROWID key", ["CREATE TABLE t(k %s PRIMARY KEY, n) WITHOUT ROWID"], unique: true, keeps_null: false),
  ]

  ROWS  = ["a", "A", "b ", "B", nil]
  TYPES = ["TEXT", ""]

  # The text that is equal for two values the collation calls equal.
  def self.folded(text : String, collation : String) : String
    case collation
    when "NOCASE" then text.downcase
    when "RTRIM"  then text.rstrip(' ')
    else               text
    end
  end

  # The statements that make the table, and the row numbers it then holds: a
  # key that is unique keeps the first of the rows its collation calls equal.
  def self.create(layout : Layout, type : String, declared : String?) : {Array(String), Array(Int32)}
    column = declared ? "#{type} COLLATE #{declared}" : type
    seen = Set(String).new
    kept = (0...ROWS.size).select do |number|
      text = ROWS[number]
      next layout.keeps_null unless text
      !layout.unique || seen.add?(folded(text, declared || "BINARY"))
    end
    inserts = ROWS.map_with_index { |text, number| "INSERT OR IGNORE INTO t VALUES (#{text ? "'#{text}'" : "NULL"}, #{number})" }
    {layout.statements.map(&.sub("%s", column)) + inserts, kept}
  end

  # Holds SELECT, UPDATE and DELETE with *condition* to the row numbers
  # *matching* of the *kept* ones, and reads what each write leaves.
  def self.expect(answers : StatedAnswers, condition : String, kept : Array(Int32), matching : Array(Int32)) : Nil
    answers.expect("SELECT n FROM t WHERE #{condition} ORDER BY n", numbers(matching))
    answers.run(["BEGIN", "UPDATE t SET n = n + 10 WHERE #{condition}"])
    answers.expect("SELECT n FROM t ORDER BY n", numbers((kept - matching) + matching.map(&.+(10))))
    answers.run(["ROLLBACK", "BEGIN", "DELETE FROM t WHERE #{condition}"])
    answers.expect("SELECT n FROM t ORDER BY n", numbers(kept - matching))
    answers.run(["ROLLBACK"])
  end

  def self.numbers(list : Array(Int32)) : Array(Array(Int64))
    list.sort.map { |number| [number.to_i64] }
  end

  # The rows of #423's table: the column's collation, the condition, and the
  # keys it matches. "k = value" is there for comparison.
  ISSUE = [
    {nil, "k IN ('a' COLLATE NOCASE)", ["a"]},
    {nil, "k IN (('a' COLLATE NOCASE))", ["a"]},
    {nil, "k NOT IN ('a' COLLATE NOCASE)", ["A", "b ", "B"]},
    {nil, "k IN ('b' COLLATE RTRIM)", [] of String},
    {"NOCASE", "k IN ('a' COLLATE BINARY)", ["a", "A"]},
    {nil, "k IN (SELECT 'a' COLLATE NOCASE)", ["a", "A"]},
    {nil, "k IN ('a' COLLATE NOCASE, 'b' COLLATE RTRIM)", ["a"]},
    {nil, "k COLLATE NOCASE IN ('a')", ["a", "A"]},
    {nil, "k = 'a' COLLATE NOCASE", ["a", "A"]},
  ]

  # How the right side is written; %s is the value with its COLLATE. The last
  # two let a COLLATE on the right decide.
  SHAPES = {
    "IN (%s)"          => false,
    "IN ((%s))"        => false,
    "IN (%s, 'zz')"    => false,
    "IN (SELECT %s)"   => true,
    "IN ((SELECT %s))" => true,
    "IN (VALUES (%s))" => true,
    "= %s"             => true,
  }

  # The rows of the table *kept* that `[NOT] (k SHAPE)` matches, by the rule
  # above. A NULL key matches neither.
  def self.matching(kept : Array(Int32), declared : String?, left : String?, right : String?, right_decides : Bool, value : String, negated : Bool) : Array(Int32)
    collation = left || (right if right_decides) || declared || "BINARY"
    kept.select do |number|
      text = ROWS[number]
      text && (folded(text, collation) == folded(value, collation)) != negated
    end
  end
end

describe "The collation of an IN list next to C SQLite (#423)" do
  InListCollation::ISSUE.each do |declared, condition, list_of_keys|
    column = declared ? "k COLLATE #{declared}" : "k"
    StatedAnswers.check "#{column}: #{condition} matches #{list_of_keys} in SELECT, UPDATE and DELETE" do |answers|
      InListCollation::LAYOUTS.cartesian_product(InListCollation::TYPES).each do |layout, type|
        answers.about("k #{type} with #{layout.name}:")
        create, kept = InListCollation.create(layout, type, declared)
        answers.run(create)
        InListCollation.expect(answers, condition, kept, kept.select { |number| InListCollation::ROWS[number].in?(list_of_keys) })
        answers.run(["DROP TABLE t"])
      end
    end
  end

  # Every column type and collation, left and right COLLATE, value, shape and
  # negation, for each layout.
  InListCollation::LAYOUTS.each do |layout|
    StatedAnswers.check "matches the rows of the deciding collation in every combination, k with #{layout.name}" do |answers|
      collations = [nil, "BINARY", "NOCASE", "RTRIM"]
      InListCollation::TYPES.cartesian_product(collations).each do |type, declared|
        create, kept = InListCollation.create(layout, type, declared)
        answers.about("k #{type} #{declared}:")
        answers.run(create)
        collations.cartesian_product(collations, ["a", "b"], [false, true]).each do |left, right, value, negated|
          InListCollation::SHAPES.each do |shape, right_decides|
            term = "k#{" COLLATE #{left}" if left} #{shape.sub("%s", "'#{value}'#{" COLLATE #{right}" if right}")}"
            matching = InListCollation.matching(kept, declared, left, right, right_decides, value, negated)
            InListCollation.expect(answers, negated ? "NOT (#{term})" : term, kept, matching)
          end
        end
        answers.run(["DROP TABLE t"])
      end
    end
  end
end
