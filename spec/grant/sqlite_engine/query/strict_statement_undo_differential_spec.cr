require "../../../support/sqlite_engine/stated_answers"

# A STRICT table refuses a value its column's type cannot hold (#393).
#
# The rule: the statement that meets such a value fails whole. It leaves no
# row it wrote before, whichever row held the value and whatever its OR clause
# says; what the transaction did earlier stays, and COMMIT succeeds. A value
# that converts without loss is stored in the column's type.
#
# C SQLite 3.51.0 kept the earlier rows inside a transaction, unless a NOT NULL
# check gave the statement a journal. 3.55.0 always gives it one
# (sqlite3MayAbort in sqlite3TableAffinity).
module StrictStatementUndo
  # A value as SQL writes it, and what an INT column holds of it, or the type
  # named by the refusal.
  VALUES = {
    "'x'"   => "TEXT",
    "1.5"   => "REAL",
    "x'00'" => "BLOB",
    "'7'"   => 7_i64,
    "7.0"   => 7_i64,
  }

  CONFLICTS = ["", "OR ABORT", "OR FAIL", "OR IGNORE", "OR REPLACE", "OR ROLLBACK"]
  # What opens and ends the scope the statement runs in.
  SCOPES = {"no transaction" => nil, "a transaction" => {"BEGIN", "COMMIT"}, "a savepoint" => {"SAVEPOINT s", "RELEASE s"}}
  WRITES = ["VALUES", "SELECT", "UPDATE"]

  def self.create(type : String, without_rowid : Bool) : Array(String)
    ["CREATE TABLE t(k INTEGER PRIMARY KEY, a #{type}, b ANY) STRICT#{", WITHOUT ROWID" if without_rowid}",
     "CREATE TABLE source(k INTEGER PRIMARY KEY, a)"]
  end

  # The statement that writes *list_of_values* to rows 1 to 3 of t, in order.
  def self.write(kind : String, conflict : String, list_of_values : Array(String)) : String
    case kind
    when "VALUES" then "INSERT #{conflict} INTO t(k, a) VALUES #{list_of_values.map_with_index(1) { |value, key| "(#{key}, #{value})" }.join(", ")}"
    when "SELECT" then "INSERT #{conflict} INTO t(k, a) SELECT k, a FROM source ORDER BY k"
    else               "UPDATE #{conflict} t SET a = b WHERE k < 9"
    end
  end
end

describe "A wrong-type value in a STRICT table next to C SQLite (#393)" do
  ["INT", "INT NOT NULL"].each do |type|
    {true, false}.each do |in_transaction|
      where = in_transaction ? "inside a transaction" : "outside a transaction"
      refused = "cannot store TEXT value in INT column t.a"
      StatedAnswers.check "undoes the rows an INSERT wrote before, a #{type}, #{where}", ["CREATE TABLE t(a #{type}) STRICT"] do |answers|
        answers.run(["BEGIN"]) if in_transaction
        answers.expect("INSERT INTO t VALUES (1), (2), ('x')", refused)
        answers.run(["COMMIT"]) if in_transaction
        answers.expect("SELECT a FROM t", StatedAnswers::Rows.new)
      end
      StatedAnswers.check "undoes the rows an UPDATE changed before, a #{type}, #{where}",
        ["CREATE TABLE t(a #{type}, b ANY) STRICT", "INSERT INTO t VALUES (1, 5), (2, 6), (3, 'x')"] do |answers|
        answers.run(["BEGIN"]) if in_transaction
        answers.expect("UPDATE t SET a = b", refused)
        answers.run(["COMMIT"]) if in_transaction
        answers.expect("SELECT a FROM t ORDER BY rowid", [[1_i64], [2_i64], [3_i64]])
      end
    end
  end

  # Every write, OR clause, scope, value and place of the value in the
  # statement, for each column and kind of table.
  ["INT", "INT NOT NULL"].cartesian_product([false, true]).each do |type, without_rowid|
    StatedAnswers.check "leaves no row of the failed statement in any combination, a #{type}, #{without_rowid ? "WITHOUT ROWID" : "rowid table"}",
      ["PRAGMA synchronous = OFF"] + StrictStatementUndo.create(type, without_rowid) do |answers|
      StrictStatementUndo::VALUES.keys.cartesian_product([0, 1, 2]).each do |value, place|
        list_of_values = ["4", "5", "6"]
        list_of_values[place] = value
        rows = list_of_values.map_with_index(1) { |text, key| "(#{key}, #{text})" }.join(", ")
        answers.run(["DELETE FROM source", "INSERT INTO source VALUES #{rows}"])
        StrictStatementUndo::WRITES.cartesian_product(StrictStatementUndo::CONFLICTS, StrictStatementUndo::SCOPES.keys).each do |kind, conflict, scope|
          before = [] of Array(Int64)
          if kind == "UPDATE"
            answers.run(["INSERT INTO t SELECT k, 0, a FROM source"])
            before = [[1_i64, 0_i64], [2_i64, 0_i64], [3_i64, 0_i64]]
          end
          answers.about("#{scope}, #{value} in row #{place + 1}:")
          marks = StrictStatementUndo::SCOPES[scope]
          # A row of the same transaction that the failure leaves alone.
          answers.run([marks[0], "INSERT INTO t VALUES (9, 9, NULL)"]) if marks
          stored = StrictStatementUndo::VALUES[value]
          sql = StrictStatementUndo.write(kind, conflict, list_of_values)
          if stored.is_a?(String)
            answers.expect(sql, "cannot store #{stored} value in INT column t.a")
            after = before
          else
            answers.run([sql])
            after = [[1_i64, 4_i64], [2_i64, 5_i64], [3_i64, 6_i64]]
            after[place][1] = stored
          end
          answers.run([marks[1]]) if marks
          after += [[9_i64, 9_i64]] if marks
          answers.expect("SELECT k, a FROM t ORDER BY k", after)
          answers.run(["DELETE FROM t"])
        end
      end
    end
  end
end
