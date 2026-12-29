require "../../../support/sqlite_engine/stated_answers"

# A partial index whose WHERE compares with a REAL. Without an ORDER BY the
# rows come in the order of what the statement reads: y from the index, id
# from the table.
describe "a partial index on a REAL" do
  setup = [
    "CREATE TABLE t (id INTEGER PRIMARY KEY, x REAL, y TEXT)",
    "CREATE INDEX t_part ON t (y) WHERE x = 1.5",
    "INSERT INTO t VALUES (1, 1.5, 'a'), (2, 1, 'b'), (3, 1.5, 'c'), (4, NULL, 'd'), (5, 1.50, 'b')",
  ]

  StatedAnswers.check "is read for the number its WHERE names", setup do |answers|
    answers.expect("SELECT id FROM t WHERE x = 1.5 AND y > ''", [[1_i64], [5_i64], [3_i64]])
    answers.expect("SELECT id FROM t WHERE x = 1.5 AND y > '' ORDER BY id", [[1_i64], [3_i64], [5_i64]])
  end

  StatedAnswers.check "hides no row from the same number written another way, or from another number", setup do |answers|
    answers.expect("SELECT id FROM t WHERE x = 1.50 AND y > '' ORDER BY id", [[1_i64], [3_i64], [5_i64]])
    answers.expect("SELECT id FROM t WHERE x = 1 AND y > ''", [[2_i64]])
  end
end
