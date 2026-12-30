require "spec"
require "../../../support/sqlite_engine/foreign_key_truth"
require "../../../support/sqlite_engine/replace_differential"

# The parent of every new row is looked up, whatever the statement did before
# (#421, #422). C SQLite 3.55.0 does so too, but it takes the reference an
# UPDATE read off its count after the UPDATE's own REPLACE has cleared it, and
# `PRAGMA defer_foreign_keys = OFF` sets that count to zero. So it still stores
# rows without a parent there, which the engine refuses: a named difference
# (#382, 8.2 and 8.6). `same_table_reads_differential_spec.cr` holds the trigger
# orders of #155 beside C.
private module NewParentFixture
  alias Query = Grant::SQLiteEngine::Query

  ON = "PRAGMA foreign_keys = ON"

  def self.session : Query::Session
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
  end

  def self.run(session : Query::Session, sql : String) : Nil
    query = session.prepare(sql)
    while query.step
    end
  end

  # A session in which *list_of_statements* ran with foreign_keys ON.
  def self.session_after(*list_of_statements : String) : Query::Session
    session = self.session
    run(session, ON)
    list_of_statements.each { |sql| run(session, sql) }
    session
  end

  def self.rows(session : Query::Session, sql : String) : Array(String)
    query = session.prepare(sql)
    rows = [] of String
    while query.step
      rows << query.row.join('|')
    end
    rows
  end

  # Registers one example: the last of *list_of_statements* is refused for a
  # foreign key, or accepted; the rows left agree; and C does the same, unless
  # *c_keeps_an_orphan*. Without *beside_c*, C's rows differ and only the truth
  # is asked.
  def self.check(description : String, refused : Bool, list_of_statements : Array(String), beside_c : Bool = true, c_keeps_an_orphan : Bool = false) : Nil
    it "#{refused ? "refuses" : "accepts"} #{description}" do
      session = self.session
      list_of_statements[0...-1].each { |sql| run(session, sql) }
      error = begin
        run(session, list_of_statements.last)
      rescue failure : Query::ConstraintError
        failure.message
      end
      error.should eq(refused ? ForeignKeyTruth::REFUSED : nil)
      ForeignKeyTruth.check(list_of_statements).should be_nil
      if beside_c && SQLiteEngineReferenceLibrary.linked?
        result = ReplaceDifferential.run(list_of_statements)
        result.difference.should be_nil
        result.list_of_named.should eq(c_keeps_an_orphan ? [ReplaceDifferential::Named::CKeptAnOrphan] : [] of ReplaceDifferential::Named)
      end
    end
  end

  # A WITHOUT ROWID table whose PRIMARY KEY is ON CONFLICT REPLACE (C
  # lists it after k and the newer u), with unique k and REPLACE index u:
  # the table and its k and u rules.
  def self.keyless_table : {Grant::SQLiteEngine::Query::WriteTable, Grant::SQLiteEngine::Query::IndexRule, Grant::SQLiteEngine::Query::IndexRule}
    session = self.session
    run(session, "CREATE TABLE p(id INT PRIMARY KEY ON CONFLICT REPLACE, k INTEGER UNIQUE, u INTEGER UNIQUE ON CONFLICT REPLACE) WITHOUT ROWID")
    table = session.write_table("p") || raise "no table p"
    rules = table.list_of_indexes
    k = rules.find { |rule| rule.layout.list_of_key_positions.first? == 1 } || raise "no index on k"
    u = rules.find { |rule| rule.layout.list_of_key_positions.first? == 2 } || raise "no index on u"
    {table, k, u}
  end

  # The check order of an upsert with *clauses* on *table*.
  def self.upsert_order(table : Grant::SQLiteEngine::Query::WriteTable, clauses : String) : Array(Grant::SQLiteEngine::Query::IndexRule?)
    statement = Grant::SQLiteEngine::SQL::Parser.parse("INSERT INTO p VALUES (1, 1, 1) #{clauses}")
    raise "not an INSERT" unless statement.is_a?(Grant::SQLiteEngine::SQL::Insert)
    plan = Grant::SQLiteEngine::Query::UpsertPlan.compile(table, statement.upserts, "p") || raise "no upsert"
    plan.list_of_rules_in_check_order(table)
  end

  # Three foreign keys on one child column, the third written as the first.
  def self.sibling_rules : Array(Grant::SQLiteEngine::Query::ForeignKeyRule)
    session = self.session
    run(session, "CREATE TABLE q(a UNIQUE, b UNIQUE)")
    run(session, "CREATE TABLE s(x REFERENCES q(a) ON DELETE SET NULL REFERENCES q(b) REFERENCES q(a) ON DELETE SET NULL)")
    (session.write_table("s") || raise "no table s").list_of_foreign_keys
  end
end

