require "../../../support/sqlite_engine/stated_answers"

# EXISTS over a UNION or UNION ALL (#427).
#
# The rule: EXISTS is true when the whole query returns a row, whichever of its
# SELECTs that row comes from and wherever the EXISTS stands.
#
# C SQLite 3.51.0 turned an EXISTS in the WHERE of a SELECT into a join, and
# then looked at the compound's last SELECT alone. 3.55.0 leaves a compound,
# and a query with an OFFSET, as a subquery (pPrior and pLimit->pRight in
# existsToJoin).
module ExistsCompound
  KINDS = ["", " WITHOUT ROWID"]

  # s is the table the statements read and write, v its view, l what the
  # view's triggers write down, and q what a correlated SELECT reads.
  def self.setup(kind : String) : Array(String)
    ["CREATE TABLE s(a INTEGER PRIMARY KEY, b)#{kind}", "INSERT INTO s VALUES (1, 1), (2, 2)",
     "CREATE VIEW v AS SELECT a, b FROM s", "CREATE TABLE l(a)", "CREATE TABLE q(x)", "INSERT INTO q VALUES (2), (3)",
     "CREATE TRIGGER u INSTEAD OF UPDATE ON v BEGIN INSERT INTO l VALUES (old.a); END",
     "CREATE TRIGGER d INSTEAD OF DELETE ON v BEGIN INSERT INTO l VALUES (old.a); END"]
  end

  # One SELECT of the compound, and the values it returns for each row of s
  # (a = 1 and a = 2).
  SELECTS = {
    "SELECT 1"                    => {[1], [1]},
    "SELECT a FROM s"             => {[1, 2], [1, 2]},
    "SELECT 5 WHERE 0"            => {[] of Int32, [] of Int32},
    "SELECT a FROM s WHERE 0"     => {[] of Int32, [] of Int32},
    "SELECT x FROM q WHERE x = a" => {[] of Int32, [2]},
  }

  # The end of the query, and how many rows it passes over; nil for LIMIT 0.
  TAILS = {"" => 0_u8, " LIMIT 1" => 0_u8, " LIMIT 1 OFFSET 1" => 1_u8, " LIMIT 0" => nil}

  # How many rows the compound returns, joined from the left: UNION keeps one
  # of each value so far.
  def self.row_count(list_of_values : Array(Array(Int32)), list_of_operators : Array(String)) : UInt8
    values = list_of_values[0]
    list_of_operators.each_with_index do |operator, index|
      values += list_of_values[index + 1]
      values = values.uniq if operator == "UNION"
    end
    values.size.to_u8
  end

  # The values of s.a for which EXISTS(the query) is true.
  def self.matching(selects : Array(String), operators : Array(String), skipped : UInt8?) : Array(Int32)
    return [] of Int32 unless skipped
    [1, 2].select { |a| row_count(selects.map { |select_text| SELECTS[select_text][a - 1] }, operators) > skipped }
  end

  def self.numbers(list : Array(Int32)) : Array(Array(Int64))
    list.map { |number| [number.to_i64] }
  end

  # Holds every statement with EXISTS(*query*) to the rows *matching*.
  def self.expect(answers : StatedAnswers, query : String, matching : Array(Int32)) : Nil
    others = [1, 2] - matching
    answers.expect("SELECT a FROM s WHERE EXISTS(#{query}) ORDER BY a", numbers(matching))
    answers.expect("SELECT a FROM s WHERE NOT EXISTS(#{query}) ORDER BY a", numbers(others))
    answers.expect("SELECT EXISTS(#{query}) FROM s ORDER BY a", numbers([1, 2].map { |a| matching.includes?(a) ? 1 : 0 }))
    ["UPDATE v SET b = 9", "DELETE FROM v"].each do |write|
      written(answers, "#{write} WHERE EXISTS(#{query})", "SELECT a FROM l ORDER BY a", matching)
    end
    written(answers, "UPDATE s SET b = 9 WHERE EXISTS(#{query})", "SELECT a FROM s WHERE b = 9 ORDER BY a", matching)
    written(answers, "DELETE FROM s WHERE EXISTS(#{query})", "SELECT a FROM s ORDER BY a", others)
  end

  private def self.written(answers : StatedAnswers, write : String, read : String, list : Array(Int32)) : Nil
    answers.run(["BEGIN", write])
    answers.about("After #{write}:")
    answers.expect(read, numbers(list))
    answers.about("")
    answers.run(["ROLLBACK"])
  end
end

describe "EXISTS over a compound query next to C SQLite (#427)" do
  ["UNION ALL", "UNION"].each do |operator|
    {
      "whose last SELECT is empty"  => ["SELECT 1", "SELECT a FROM s WHERE 0"],
      "whose first SELECT is empty" => ["SELECT a FROM s WHERE 0", "SELECT 1"],
    }.each do |which, selects|
      ExistsCompound::KINDS.each do |kind|
        StatedAnswers.check "is true over a #{operator} #{which}, in a SELECT, a view's UPDATE and a table's DELETE and UPDATE#{kind}", ExistsCompound.setup(kind) do |answers|
          ExistsCompound.expect(answers, selects.join(" #{operator} "), [1, 2])
        end
      end
    end
  end

  # One, two and three SELECTs with every operator between them and every end.
  ExistsCompound::KINDS.each do |kind|
    (1..3).each do |size|
      StatedAnswers.check "is true when the whole query returns a row, in every combination of #{size} SELECT#{"s" if size > 1}#{kind}", ExistsCompound.setup(kind) do |answers|
        list_of_operators = ["UNION ALL", "UNION"].repeated_permutations(size - 1)
        ExistsCompound::SELECTS.keys.each_repeated_permutation(size) do |selects|
          list_of_operators.each do |operators|
            text = selects.zip([""] + operators).join { |select_text, operator| operator.empty? ? select_text : " #{operator} #{select_text}" }
            ExistsCompound::TAILS.each do |tail, skipped|
              ExistsCompound.expect(answers, text + tail, ExistsCompound.matching(selects, operators, skipped))
            end
          end
        end
      end
    end
  end
end
