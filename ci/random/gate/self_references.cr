require "../grant/spec/support/sqlite_engine/replace_workload"
require "./key_forms"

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

  # The workload of *seed* of any set: this class's own, `KeyForms`' or `ReplaceWorkload`'s.
  def self.workload(kind : String, seed : UInt64) : Array(String)
    return KeyForms.statements(seed) if kind == "forms"
    kind.in?("selfrefs", "deferred", "actions", "differences", "orphans", "rebuild", "numbers") ? of_kind(kind, seed) : ReplaceWorkload.of_kind(kind, seed)
  end

  # The workload of *seed*, the same on every machine.
  def self.of_kind(kind : String, seed : UInt64) : Array(String)
    workload = new(Random::PCG32.new(seed))
    case kind
    when "deferred"    then workload.deferred
    when "actions"     then workload.actions
    when "differences" then workload.differences
    when "orphans"     then workload.orphans
    when "rebuild"     then workload.rebuild
    when "numbers"     then workload.numbers
    else                    workload.statements
    end
  end

  # Runs the workload on both sides and returns the first statement the engine
  # answers wrongly, or nil.
  def self.fault(list_of_statements : Array(String)) : String?
    judge = Judge.new(list_of_statements)
    ReplaceDifferential.with_pair do |pair|
      list_of_statements.each do |sql|
        expected = judge.right_answer(pair.c_connection, sql)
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

  # Gives each statement its right answer from the rows alone, with C's
  # foreign_keys OFF. In a transaction a deferred key's violations wait for
  # COMMIT, and so do all of them under defer_foreign_keys, which COMMIT and
  # ROLLBACK turn off.
  private class Judge
    @in_transaction = false
    @defers_all = false
    @list_of_deferred : Array(String)

    def initialize(list_of_statements : Array(String))
      @list_of_deferred = list_of_statements.compact_map { |sql| sql[/\ACREATE TABLE (\w+)\(.*DEFERRABLE INITIALLY DEFERRED/, 1]? }
    end

    # The error the statement must have, or nil; C's file then holds the rows
    # that must be there.
    def right_answer(connection : SQLiteQueryOracle::Connection, sql : String) : String?
      case sql
      when .starts_with?("PRAGMA defer") then @defers_all = sql.ends_with?("ON")
      when .starts_with?("PRAGMA")
      when "COMMIT", "ROLLBACK"       then return end_of_transaction(connection, sql)
      when /\A(UPDATE|INSERT|DELETE)/ then return write(connection, sql)
      else
        error = connection.query(sql).error
        @in_transaction ||= sql == "BEGIN"
        return error
      end
      nil
    end

    private def end_of_transaction(connection : SQLiteQueryOracle::Connection, sql : String) : String?
      return FOREIGN_KEY_ERROR if sql == "COMMIT" && @in_transaction && !tables_with_violations(connection).empty?
      @in_transaction = @defers_all = false
      connection.query(sql).error
    end

    # An immediate key refuses a statement that leaves more rows without their
    # parent than there were, for defer_foreign_keys = OFF can leave some behind.
    private def write(connection : SQLiteQueryOracle::Connection, sql : String) : String?
      before = tables_with_violations(connection)
      connection.query("SAVEPOINT one")
      error = connection.query(sql).error
      found = tables_with_violations(connection)
      if @in_transaction
        before, found = [before, found].map { |tables| tables.reject { |table| @defers_all || @list_of_deferred.includes?(table) } }
      end
      unless error || found.size <= before.size
        connection.query("ROLLBACK TO one")
        error = FOREIGN_KEY_ERROR
      end
      connection.query("RELEASE one")
      error
    end

    private def tables_with_violations(connection : SQLiteQueryOracle::Connection) : Array(String)
      check = connection.query("PRAGMA foreign_key_check")
      check.error.try { |error| raise error }
      check.list_of_rows.map(&.first.to_s)
    end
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

  # Rows that had no parent before the workload, written with foreign_keys OFF.
  # With them ON no statement may add another, and none is refused for one it
  # does not touch.
  def orphans : Array(String)
    list = actions
    list[0] = "PRAGMA foreign_keys = OFF"
    start = list.index!(&.starts_with?("INSERT INTO t(id, a, b, d) VALUES (1, 1, 1,")) + 1
    left = [["INSERT INTO t(id, a, b, d) VALUES (8, 8, 8, 77)"], ["DELETE FROM t WHERE id = 1"], ["INSERT INTO c VALUES (66, 7)", "UPDATE t SET d = 9 WHERE id = 2"], ["DELETE FROM t WHERE id = 2", "INSERT INTO c VALUES (2, 8)"]].sample(@random)
    list.insert_all(start, left + ["PRAGMA foreign_keys = ON"])
  end

  # What a migration does: in one transaction with deferred keys t is made again
  # (new table, copy, DROP, RENAME, or the other two orders), with writes around it.
  def rebuild : Array(String)
    parent = ["id", "a"].sample(@random)
    action = ["", " ON DELETE CASCADE", " ON DELETE SET NULL", " ON DELETE CASCADE ON UPDATE CASCADE"].sample(@random)
    waits = @random.rand(3) == 0 ? "" : " DEFERRABLE INITIALLY DEFERRED"
    columns = "(id INTEGER PRIMARY KEY, a UNIQUE, b, d#{" REFERENCES t(#{parent})#{action}#{waits}" if @random.rand(3) > 0})"
    list = ["PRAGMA foreign_keys = ON", "CREATE TABLE t#{columns}", "CREATE TABLE c(x REFERENCES t(#{parent})#{action}#{waits}, y)",
            "INSERT INTO t(id, a, b, d) VALUES (1, 1, 1, NULL), (2, 2, 2, NULL), (3, 3, 3, 1)"]
    list << "INSERT INTO c VALUES (#{number}, 0)" if @random.rand(4) > 0
    list << "INSERT INTO c VALUES (1, 1), (2, 2)" if @random.rand(2) == 0
    list << "BEGIN"
    list << "PRAGMA defer_foreign_keys = ON" if waits.empty? || @random.rand(3) == 0
    list << plain_write if @random.rand(3) == 0
    copy = "SELECT id, a, b, d FROM %s#{["", "", " WHERE id <> 1", " WHERE id <> 3"].sample(@random)}"
    case @random.rand(4)
    when 0, 1 then list << "CREATE TABLE t_new#{columns}" << "INSERT INTO t_new(id, a, b, d) #{copy % "t"}" << "DROP TABLE t" << "ALTER TABLE t_new RENAME TO t"
    when 2    then list << "CREATE TABLE t_copy(id, a, b, d)" << "INSERT INTO t_copy(id, a, b, d) #{copy % "t"}" << "DROP TABLE t" << "CREATE TABLE t#{columns}" << "INSERT INTO t(id, a, b, d) SELECT id, a, b, d FROM t_copy" << "DROP TABLE t_copy"
    else           list << "PRAGMA legacy_alter_table = ON" << "ALTER TABLE t RENAME TO t_old" << "PRAGMA legacy_alter_table = OFF" << "CREATE TABLE t#{columns}" << "INSERT INTO t(id, a, b, d) #{copy % "t_old"}" << "DROP TABLE t_old"
    end
    list << plain_write if @random.rand(3) == 0
    list << "COMMIT" << "ROLLBACK" << plain_write << plain_write
  end

  private def plain_write : String
    ["UPDATE t SET a = #{number + 4} WHERE id = #{number}", "INSERT INTO c VALUES (#{value}, 5)", "DELETE FROM t WHERE id = #{number}", "INSERT INTO t(id, a, b, d) VALUES (#{number + 4}, #{number + 4}, 0, #{value})",
     "UPDATE t SET d = #{value} WHERE id = #{number}", "DELETE FROM c WHERE x = #{number}"].sample(@random)
  end

  # What the engine does otherwise than C on purpose (#382): rows that are their
  # own parent through a type or a collation, BEFORE triggers that move a key, and
  # rows stored without a parent while foreign_keys was OFF.
  def differences : Array(String)
    @random.rand(3) == 0 ? own_parents_by_type : moved_keys
  end

  private def own_parents_by_type : Array(String)
    types = ["", " TEXT", " TEXT COLLATE NOCASE", " INTEGER", " REAL", " BLOB"]
    action = ["", " ON DELETE SET NULL", " ON DELETE CASCADE ON UPDATE CASCADE", " ON UPDATE SET NULL"].sample(@random)
    without_rowid = " WITHOUT ROWID" if @random.rand(3) == 0
    text = -> { ["5", "'5'", "5.0", "'5.0'", "'x'", "'X'", "x'35'", "6", "NULL"].sample(@random) }
    list = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id PRIMARY KEY, a#{types.sample(@random)} UNIQUE, d#{types.sample(@random)} REFERENCES t(a)#{action}#{" DEFERRABLE INITIALLY DEFERRED" if @random.rand(4) == 0})#{without_rowid}"]
    (3 + @random.rand(4)).times do
      list << case @random.rand(5)
      when 0, 1 then "INSERT INTO t(id, a, d) VALUES (#{number}, #{text.call}, #{text.call})"
      when 2    then "INSERT OR REPLACE INTO t(id, a, d) VALUES (#{number}, #{text.call}, #{text.call})"
      when 3    then "UPDATE t SET d = #{text.call} WHERE id = #{number}"
      else           "UPDATE t SET a = #{text.call} WHERE id = #{number}"
      end
    end
    list
  end

  # Keys that are equal only as numbers ('5' and '5.0'), in either order, on a t
  # whose reference has another type than its key (#413): two rows in one INSERT,
  # REPLACE, and an UPDATE that sets the key and the reference together.
  def numbers : Array(String)
    key = -> { ["'5'", "'5.0'", "5", "5.0"].sample(@random) }
    reference = -> { ["'5'", "'5.0'", "5", "5.0", "'x'", "x'35'", "6", "9", "NULL"].sample(@random) }
    row = -> { "(#{number}, #{key.call}, #{reference.call})" }
    keys = [" ON DELETE SET NULL", " ON DELETE CASCADE ON UPDATE CASCADE", " ON UPDATE SET NULL", "", ""].sample(@random)
    keys += " DEFERRABLE INITIALLY DEFERRED" if @random.rand(3) == 0
    list = ["PRAGMA foreign_keys = ON",
            "CREATE TABLE t(id PRIMARY KEY, a#{[" TEXT", " TEXT", "", " REAL"].sample(@random)} UNIQUE, d#{[" REAL", " REAL", "", " TEXT", " NUMERIC"].sample(@random)} REFERENCES t(a)#{keys})#{" WITHOUT ROWID" if @random.rand(4) == 0}"]
    (2 + @random.rand(4)).times do
      write = case @random.rand(6)
              when 0 then "INSERT#{" OR REPLACE" if @random.rand(3) == 0} INTO t(id, a, d) VALUES #{row.call}, #{row.call}"
              when 1 then "INSERT INTO t(id, a, d) VALUES #{row.call}"
              when 2 then "INSERT OR REPLACE INTO t(id, a, d) VALUES #{row.call}"
              when 3 then "UPDATE t SET a = #{key.call}, d = #{reference.call} WHERE id = #{number}"
              when 4 then "UPDATE t SET a = #{key.call} WHERE id = #{number}"
              else        "UPDATE t SET d = #{reference.call} WHERE id = #{number}"
              end
      list.concat(@random.rand(5) == 0 ? ["BEGIN", write, "INSERT INTO t(id, a, d) VALUES #{row.call}", "COMMIT", "ROLLBACK"] : [write])
    end
    list
  end

  private def moved_keys : Array(String)
    on_delete, on_update = ["", " ON DELETE CASCADE", " ON DELETE SET NULL"].sample(@random), ["", " ON UPDATE CASCADE", " ON UPDATE SET NULL"].sample(@random)
    event, time = ["UPDATE", "DELETE"].sample(@random), ["BEFORE", "BEFORE", "AFTER"].sample(@random)
    list = ["PRAGMA foreign_keys = OFF", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b, d REFERENCES t(a)#{on_delete})",
            "CREATE TABLE c(x REFERENCES t(a)#{on_delete}#{on_update}#{" DEFERRABLE INITIALLY DEFERRED" if @random.rand(4) == 0}, y)",
            "INSERT INTO t(id, a, b, d) VALUES (1, 1, 1, NULL), (2, 2, 2, #{["NULL", "1", "2"].sample(@random)})",
            "INSERT INTO c VALUES (1, 1)"]
    list << "INSERT INTO c VALUES (#{5 + @random.rand(3)}, 2)" if @random.rand(2) == 0
    moved = 5 + @random.rand(3)
    list << "CREATE TRIGGER r0 #{time} #{event} ON t WHEN old.a = 1 BEGIN #{["UPDATE t SET a = #{moved} WHERE id = old.id", "UPDATE t SET a = #{moved} WHERE a = 1", "UPDATE t SET b = 9 WHERE id = old.id"].sample(@random)}; END"
    list << "PRAGMA foreign_keys = ON"
    (2 + @random.rand(4)).times do
      list << case @random.rand(6)
      when 0, 1 then "UPDATE t SET a = #{5 + @random.rand(6)} WHERE id = #{1 + @random.rand(2)}"
      when 2    then "DELETE FROM t WHERE id = #{1 + @random.rand(2)}"
      when 3    then "UPDATE t SET b = 3"
      when 4    then "UPDATE OR REPLACE t SET a = 2 WHERE id = 1"
      else           "INSERT INTO t(id, a, b, d) VALUES (#{number}, #{number}, 0, NULL) ON CONFLICT DO NOTHING"
      end
    end
    list
  end

  # Upserts, REPLACE and UPDATEs on a t that names itself with actions on DELETE
  # and UPDATE, some fired from a trigger. C runs them with its foreign keys ON.
  def actions : Array(String)
    parent = ["id", "a", "b"].sample(@random)
    other = ["id", "a", "b"].sample(@random)
    list_of_actions = ["", " SET NULL", " SET DEFAULT", " CASCADE", " SET NULL"]
    on_delete, on_update = list_of_actions.sample(@random), list_of_actions.sample(@random)
    keys = "#{" ON DELETE#{on_delete}" unless on_delete.empty?}#{" ON UPDATE#{on_update}" unless on_update.empty?}"
    kind = ["INTEGER PRIMARY KEY", "INTEGER PRIMARY KEY", "PRIMARY KEY"].sample(@random)
    without_rowid = " WITHOUT ROWID" if @random.rand(4) == 0
    list = ["PRAGMA foreign_keys = ON", "CREATE TABLE log(x)",
            "CREATE TABLE t(id #{kind}, a UNIQUE#{conflict_clause}, b UNIQUE, d REFERENCES t(#{parent})#{keys}#{" DEFERRABLE INITIALLY DEFERRED" if @random.rand(4) == 0})#{without_rowid}",
            "CREATE TABLE c(x REFERENCES t(#{other})#{[" ON DELETE CASCADE ON UPDATE CASCADE", " ON DELETE SET NULL", ""].sample(@random)}, y)"]
    list.concat(indexes)
    list << "INSERT INTO t(id, a, b, d) VALUES (1, 1, 1, #{["NULL", "1"].sample(@random)}), (2, 2, 2, #{["NULL", "1", "2"].sample(@random)}), (3, 3, 3, #{["NULL", "1", "2"].sample(@random)})"
    list << "INSERT INTO c VALUES (#{1 + @random.rand(3)}, 0)" if @random.rand(2) == 0
    if @random.rand(4) == 0
      body = ["UPDATE t SET a = old.a WHERE id = 1", "DELETE FROM t WHERE id = 2", "UPDATE t SET #{parent} = 9 WHERE id = 3", "INSERT INTO t(id, a, b, d) VALUES (7, 7, 7, 1) ON CONFLICT DO NOTHING"].sample(@random)
      list << "CREATE TRIGGER r0 #{["BEFORE", "AFTER"].sample(@random)} #{["DELETE", "UPDATE"].sample(@random)} ON t WHEN (SELECT count(*) FROM log) < 12 BEGIN INSERT INTO log VALUES ('r0'); #{body}; END"
    end
    (3 + @random.rand(5)).times do
      list.concat(@random.rand(5) == 0 ? ["BEGIN", write_with_action, write_with_action, "COMMIT", "ROLLBACK"] : [write_with_action])
    end
    list
  end

  private def write_with_action : String
    row = number
    replace = ["", "", " OR REPLACE"].sample(@random)
    set = ["id", "a", "b", "d", "d"].sample(1 + @random.rand(2), @random).uniq!.join(", ") { |name| "#{name} = #{value}" }
    case @random.rand(8)
    when 0, 1, 2 then "INSERT#{replace} INTO t(id, a, b, d) VALUES (#{value}, #{value}, #{value}, #{value}) ON CONFLICT(#{["id", "a", "b"].sample(@random)}) DO UPDATE SET #{set}"
    when 3       then "INSERT OR REPLACE INTO t(id, a, b, d) VALUES (#{value}, #{value}, #{value}, #{value})"
    when 4       then "INSERT INTO t(id, a, b, d) VALUES (#{row + 40}, #{row + 40}, #{row + 40}, #{value})"
    when 5       then "UPDATE#{replace} t SET #{set}"
    when 6       then "UPDATE#{replace} t SET #{set} WHERE id = #{row}"
    else              ["DELETE FROM t WHERE id = #{row}", "UPDATE c SET x = #{row}"].sample(@random)
    end
  end

  # Most often a key some row has.
  private def value : UInt8
    @random.rand(4) == 0 ? 5_u8 + @random.rand(5).to_u8 : 1_u8 + @random.rand(3).to_u8
  end

  # Transactions of one to three statements over deferred keys that refer to the
  # own row and to another key of it, in the form of the 1,490 transactions that
  # were used to review #462. Added to it: keys that only defer_foreign_keys
  # defers, and savepoints. A COMMIT that must fail leaves the transaction open,
  # and the ROLLBACK after it ends it.
  def deferred : Array(String)
    own_key, other_key = ["id", "a", "b"].sample(@random), ["id", "a", "b"].sample(@random)
    own_clause, other_clause = deferred_clause, deferred_clause
    index = ["", "", "(d)", "(d, b)", "(b, d)", "(a, d)"].sample(@random)
    list = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, n, d REFERENCES t(#{own_key})#{own_clause})"]
    list << "CREATE INDEX x ON t#{index}" unless index.empty?
    list << "CREATE TABLE c(x REFERENCES t(#{other_key})#{other_clause}, y)" << "INSERT INTO t(id, a, b, n) VALUES (1, 1, 1, 0), (2, 2, 2, 0), (3, 3, 3, 0)"
    (1..3).each do |row|
      parent = [nil, row, 1 + @random.rand(3)].sample(@random)
      list << "UPDATE t SET d = #{parent} WHERE id = #{row}" if parent
    end
    list << "INSERT INTO c VALUES (#{1 + @random.rand(3)}, 0)"
    (1_u8 + @random.rand(2).to_u8).times { |number| list.concat(transaction(number)) }
    list
  end

  private def transaction(number : UInt8) : Array(String)
    writes = Array.new(1 + @random.rand(3)) { |position| write_in_transaction(10_u8 * number + position.to_u8 + 1_u8) }
    if @random.rand(3) == 0
      undone = [write_in_transaction(10_u8 * number + 8_u8), write_in_transaction(10_u8 * number + 9_u8)].first(1 + @random.rand(2))
      writes.insert_all(@random.rand(writes.size + 1), ["SAVEPOINT s"] + undone + (@random.rand(4) == 0 ? [] of String : ["ROLLBACK TO s"]) + ["RELEASE s"])
    end
    return ["BEGIN"] + writes + ["COMMIT", "ROLLBACK"] unless @random.rand(3) == 0
    writes.insert(1 + @random.rand(writes.size), "PRAGMA defer_foreign_keys = OFF") if @random.rand(3) == 0
    start = ["BEGIN", "PRAGMA defer_foreign_keys = ON"]
    start + writes + ["COMMIT", "ROLLBACK"]
  end

  private def write_in_transaction(number : UInt8) : String
    row = 1 + @random.rand(3)
    case @random.rand(8)
    when 0 then "INSERT INTO c VALUES (#{1 + @random.rand(9)}, #{number})"
    when 1 then "DELETE FROM t WHERE id = #{row}"
    when 2 then "UPDATE t SET a = a, n = 1"
    when 3 then ["DELETE FROM c WHERE x = #{row}", "UPDATE c SET x = #{row}", "UPDATE t SET d = #{row} WHERE id = #{1 + @random.rand(3)}"].sample(@random)
    else
      names = ["a", "b", "n"].sample(1 + @random.rand(3), @random)
      "UPDATE t SET #{names.join(", ") { |name| "#{name} = #{@random.rand(10) < 6 ? row : ["7", "8", "NULL"].sample(@random)}" }} WHERE id = #{row}"
    end
  end

  private def deferred_clause : String
    @random.rand(4) == 0 ? "" : " DEFERRABLE INITIALLY DEFERRED"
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