describe Grant::SQLiteEngine::Query::WriteRun do
  describe "a new row's parent" do
    on = NewParentFixture::ON

    # An upsert codes its ON UPDATE action before the INSERT's own check.
    upsert = [on, "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, v, d REFERENCES t(a) ON UPDATE SET NULL)"]
    NewParentFixture.check("an upsert's new row whose parent is missing", true, upsert + ["INSERT INTO t VALUES (5, 7, 0, 6) ON CONFLICT(a) DO UPDATE SET a = excluded.a"])
    NewParentFixture.check("an upsert's new row that is its own parent", false, upsert + ["INSERT INTO t VALUES (5, 7, 0, 7) ON CONFLICT(a) DO UPDATE SET a = excluded.a"])

    rowid = [on, "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(id) ON UPDATE SET NULL)"]
    NewParentFixture.check("an upsert on the rowid whose new row's parent is missing", true,
      rowid + ["INSERT INTO t VALUES (8, 1, 1) ON CONFLICT(id) DO UPDATE SET id = excluded.id"])

    {"SET NULL", "SET DEFAULT", "CASCADE", "NO ACTION"}.each do |action|
      {"", " DEFERRABLE INITIALLY DEFERRED"}.each do |deferred|
        key = "ON DELETE #{action}#{deferred}"
        table = [on, "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(a) #{key})"]
        NewParentFixture.check("INSERT OR REPLACE of a row whose parent is missing, #{key}", true, table + ["INSERT OR REPLACE INTO t VALUES (1, 1, 99)"])
        NewParentFixture.check("INSERT OR REPLACE of a row before its parent, #{key}", false, table + ["INSERT OR REPLACE INTO t VALUES (1, 1, 2), (2, 2, NULL)"])

        # The REPLACE deletes the parent of the row the UPDATE moves.
        next if action == "CASCADE"
        c_keeps_an_orphan = action.starts_with?("SET")
        pair = table + ["INSERT INTO t VALUES (2, 2, NULL), (1, 1, 2)"]
        NewParentFixture.check("an UPDATE onto the id of the row's own parent, #{key}", true, pair + ["UPDATE OR REPLACE t SET id = 2 WHERE id = 1"], c_keeps_an_orphan: c_keeps_an_orphan)
        NewParentFixture.check("that UPDATE when it clears the reference, #{key}", false, pair + ["UPDATE OR REPLACE t SET id = 2, d = NULL WHERE id = 1"])
        NewParentFixture.check("that UPDATE when the row takes its parent's key, #{key}", false, pair + ["UPDATE OR REPLACE t SET id = 2, a = 2 WHERE id = 1"])
        {"(2, 2, 2), (4, 3, 2)", "(2, 2, NULL), (4, 3, 2)"}.each do |rows|
          NewParentFixture.check("an UPDATE of the rows #{rows} to one id, #{key}", true, table + ["INSERT INTO t VALUES #{rows}", "UPDATE OR REPLACE t SET id = 3"], c_keeps_an_orphan: c_keeps_an_orphan)
        end
      end
    end

    # A REPLACE beside an upsert, whose UPDATE codes no action.
    NewParentFixture.check("INSERT OR REPLACE with an upsert, whose new row's parent is missing", true,
      [on, "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, d REFERENCES t(id) ON DELETE SET NULL)", "INSERT INTO t VALUES (1, 1, 1, NULL)",
       "INSERT OR REPLACE INTO t VALUES (3, 1, 1, 2) ON CONFLICT(a) DO UPDATE SET d = 6"])
    {"SET NULL", "SET DEFAULT"}.each do |action|
      without_rowid = [on, "CREATE TABLE t(id PRIMARY KEY, a UNIQUE, d REFERENCES t(a) ON DELETE #{action}) WITHOUT ROWID", "INSERT INTO t VALUES (2, 2, 2), (1, 1, 2)"]
      NewParentFixture.check("a WITHOUT ROWID UPDATE onto the key of the row's own parent, ON DELETE #{action}", true, without_rowid + ["UPDATE OR REPLACE t SET id = 2 WHERE id = 1"], c_keeps_an_orphan: true)
      NewParentFixture.check("that UPDATE when the row becomes its own parent, ON DELETE #{action}", false, without_rowid + ["UPDATE OR REPLACE t SET id = 2, d = 1 WHERE id = 1"])
    end

    NewParentFixture.check("INSERT OR REPLACE of a WITHOUT ROWID row by a UNIQUE key, whose parent is missing", true,
      [on, "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(a) ON DELETE SET NULL) WITHOUT ROWID", "INSERT INTO t VALUES (2, 2, NULL)", "INSERT OR REPLACE INTO t VALUES (5, 2, 5)"])

    # The parent column's type and collation decide, whatever the child's are.
    # NewParentFixture.check asks foreign_key_check and a plain query as well.
    {
      {"TEXT", "", "'5'", "5"}                      => false, # 5 becomes '5'
      {"TEXT", "", "'5'", "5.0"}                    => true,  # 5.0 becomes '5.0'
      {"INTEGER", "", "5", "'5'"}                   => false,
      {"INTEGER", "TEXT", "5", "'05'"}              => false,
      {"INTEGER", "TEXT", "5", "'5x'"}              => true,
      {"", "INTEGER", "'5'", "5"}                   => true, # no type converts nothing
      {"", "TEXT", "5", "'5'"}                      => true,
      {"TEXT COLLATE NOCASE", "TEXT", "'A'", "'a'"} => false,
      {"TEXT", "TEXT COLLATE NOCASE", "'A'", "'a'"} => true,
    }.each do |(parent_type, child_type, parent_value, value), refused|
      types = "#{value} in a column #{child_type.presence || "without a type"} under #{parent_value} in one #{parent_type.presence || "without a type"}"
      two_tables = [on, "CREATE TABLE t(a #{parent_type} UNIQUE)", "CREATE TABLE c(d #{child_type} REFERENCES t(a))", "INSERT INTO t VALUES (#{parent_value})"]
      NewParentFixture.check("a child, #{types}", refused, two_tables + ["INSERT INTO c VALUES (#{value})"])
      NewParentFixture.check("a row that names itself, #{types}", refused,
        [on, "CREATE TABLE t(a #{parent_type} UNIQUE, d #{child_type} REFERENCES t(a))", "INSERT INTO t VALUES (#{parent_value}, #{value})"])
    end

    # The REPLACE deletes the child of key 2, and its trigger puts another row at
    # id 6 with that key, which the UPDATE then changes. RESTRICT refuses while a
    # child of 2 is there. C acts on key 5, which it read before, and refuses all.
    {"RESTRICT" => {false, true}, "NO ACTION" => {false, true}, "CASCADE" => {false, false}}.each do |action, (refused_without, refused_with)|
      {"" => refused_without, " INSERT INTO c VALUES (2, 9);" => refused_with}.each do |child, refused|
        NewParentFixture.check("an UPDATE of a row its REPLACE's trigger put there, ON UPDATE #{action}#{child.empty? ? ", no child left" : ", a child left"}", refused,
          [on, "PRAGMA recursive_triggers = ON", "CREATE TABLE log(x)",
           "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE ON CONFLICT REPLACE, b UNIQUE, d REFERENCES t(a) ON DELETE CASCADE ON UPDATE CASCADE)",
           "CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE ON UPDATE #{action}, y)",
           "INSERT INTO t VALUES (2, 2, 2, 2), (4, 4, 4, NULL), (6, 5, NULL, 2)", "INSERT INTO c VALUES (2, 2)",
           "CREATE TRIGGER r0 AFTER DELETE ON c WHEN (SELECT count(*) FROM log) < 1 BEGIN INSERT INTO log VALUES (1); INSERT OR REPLACE INTO t VALUES (6, old.x, 44, NULL);#{child} END",
           "UPDATE OR REPLACE t SET id = 2, a = 4 WHERE id = 6"], beside_c: false)
      end
    end

    # A REAL column stores a whole number as an integer and reads it as a real,
    # so a TEXT parent column pairs 5.0 with '5.0' and not with '5'.
    {"REAL", "DOUBLE PRECISION"}.each do |type|
      two_tables = [on, "CREATE TABLE p(a VARCHAR(20) UNIQUE)", "CREATE TABLE c(d #{type} REFERENCES p(a))", "INSERT INTO p VALUES ('5'), ('6.0'), ('7.5')"]
      own_row = "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT UNIQUE, d #{type} REFERENCES t(a) ON DELETE SET NULL)"
      NewParentFixture.check("a whole #{type} number whose parent is its text as a real", false, two_tables + ["INSERT INTO c VALUES (6.0)"])
      NewParentFixture.check("at the boundary: a #{type} number with a fraction", false, two_tables + ["INSERT INTO c VALUES (7.5)"])
      NewParentFixture.check("just past the boundary: a whole #{type} number whose text as an integer is there", true, two_tables + ["INSERT INTO c VALUES (5.0)"])
      NewParentFixture.check("a row that is its own parent through a whole #{type} number", false, [on, own_row, "INSERT OR REPLACE INTO t VALUES (4, 5.0, 5.0)"])
      NewParentFixture.check("the same row through a plain INSERT", false, [on, own_row, "INSERT INTO t VALUES (4, 5.0, 5.0)"])
      NewParentFixture.check("just past the boundary: a row whose key is the integer's text", true, [on, own_row, "INSERT INTO t VALUES (4, '5', 5.0)"])
      NewParentFixture.check("a row whose parent is an older row, through INSERT OR REPLACE", false,
        [on, own_row, "INSERT INTO t VALUES (4, 5.0, NULL)", "INSERT OR REPLACE INTO t(id, d) VALUES (5, 5.0)"])
      NewParentFixture.check("zero, whose text is 0.0", false, two_tables + ["INSERT INTO p VALUES ('0.0')", "INSERT INTO c VALUES (0)"])
      NewParentFixture.check("just past the boundary: zero without the text 0.0", true, two_tables + ["INSERT INTO p VALUES ('0')", "INSERT INTO c VALUES (0.0)"])
      NewParentFixture.check("a number of more than six bytes", false, two_tables + ["INSERT INTO p VALUES (9007199254740992.0)", "INSERT INTO c VALUES (9007199254740992)"])
      NewParentFixture.check("an UPDATE of a child to a whole #{type} number", false, two_tables + ["INSERT INTO c VALUES (7.5)", "UPDATE c SET d = 6.0"])
    end

    # A row being written holds a whole number of a REAL column as an integer, and
    # a row read back holds it as a real: they are one number, and one row.
    {"" => "id INTEGER PRIMARY KEY, a %s UNIQUE", " WITHOUT ROWID" => "id INT PRIMARY KEY, a %s UNIQUE", " WITHOUT ROWID, by its PRIMARY KEY" => "id INT, a %s PRIMARY KEY"}.each do |layout, columns|
      { {"REAL", "REAL"}, {"REAL", "INTEGER"}, {"INTEGER", "REAL"}, {"NUMERIC", "REAL"} }.each do |parent_type, child_type|
        list = [on, "CREATE TABLE t(#{columns % parent_type}, d #{child_type} REFERENCES t(a))#{layout.partition(',').first}"]
        {"5", "5.5", "0.0", "-0.0", "9007199254740992", "9007199254740993", "140737488355328"}.each do |value|
          # REAL rounds this one, so an INTEGER column holds another number.
          next if value == "9007199254740993" && parent_type != child_type
          row = list + ["INSERT INTO t VALUES (4, #{value}, #{value})"]
          name = "#{value} in a #{child_type} column under a #{parent_type} one#{layout}"
          NewParentFixture.check("an UPDATE of its own parent to the same key: #{name}", false, row + ["UPDATE t SET a = #{value}, d = #{value}"])
          NewParentFixture.check("an UPDATE OR REPLACE of its own parent to another key: #{name}", false, row + ["UPDATE OR REPLACE t SET a = 6, d = 6"])
          NewParentFixture.check("a DELETE of its own parent: #{name}", false, row + ["DELETE FROM t"])
          NewParentFixture.check("just past the boundary, only the referenced key moves: #{name}", true, row + ["UPDATE t SET a = 6"])
          NewParentFixture.check("just past the boundary, another row loses its parent: #{name}", true, row + ["INSERT INTO t VALUES (7, 8, #{value})", "UPDATE t SET a = 6, d = 6 WHERE id = 4"])
        end
      end
    end

    # The other direction: the row's own key is '5', and its REAL reference is '5.0'.
    {"", " WITHOUT ROWID"}.each do |layout|
      {"", " COLLATE NOCASE"}.each do |collation|
        own_row = [on, "CREATE TABLE t(id INT PRIMARY KEY, a TEXT#{collation} UNIQUE, d REAL REFERENCES t(a))#{layout}"]
        {"'5.0'", "'5'", "5", "5.0"}.each do |reference|
          NewParentFixture.check("a row whose own key is '5' and whose reference is #{reference}#{collation}#{layout}", true, own_row + ["INSERT INTO t VALUES (1, '5', #{reference})"])
          NewParentFixture.check("at the boundary, the own key '5.0' and the reference #{reference}#{collation}#{layout}", false, own_row + ["INSERT INTO t VALUES (1, '5.0', #{reference})"])
        end
      end
    end

    # The forms of #421 and #422.
    NewParentFixture.check("a trigger's INSERT after its own DELETE of the parent (#421)", true,
      [on, "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE t(id INTEGER PRIMARY KEY, p_id REFERENCES p(id) ON DELETE SET NULL)", "CREATE TABLE q(x)",
       "CREATE TRIGGER z AFTER INSERT ON q BEGIN DELETE FROM p WHERE id = new.x; INSERT INTO t VALUES (new.x, new.x); END",
       "INSERT INTO p VALUES (5)", "INSERT INTO q VALUES (5)"])
    NewParentFixture.check("an UPDATE that leaves a child of another table behind (#421, seed 354645)", true,
      [on, "CREATE TABLE t(id UNIQUE, a UNIQUE, b, d REFERENCES t(id) ON DELETE SET NULL ON UPDATE CASCADE)", "CREATE TABLE c(x REFERENCES t(id))",
       "INSERT INTO t VALUES (2, 2, 2, 2)", "INSERT INTO c VALUES (2)", "UPDATE OR REPLACE t SET id = 4"])
    NewParentFixture.check("a cascade whose trigger moves the parent back before the child is written (#422)", true,
      [on, "PRAGMA recursive_triggers = ON", "CREATE TABLE log(x)", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE ON CONFLICT REPLACE)",
       "CREATE TABLE c(x REFERENCES t(a) ON UPDATE CASCADE, y)", "INSERT INTO t VALUES (1, 1), (2, 2)", "INSERT INTO c VALUES (1, 1), (2, 2)",
       "CREATE TRIGGER r BEFORE UPDATE ON c WHEN (SELECT count(*) FROM log) < 10 BEGIN INSERT INTO log VALUES (1); UPDATE t SET a = old.x WHERE id = 2; END",
       "UPDATE t SET a = 1 WHERE id = 2"], beside_c: false)
    # C damages an index here, and its foreign_key_check reads that index.
    NewParentFixture.check("a cascade whose trigger moves the parent back after the child is written (#422)", true,
      [on, "CREATE TABLE log(x)", "CREATE TABLE t(id UNIQUE ON CONFLICT IGNORE, a UNIQUE, b UNIQUE, p UNIQUE, e UNIQUE, g AS (b + 10) UNIQUE)",
       "CREATE TABLE c(x DEFAULT 1 REFERENCES t(a) ON DELETE SET NULL ON UPDATE CASCADE, y)",
       "INSERT INTO t(id, a, b, p, e) VALUES (1, 1, 1, 1, 1), (2, 2, 2, 2, 2)", "INSERT INTO c VALUES (1, 1), (2, 2)",
       "CREATE TRIGGER r1 AFTER UPDATE ON c WHEN (SELECT count(*) FROM log) < 10 BEGIN INSERT INTO log VALUES ('r1'); UPDATE OR REPLACE t SET a = old.x WHERE id = 1; END",
       "UPDATE OR REPLACE t SET b = 6, e = 2 WHERE id = 1"], beside_c: false)

    # #488: the trigger of the child the REPLACE deletes moves the row's key, and
    # the UPDATE then takes the child along from there. C loses it.
    NewParentFixture.check("an UPDATE whose key a cascade's trigger changed", false,
      [on, "CREATE TABLE t(id UNIQUE, a UNIQUE, b)", "CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE ON UPDATE CASCADE, y)",
       "INSERT INTO t VALUES (1, 1, 1), (3, 3, 3)", "INSERT INTO c VALUES (1, 1), (3, 3)",
       "CREATE TRIGGER r0 BEFORE DELETE ON c BEGIN UPDATE t SET a = 5 WHERE id = 1; END",
       "UPDATE OR REPLACE t SET a = 3, b = 2 WHERE id = 1"], beside_c: false)

    # The trigger moves the parent's key, and the REPLACE brings it back. C
    # acts on the children of the key the row had before the trigger.
    {"CASCADE", "SET NULL"}.each do |action|
      {"", " DEFERRABLE INITIALLY DEFERRED"}.each do |deferred|
        moved = [on, "PRAGMA recursive_triggers = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE)", "CREATE TABLE c(d REFERENCES t(a) ON DELETE #{action}#{deferred})",
                 "INSERT INTO t VALUES (1, 1)", "INSERT INTO c VALUES (1)", "CREATE TRIGGER r BEFORE DELETE ON t BEGIN UPDATE t SET a = 7 WHERE id = old.id; END"]
        NewParentFixture.check("a REPLACE that brings back the key its trigger moved, ON DELETE #{action}#{deferred}", false, moved + ["INSERT OR REPLACE INTO t VALUES (1, 1)"], beside_c: false)
        NewParentFixture.check("a REPLACE that brings another key, ON DELETE #{action}#{deferred}", true, moved + ["INSERT OR REPLACE INTO t VALUES (1, 2)"], beside_c: false)
      end
    end

    # A trigger changes the row between its reading and its writing.
    NewParentFixture.check("INSERT OR REPLACE after a DELETE trigger that writes the table", true,
      [on, "CREATE TABLE log(x)", "CREATE TABLE t(id PRIMARY KEY, a UNIQUE, b, d REFERENCES t(a) ON DELETE CASCADE ON UPDATE SET NULL) WITHOUT ROWID",
       "CREATE TRIGGER r BEFORE DELETE ON t WHEN (SELECT count(*) FROM log) < 12 BEGIN INSERT INTO log VALUES (1); UPDATE t SET a = old.a WHERE id = 1; END",
       "INSERT OR REPLACE INTO t(id, a, b, d) VALUES (5, NULL, 1, 5)"])
    replaced_by_trigger = [on, "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, n, d REFERENCES t(a) ON DELETE SET NULL)",
                           "INSERT INTO t VALUES (1, 1, 0, NULL), (2, 2, 0, NULL), (4, 4, 0, NULL)",
                           "CREATE TRIGGER g BEFORE UPDATE OF n ON t BEGIN DELETE FROM t WHERE id = new.n; INSERT INTO t(id, a, d) VALUES (new.n, new.n + 20, new.d); END"]
    NewParentFixture.check("a row a trigger inserts after its delete, whose parent is missing", true, replaced_by_trigger + ["UPDATE t SET d = 5, n = 4 WHERE id = 2"])
    NewParentFixture.check("a row a trigger inserts after its delete, whose parent is there", false, replaced_by_trigger + ["UPDATE t SET d = 1, n = 4 WHERE id = 2"])
    NewParentFixture.check("that row through an upsert's DO UPDATE", true, replaced_by_trigger + ["INSERT INTO t VALUES (2, 0, 0, 0) ON CONFLICT(id) DO UPDATE SET d = 5, n = 4"])
    adds = [on, "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES p(id) ON DELETE SET NULL)"]
    NewParentFixture.check("a row whose parent an AFTER trigger adds", false,
      adds + ["CREATE TRIGGER r AFTER INSERT ON c BEGIN INSERT INTO p VALUES (new.x); END", "INSERT INTO c VALUES (1, 7)"])
    NewParentFixture.check("a row whose parent an AFTER trigger deletes and a second trigger names again", true,
      adds + ["INSERT INTO p VALUES (7)", "CREATE TRIGGER r AFTER INSERT ON c WHEN new.id = 1 BEGIN DELETE FROM p; INSERT INTO c VALUES (2, 7); END",
              "INSERT INTO c VALUES (1, 7)"])
    # The action of a REPLACE clears a reference to another table, and the
    # UPDATE writes back the value it read.
    stale = [on, "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE t(id INTEGER PRIMARY KEY, x REFERENCES p(id) ON DELETE SET NULL)", "PRAGMA recursive_triggers = ON",
             "CREATE TRIGGER r AFTER DELETE ON t BEGIN DELETE FROM p WHERE id = 7; END", "INSERT INTO p VALUES (7), (8)"]
    NewParentFixture.check("an UPDATE that writes back a reference its REPLACE cleared", true,
      stale + ["INSERT INTO t VALUES (1, 7), (2, NULL)", "UPDATE OR REPLACE t SET id = 2 WHERE id = 1"], c_keeps_an_orphan: true)
    NewParentFixture.check("an UPDATE whose reference its REPLACE leaves alone", false,
      stale + ["INSERT INTO t VALUES (1, 8), (2, NULL)", "UPDATE OR REPLACE t SET id = 2 WHERE id = 1"])
  end

  # RAISE(IGNORE) in a trigger on the child stops the action for that row, which
  # keeps the key of the parent that is gone: it is counted until it changes.
  describe "a child whose trigger stops the action of its foreign key" do
    {"SET NULL", "SET DEFAULT", "CASCADE"}.each do |action|
      {"", " DEFERRABLE INITIALLY DEFERRED"}.each do |deferred|
        event = action == "CASCADE" ? "DELETE" : "UPDATE"
        child = [NewParentFixture::ON, "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE)",
                 "CREATE TABLE c(x REFERENCES t(id) ON DELETE #{action} ON UPDATE #{action}#{deferred}, y)", "INSERT INTO t VALUES (1, 1), (2, 2)",
                 "INSERT INTO c VALUES (1, 1), (1, 2)"]
        stops_delete = child + ["CREATE TRIGGER r BEFORE #{event} ON c WHEN old.y = 2 BEGIN SELECT RAISE(IGNORE); END"]
        stops_update = child + ["CREATE TRIGGER r BEFORE UPDATE ON c WHEN old.y = 2 BEGIN SELECT RAISE(IGNORE); END"]
        key = "ON DELETE and ON UPDATE #{action}#{deferred}"
        NewParentFixture.check("a DELETE of the parent, #{key}", true, stops_delete + ["DELETE FROM t WHERE id = 1"])
        NewParentFixture.check("a REPLACE of the parent, #{key}", true, stops_delete + ["INSERT OR REPLACE INTO t VALUES (3, 1)"])
        NewParentFixture.check("an UPDATE of the parent's key, #{key}", true, stops_update + ["UPDATE t SET id = 5 WHERE id = 1"])
        NewParentFixture.check("a DELETE of a parent whose children the trigger lets go, #{key}", false,
          stops_delete + ["DELETE FROM c WHERE y = 2", "UPDATE c SET y = 3", "DELETE FROM t WHERE id = 1"].reject { |sql| action == "CASCADE" && sql.starts_with?("DELETE FROM c") })
      end
    end
  end

  describe "PRAGMA defer_foreign_keys = OFF in a transaction" do
    {"", " DEFERRABLE INITIALLY DEFERRED"}.each do |deferred|
      open = [NewParentFixture::ON, "CREATE TABLE t(id INTEGER PRIMARY KEY, d REFERENCES t(id)#{deferred})", "BEGIN", "PRAGMA defer_foreign_keys = ON",
              "INSERT INTO t VALUES (1, 9), (2, 8)", "PRAGMA defer_foreign_keys = OFF"]
      NewParentFixture.check("the COMMIT that leaves both rows without a parent#{deferred}", true, open + ["COMMIT"], c_keeps_an_orphan: true)
      NewParentFixture.check("the COMMIT that leaves one of them so#{deferred}", true, open + ["UPDATE t SET d = 1 WHERE id = 1", "COMMIT"], c_keeps_an_orphan: true)
      NewParentFixture.check("the COMMIT after both are repaired#{deferred}", false, open + ["UPDATE t SET d = 1", "COMMIT"])
      NewParentFixture.check("the COMMIT after both parents have come#{deferred}", false, open + ["INSERT INTO t VALUES (8, NULL), (9, NULL)", "COMMIT"])
      child = [NewParentFixture::ON, "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p(id)#{deferred})", "BEGIN", "PRAGMA defer_foreign_keys = ON",
               "INSERT INTO c VALUES (9)", "PRAGMA defer_foreign_keys = OFF"]
      NewParentFixture.check("the COMMIT that leaves a row of another table without a parent#{deferred}", true, child + ["COMMIT"], c_keeps_an_orphan: true)
      NewParentFixture.check("the COMMIT after that row is deleted#{deferred}", false, child + ["DELETE FROM c", "COMMIT"])
      NewParentFixture.check("the COMMIT after the repair is rolled back#{deferred}", true,
        open + ["SAVEPOINT s", "UPDATE t SET d = 1", "ROLLBACK TO s", "COMMIT"], c_keeps_an_orphan: true)
    end
  end

  describe "a foreign key of two REAL columns" do
    {"", " WITHOUT ROWID"}.each do |layout|
      rows = ["PRAGMA foreign_keys = ON",
              "CREATE TABLE t(id INT PRIMARY KEY, a REAL, b REAL, d REAL, e REAL, UNIQUE(a, b), FOREIGN KEY(d, e) REFERENCES t(a, b))#{layout}",
              "INSERT INTO t VALUES (4, 5, 7, 5, 7)"]
      { {"UPDATE t SET a = 5, b = 7, d = 5, e = 7", nil}, {"UPDATE OR REPLACE t SET a = 6, d = 6", nil}, {"DELETE FROM t", nil},
       {"UPDATE t SET b = 8", ForeignKeyTruth::REFUSED} }.each do |sql, expected|
        it "#{expected ? "refuses" : "accepts"} #{sql} on a row that is its own parent#{layout}" do
          session = NewParentFixture.session
          rows.each { |statement| NewParentFixture.run(session, statement) }
          error = begin
            NewParentFixture.run(session, sql)
          rescue failure : Grant::SQLiteEngine::Query::ConstraintError
            failure.message
          end
          error.should eq(expected)
          NewParentFixture.rows(session, "PRAGMA foreign_key_check").should be_empty
          ReplaceDifferential.last_errors(rows + [sql]).first.should eq(expected) if SQLiteEngineReferenceLibrary.linked?
        end
      end
    end
  end

  describe "#delete_row" do
    tables = {"CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p(id) ON DELETE SET NULL)", "CREATE TABLE e(x REFERENCES p(id))",
              "INSERT INTO p VALUES (1), (2)", "INSERT INTO c VALUES (1)"}
    it "sets the reference of the deleted row's child to NULL" do
      session = NewParentFixture.session_after(*tables, "DELETE FROM p WHERE id = 1")
      NewParentFixture.rows(session, "SELECT x IS NULL FROM c").should eq(["1"])
    end

    context "at the boundary: a trigger of the delete gives a new row the parent that stays" do
      it "accepts the row" do
        session = NewParentFixture.session_after(*tables, "CREATE TRIGGER z AFTER DELETE ON p BEGIN INSERT INTO e VALUES (2); END", "DELETE FROM p WHERE id = 1")
        NewParentFixture.rows(session, "SELECT x FROM e").should eq(["2"])
      end
    end

    context "just past the boundary: the trigger names the row that is gone" do
      it "refuses the DELETE" do
        session = NewParentFixture.session_after(*tables, "CREATE TRIGGER z AFTER DELETE ON p BEGIN INSERT INTO e VALUES (old.id); END")
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, ForeignKeyTruth::REFUSED) { NewParentFixture.run(session, "DELETE FROM p WHERE id = 1") }
        NewParentFixture.rows(session, "SELECT id FROM p ORDER BY id").should eq(["1", "2"])
      end
    end
  end

  describe "#delete_stored_row" do
    # A session with a table p of two rows, and the table.
    two_rows = -> do
      session = NewParentFixture.session_after("CREATE TABLE p(id INTEGER PRIMARY KEY, v)", "CREATE INDEX pv ON p(v)", "INSERT INTO p VALUES (1, 5), (2, 6)")
      {session, session.write_table("p") || raise "no table p"}
    end
    left = ->(session : Grant::SQLiteEngine::Query::Session) do
      NewParentFixture.rows(session, "SELECT id FROM p ORDER BY id") + NewParentFixture.rows(session, "PRAGMA integrity_check")
    end

    it "deletes the row" do
      session, table = two_rows.call
      session.run_write([] of Grant::SQLiteEngine::Value, &.delete_stored_row(table, 1_i64, [1_i64, 5_i64] of Grant::SQLiteEngine::Value))
      left.call(session).should eq(["2", "ok"])
    end

    context "at the boundary: the row holds other values than those read before" do
      it "deletes it with the index entries it has now" do
        session, table = two_rows.call
        session.run_write([] of Grant::SQLiteEngine::Value, &.delete_stored_row(table, 1_i64, [1_i64, nil] of Grant::SQLiteEngine::Value))
        left.call(session).should eq(["2", "ok"])
      end
    end

    context "just past the boundary: the row is gone" do
      it "deletes nothing, where #delete_row calls the file damaged" do
        session, table = two_rows.call
        gone = [3_i64, 5_i64] of Grant::SQLiteEngine::Value
        session.run_write([] of Grant::SQLiteEngine::Value, &.delete_stored_row(table, 3_i64, gone))
        left.call(session).should eq(["1", "2", "ok"])
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, "malformed") { session.run_write([] of Grant::SQLiteEngine::Value, &.delete_row(table, 3_i64, gone)) }
      end
    end
  end

  describe ".same_rule?" do
    it "finds one key in two copies of its table's rules" do
      first, second = NewParentFixture.sibling_rules, NewParentFixture.sibling_rules
      Grant::SQLiteEngine::Query::WriteRun.same_rule?(first[0], second[0]).should be_true
    end

    context "at the boundary: a sibling on the same columns that names another parent column" do
      it "is another key" do
        rules = NewParentFixture.sibling_rules
        Grant::SQLiteEngine::Query::WriteRun.same_rule?(rules[0], rules[1]).should be_false
      end
    end

    context "just past the boundary: the same declaration written twice" do
      it "is another key" do
        rules = NewParentFixture.sibling_rules
        Grant::SQLiteEngine::Query::WriteRun.same_rule?(rules[0], rules[2]).should_not be_true
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::TriggerProgram do
  describe "#compile" do
    it "keeps the conflict policy it was compiled for" do
      session = NewParentFixture.session
      NewParentFixture.run(session, "CREATE TABLE p(id INTEGER PRIMARY KEY)")
      NewParentFixture.run(session, "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN DELETE FROM p WHERE id = 1000; END")
      table = session.write_table("p") || raise "no table p"
      program = Grant::SQLiteEngine::Query::TriggerProgram.new(table.list_of_triggers(session).first, table.trigger_target)
      program.compile(session, Grant::SQLiteEngine::Query::ConflictAction::Replace)
      program.override.should eq(Grant::SQLiteEngine::Query::ConflictAction::Replace)
      program.list_of_steps.size.should eq(1)
    end

    context "at the boundary: compiled for the default policy" do
      it "keeps Default, so each step uses its own" do
        session = NewParentFixture.session_after("CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN DELETE FROM p WHERE id = 1000; END")
        table = session.write_table("p") || raise "no table p"
        program = Grant::SQLiteEngine::Query::TriggerProgram.new(table.list_of_triggers(session).first, table.trigger_target)
        program.compile(session, Grant::SQLiteEngine::Query::ConflictAction::Default)
        program.override.should eq(Grant::SQLiteEngine::Query::ConflictAction::Default)
      end
    end

    context "just past the boundary: a step that names no table" do
      it "raises" do
        session = NewParentFixture.session_after("CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN DELETE FROM gone; END")
        table = session.write_table("p") || raise "no table p"
        program = Grant::SQLiteEngine::Query::TriggerProgram.new(table.list_of_triggers(session).first, table.trigger_target)
        expect_raises(Grant::SQLiteEngine::SQLError, "no such table: main.gone") { program.compile(session, Grant::SQLiteEngine::Query::ConflictAction::Default) }
      end
    end
  end

  describe "#fire" do
    tables = {"CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p(id) ON DELETE SET NULL)", "CREATE TABLE q(x)", "INSERT INTO p VALUES (1), (2)",
              "CREATE TRIGGER z AFTER INSERT ON q WHEN new.x > 0 BEGIN INSERT INTO c VALUES (2); DELETE FROM p WHERE id = 1; INSERT INTO c VALUES (new.x); END"}
    it "runs every step for the row" do
      session = NewParentFixture.session_after(*tables, "INSERT INTO q VALUES (2)")
      NewParentFixture.rows(session, "SELECT x FROM c").should eq(["2", "2"])
    end

    context "at the boundary: WHEN is false" do
      it "runs no step" do
        session = NewParentFixture.session_after(*tables, "INSERT INTO q VALUES (0)")
        NewParentFixture.rows(session, "SELECT id FROM p ORDER BY id").should eq(["1", "2"])
      end
    end

    context "just past the boundary: a step names the parent the step before it deleted" do
      it "refuses the statement and undoes every step" do
        session = NewParentFixture.session_after(*tables)
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, ForeignKeyTruth::REFUSED) { NewParentFixture.run(session, "INSERT INTO q VALUES (1)") }
        NewParentFixture.rows(session, "SELECT count(*) FROM c").should eq(["0"])
      end
    end
  end
end

# A trigger's step runs `write_rows`, a statement of its own `run`.
private module PlanFixture
  TABLES = {"CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(a) ON DELETE SET NULL)", "CREATE TABLE q(x)",
            "INSERT INTO t VALUES (2, 2, NULL), (1, 1, 2)"}

  # Runs *sql* as a statement, or as the step of a trigger.
  def self.run(sql : String, in_trigger : Bool) : Array(String)
    session = session_for(sql, in_trigger)
    NewParentFixture.run(session, statement(sql, in_trigger))
    NewParentFixture.rows(session, "SELECT id, a, d FROM t ORDER BY id")
  end

  def self.session_for(sql : String, in_trigger : Bool) : Grant::SQLiteEngine::Query::Session
    session = NewParentFixture.session_after(*TABLES)
    NewParentFixture.run(session, "CREATE TRIGGER z AFTER INSERT ON q BEGIN #{sql}; END") if in_trigger
    session
  end

  def self.statement(sql : String, in_trigger : Bool) : String
    in_trigger ? "INSERT INTO q VALUES (1)" : sql
  end
end

describe Grant::SQLiteEngine::Query::InsertPlan do
  describe "#write_rows" do
    it "writes a trigger's rows, each after its parent" do
      PlanFixture.run("INSERT INTO t VALUES (3, 3, 2), (4, 4, 3)", in_trigger: true).last(2).should eq(["3|3|2", "4|4|3"])
    end

    context "at the boundary: the row is its own parent" do
      it "writes it" do
        PlanFixture.run("INSERT OR REPLACE INTO t VALUES (3, 3, 3)", in_trigger: true).last.should eq("3|3|3")
      end
    end

    context "just past the boundary: the REPLACE deletes the row's parent" do
      it "refuses the row" do
        session = PlanFixture.session_for("INSERT OR REPLACE INTO t VALUES (2, 5, 2)", in_trigger: true)
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, ForeignKeyTruth::REFUSED) { NewParentFixture.run(session, "INSERT INTO q VALUES (1)") }
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::UpdatePlan do
  describe "#run" do
    it "moves a row that keeps its parent" do
      PlanFixture.run("UPDATE OR REPLACE t SET id = 3 WHERE id = 1", in_trigger: false).should eq(["2|2|", "3|1|2"])
    end

    context "at the boundary: the row replaces its parent and takes the parent's key" do
      it "stores the row as its own parent" do
        PlanFixture.run("UPDATE OR REPLACE t SET id = 2, a = 2 WHERE id = 1", in_trigger: false).should eq(["2|2|2"])
      end
    end

    context "just past the boundary: the row replaces its parent and keeps its own key" do
      it "refuses the UPDATE" do
        session = PlanFixture.session_for("", in_trigger: false)
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, ForeignKeyTruth::REFUSED) { NewParentFixture.run(session, "UPDATE OR REPLACE t SET id = 2 WHERE id = 1") }
      end
    end
  end

  describe "#write_rows" do
    it "moves a row that keeps its parent, in a trigger" do
      PlanFixture.run("UPDATE OR REPLACE t SET id = 3 WHERE id = 1", in_trigger: true).should eq(["2|2|", "3|1|2"])
    end

    context "at the boundary: the row replaces its parent and takes the parent's key" do
      it "stores the row as its own parent" do
        PlanFixture.run("UPDATE OR REPLACE t SET id = 2, a = 2 WHERE id = 1", in_trigger: true).should eq(["2|2|2"])
      end
    end

    context "just past the boundary: the row replaces its parent and keeps its own key" do
      it "refuses the trigger's UPDATE" do
        session = PlanFixture.session_for("UPDATE OR REPLACE t SET id = 2 WHERE id = 1", in_trigger: true)
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, ForeignKeyTruth::REFUSED) { NewParentFixture.run(session, "INSERT INTO q VALUES (1)") }
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::DeletePlan do
  describe "#run" do
    it "sets the reference of the parent's child to NULL" do
      PlanFixture.run("DELETE FROM t WHERE id = 2", in_trigger: false).should eq(["1|1|"])
    end

    context "at the boundary: parent and child go in one statement" do
      it "deletes both" do
        PlanFixture.run("DELETE FROM t", in_trigger: false).should be_empty
      end
    end

    context "just past the boundary: a child whose key has no action" do
      it "refuses the DELETE" do
        session = PlanFixture.session_for("", in_trigger: false)
        ["CREATE TABLE e(x REFERENCES t(a))", "INSERT INTO e VALUES (2)"].each { |sql| NewParentFixture.run(session, sql) }
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, ForeignKeyTruth::REFUSED) { NewParentFixture.run(session, "DELETE FROM t WHERE id = 2") }
      end
    end
  end

  describe "#write_rows" do
    it "sets the reference of the parent's child to NULL, in a trigger" do
      PlanFixture.run("DELETE FROM t WHERE id = 2", in_trigger: true).should eq(["1|1|"])
    end

    context "at the boundary: parent and child go in one step" do
      it "deletes both" do
        PlanFixture.run("DELETE FROM t", in_trigger: true).should be_empty
      end
    end

    context "just past the boundary: a child whose key has no action" do
      it "refuses the trigger's DELETE" do
        session = PlanFixture.session_for("DELETE FROM t WHERE id = 2", in_trigger: true)
        ["CREATE TABLE e(x REFERENCES t(a))", "INSERT INTO e VALUES (2)"].each { |sql| NewParentFixture.run(session, sql) }
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, ForeignKeyTruth::REFUSED) { NewParentFixture.run(session, "INSERT INTO q VALUES (1)") }
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::UpdateChanges do
  describe "#foreign_key_reads?" do
    session = NewParentFixture.session_after("CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b, d REFERENCES p(id))",
      "CREATE TABLE c(x REFERENCES t(a))")
    table = session.write_table("t") || raise "no table t"
    changes = Grant::SQLiteEngine::Query::UpdateChanges.new(session, table, [2])

    it "finds a column that names a parent" do
      changes.foreign_key_reads?(session, [2, 3]).should be_true
    end

    context "at the boundary: a column a child of another table names" do
      it "is read" do
        changes.foreign_key_reads?(session, [1]).should be_true
      end
    end

    context "just past the boundary: a column no foreign key names" do
      it "is not read" do
        changes.foreign_key_reads?(session, [2]).should_not be_true
        changes.foreign_key_reads?(session, [] of Int32).should_not be_true
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::UpsertPlan do
  describe "#list_of_rules_in_check_order" do
    it "puts each targeted key first, in clause order, then the rest" do
      table, k, u = NewParentFixture.keyless_table
      NewParentFixture.upsert_order(table, "ON CONFLICT(u) DO NOTHING ON CONFLICT(k) DO NOTHING").should eq([u, k, nil])
    end

    context "at the boundary: the first clause targets the WITHOUT ROWID primary key" do
      it "checks the primary key first" do
        table, k, u = NewParentFixture.keyless_table
        NewParentFixture.upsert_order(table, "ON CONFLICT(id) DO NOTHING ON CONFLICT(k) DO NOTHING").should eq([nil, k, u])
      end
    end

    context "just past the boundary: the second clause targets the primary key" do
      it "checks it second, not in the table's order" do
        table, k, u = NewParentFixture.keyless_table
        order = NewParentFixture.upsert_order(table, "ON CONFLICT(k) DO NOTHING ON CONFLICT(id) DO NOTHING")
        order.should eq([k, nil, u])
        order.should_not eq(table.list_of_rules_in_check_order)
      end
    end
  end
end
