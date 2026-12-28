require "spec"
require "file_utils"
require "../../../../src/grant/sqlite_engine"
require "../../../support/sqlite_engine/file_check"

# C's two flags for one statement, read from sqlite3.c 3.55.0. A journal
# costs a write page images, so a write C runs without one must report
# none; statement_journal_differential_spec.cr compares what a failure
# leaves behind with C itself.
private module StatementJournalFixture
  alias Query = Grant::SQLiteEngine::Query
  alias SQL = Grant::SQLiteEngine::SQL

  SCHEMA = [
    "CREATE TABLE plain (id INTEGER PRIMARY KEY, a, b)",
    "CREATE TABLE strict_row (id INTEGER PRIMARY KEY, a NOT NULL, b CHECK (b IS NOT 0), u UNIQUE)",
    "CREATE TABLE pair (a NOT NULL, b NOT NULL, c, d, PRIMARY KEY (a, b)) WITHOUT ROWID",
    "CREATE TABLE wide (a, b, c, d, UNIQUE (a, b, c, d))",
    "CREATE TABLE wide_key (a, b, c, d, v, PRIMARY KEY (a, b, c, d)) WITHOUT ROWID",
    "CREATE TABLE wide_full (a NOT NULL, b NOT NULL, c NOT NULL, d NOT NULL, v, UNIQUE (a, b, c, d))",
    "CREATE TABLE narrow_indexed (a NOT NULL, b NOT NULL, c NOT NULL, d, v, UNIQUE (a, b, c))",
    "CREATE INDEX narrow_indexed_d ON narrow_indexed (d)",
    "CREATE TABLE wide_indexed (a NOT NULL, b NOT NULL, c NOT NULL, d NOT NULL, v, UNIQUE (a, b, c, d))",
    "CREATE INDEX wide_indexed_v ON wide_indexed (v)",
    "CREATE TABLE wide_key_indexed (a, b, c, d, v, PRIMARY KEY (a, b, c, d)) WITHOUT ROWID",
    "CREATE INDEX wide_key_indexed_v ON wide_key_indexed (v)",
    "CREATE TABLE lettered (id INTEGER PRIMARY KEY, k TEXT NOT NULL UNIQUE, n UNIQUE, v)",
    "CREATE INDEX lettered_v ON lettered (v)",
    "CREATE TABLE cased (a, v)",
    "CREATE UNIQUE INDEX cased_a ON cased (a COLLATE NOCASE)",
    "CREATE TABLE partial (a, v)",
    "CREATE UNIQUE INDEX partial_a ON partial (a) WHERE v > 0",
    "CREATE TABLE parent (id INTEGER PRIMARY KEY, v)",
    "CREATE TABLE child (id INTEGER PRIMARY KEY, parent_id NOT NULL REFERENCES parent(id) ON DELETE CASCADE, v)",
    "CREATE TABLE lost (x INTEGER PRIMARY KEY REFERENCES quiet(id) ON DELETE SET NULL)",
    "CREATE TABLE quiet (id INTEGER PRIMARY KEY)",
    "CREATE TABLE loose (id INTEGER PRIMARY KEY)",
    "CREATE TABLE loose_child (y REFERENCES loose(id) ON DELETE SET NULL)",
    "CREATE TABLE computed (id INTEGER PRIMARY KEY, a, g AS (a + 1), h AS (a))",
    "CREATE VIEW seen AS SELECT id, a FROM plain",
    "CREATE TRIGGER seen_insert INSTEAD OF INSERT ON seen BEGIN INSERT INTO plain (a) VALUES (new.a); END",
    "CREATE TRIGGER seen_update INSTEAD OF UPDATE OF a ON seen BEGIN UPDATE plain SET a = abs(new.a) WHERE id = old.id; END",
    "CREATE TRIGGER seen_delete INSTEAD OF DELETE ON seen BEGIN DELETE FROM plain WHERE id = old.id; END",
  ]

  # A session on an empty database that holds the schema.
  def self.with_session(foreign_keys : Bool = true, & : Query::Session -> T) : T forall T
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    session.foreign_keys = foreign_keys
    SCHEMA.each { |statement| session.prepare(statement).step }
    yield session
  ensure
    session.database.close if session
  end

  # Whether the DELETE *sql* collects its rows in rowid order first.
  def self.deletes_in_rowid_order?(sql : String, foreign_keys : Bool = true) : Bool
    with_session(foreign_keys) do |session|
      statement = SQL::Parser.parse(sql)
      raise "expected DELETE: #{sql}" unless statement.is_a?(SQL::Delete)
      Query::StatementJournal.delete_in_rowid_order?(session, table(session, statement.table), statement)
    end
  end

  # {isMultiWrite, usesStmtJournal} of *sql*, a write of a table or view.
  def self.flags(sql : String, foreign_keys : Bool = true) : {Bool, Bool}
    with_session(foreign_keys) { |session| flags_in(session, sql) }
  end

  # The same in *session*, whose schema may hold more.
  def self.flags_in(session : Query::Session, sql : String) : {Bool, Bool}
    coding = Query::JournalCoding.new(session)
    case statement = SQL::Parser.parse(sql)
    when SQL::Insert
      override = statement.verb.replace? ? Query::ConflictAction::Replace : Query::ConflictAction.from(statement.conflict)
      if view = session.view(statement.table.name.value)
        coding.view_write(view, statement, override)
      else
        table = table(session, statement.table)
        coding.insert(table, statement, override, Query::StatementJournal.source_positions(table, statement),
          Query::StatementJournal.several_rows?(statement))
      end
    when SQL::Update
      override = Query::ConflictAction.from(statement.conflict)
      if view = session.view(statement.table.name.value)
        coding.view_write(view, statement, override)
      else
        table = table(session, statement.table)
        positions = statement.assignments.flat_map(&.columns).map { |name| table.table_info.column_index(name.value) || -1 }
        coding.update(table, statement, override, positions)
      end
    when SQL::Delete
      if view = session.view(statement.table.name.value)
        coding.view_write(view, statement, Query::ConflictAction::Default)
      else
        coding.delete(table(session, statement.table), statement)
      end
    else
      raise "expected a write: #{sql}"
    end
    {coding.multi_write?, coding.journal?}
  end

  # What the analysis of *sql* gives after *setup*, and how long it takes.
  def self.timed_flags(setup : Array(String), sql : String) : { {Bool, Bool}, Time::Span }
    with_session do |session|
      setup.each { |statement| session.prepare(statement).step }
      started = Time.instant
      found = flags_in(session, sql)
      {found, Time.instant - started}
    end
  end

  # The flags of an INSERT that reads the end of a chain of 25 virtual
  # columns, the first one *first* and each other the one before added to
  # itself, worked out within 2 seconds. CREATE TABLE codes the last column
  # in 2^25 steps, as C does, so the chain is written into the schema row of
  # a table that has none.
  def self.timed_chain(first : String) : {Bool, Bool}
    names = (0..25).map { |index| "c#{index}" }
    chain = names.each_cons(2).skip(1).map { |(before, name)| "#{name} AS (#{before} + #{before})" }
    with_session do |session|
      ["CREATE TABLE doubling (#{names.join(", ")})", "BEGIN IMMEDIATE"].each { |statement| session.prepare(statement).step }
      session.database.rewrite_schema_rows do |row|
        next unless row[1] == "doubling"
        row[0, 4] + ["CREATE TABLE doubling (c0, c1 AS (#{first}), #{chain.join(", ")})".as(Grant::SQLiteEngine::Value)]
      end
      started = Time.instant
      found = flags_in(session, "INSERT INTO plain (a) SELECT c25 FROM doubling")
      raise "the analysis took #{Time.instant - started}" if Time.instant - started > 2.seconds
      found
    end
  end

  # A child of `parent` whose DELETE trigger writes `gone`, which is missing,
  # and a row for the trigger to fire on.
  def self.set_up_missing_table(session : Query::Session) : Nil
    ["CREATE TABLE fired (id INTEGER PRIMARY KEY, x REFERENCES parent(id) ON DELETE CASCADE)",
     "CREATE TRIGGER write_gone AFTER DELETE ON fired BEGIN INSERT INTO gone VALUES (old.id); END",
     "INSERT INTO parent VALUES (1, 1)", "INSERT INTO fired VALUES (1, 1)"].each { |statement| run(session, statement) }
  end

  # Runs *query* again, as the driver does, and gives the error's message.
  def self.error_of(session : Query::Session, query : Query::PreparedQuery) : String?
    query.reset
    reading(session) { query.step }
    nil
  rescue error : Grant::SQLiteEngine::SQLError
    error.message
  end

  # Prepares and runs *statement* once.
  def self.run(session : Query::Session, statement : String) : Nil
    reading(session) { session.prepare(statement).step }
  end

  # Runs the block under the read lock a statement holds.
  def self.reading(session : Query::Session, & : ->) : Nil
    session.begin_statement_read
    yield
  ensure
    session.end_statement_read
  end

  def self.journal?(sql : String, foreign_keys : Bool = true) : Bool
    flags(sql, foreign_keys)[1]
  end

  def self.insert(sql : String) : SQL::Insert
    SQL::Parser.parse(sql).as?(SQL::Insert) || raise "expected INSERT: #{sql}"
  end

  def self.delete(sql : String) : SQL::Delete
    SQL::Parser.parse(sql).as?(SQL::Delete) || raise "expected DELETE: #{sql}"
  end

  def self.table(session : Query::Session, reference : SQL::QualifiedTable) : Query::WriteTable
    session.write_table(reference.name.value) || raise "missing #{reference.name.value}"
  end
end

private alias Fixture = StatementJournalFixture

describe Grant::SQLiteEngine::Query::JournalCoding do
  describe "#insert" do
    it "gives several rows a journal when a check of theirs is ABORT" do
      Fixture.journal?("INSERT INTO strict_row (a, b, u) VALUES (1, 2, 3), (2, 3, 4)").should be_true
      Fixture.journal?("INSERT INTO strict_row (a, b, u) SELECT a, b, 1 FROM plain").should be_true
      Fixture.journal?("INSERT INTO plain (a, b) VALUES (1, 2), (abs(3), 4)").should be_true
    end

    it "takes an upsert of a parent's key for a multi-write" do
      Fixture.flags("INSERT INTO parent VALUES (1, 1) ON CONFLICT (id) DO UPDATE SET id = 2").should eq({true, true})
      Fixture.flags("INSERT INTO parent VALUES (1, 1) ON CONFLICT (id) DO UPDATE SET v = 2").should eq({false, false})
    end

    # OP_MustBeInt tests a rowid the statement gives. RETURNING makes one row
    # a multi-write and OR IGNORE leaves no check ABORT, so the journal
    # follows from that test alone.
    it "gives one row a journal when it gives the rowid a value" do
      Fixture.flags("INSERT OR IGNORE INTO plain VALUES (1, 2, 3) RETURNING a").should eq({true, true})
      Fixture.flags("INSERT OR IGNORE INTO plain (a) VALUES (1) RETURNING a").should eq({true, false})
      Fixture.flags("INSERT OR IGNORE INTO pair VALUES (1, 2, 3, 4) RETURNING c").should eq({true, false})
    end

    {"AFTER" => false, "BEFORE" => true}.each do |time, journal|
      it "gives a NULL rowid #{journal ? "a" : "no"} journal when an #{time} INSERT trigger fires" do
        Fixture.with_session do |session|
          Fixture.run(session, "CREATE TRIGGER t #{time} INSERT ON plain BEGIN DELETE FROM plain WHERE a = 99; END")
          Fixture.flags_in(session, "INSERT OR IGNORE INTO plain VALUES (NULL, 2, 3)").should eq({true, journal})
          Fixture.flags_in(session, "INSERT OR IGNORE INTO plain (a, b) VALUES (2, 3)").should eq({true, false})
        end
      end
    end

    context "at the boundary: two rows" do
      it "gives a journal with ABORT and none without" do
        Fixture.flags("INSERT INTO plain (a, b) VALUES (1, 2), (3, 4)").should eq({true, false})
        Fixture.flags("INSERT OR IGNORE INTO strict_row (a, b, u) VALUES (1, 2, 3), (2, 3, 4)").should eq({true, false})
        Fixture.flags("INSERT OR ABORT INTO strict_row (a, b, u) VALUES (1, 2, 3), (2, 3, 4)").should eq({true, true})
      end
    end

    context "just past the boundary: one row" do
      [
        "INSERT INTO plain (a, b) VALUES (1, 2)",
        "INSERT INTO strict_row (a, b, u) VALUES (1, 2, abs(3))",
        "INSERT INTO child (parent_id, v) VALUES (1, 2)",
        "INSERT INTO parent (v) VALUES (1)",
        "INSERT INTO strict_row (a, b, u) VALUES (1, 2, 3) ON CONFLICT (u) DO UPDATE SET a = excluded.a",
        "INSERT INTO strict_row (a, b, u) VALUES (1, 2, 3) ON CONFLICT DO NOTHING",
        "INSERT OR REPLACE INTO strict_row (a, b, u) VALUES (1, 2, 3)",
        "REPLACE INTO plain VALUES (1, 2, 3)",
        "INSERT OR REPLACE INTO pair VALUES (1, 2, 3, 4)",
      ].each do |sql|
        it "is no multi-write: #{sql}" do
          Fixture.flags(sql)[0].should be_false
        end
      end
    end
  end

  describe "#update" do
    it "gives an UPDATE of every row a journal when a check of its is ABORT" do
      Fixture.journal?("UPDATE strict_row SET a = 1").should be_true
      Fixture.journal?("UPDATE plain SET a = abs(a)").should be_true
      Fixture.flags("UPDATE plain SET a = b").should eq({true, false})
      Fixture.flags("UPDATE OR FAIL strict_row SET a = b").should eq({true, false})
    end

    it "gives one child row whose key changes a journal, with foreign keys on" do
      Fixture.journal?("UPDATE child SET parent_id = 2 WHERE id = 1").should be_true
      Fixture.journal?("UPDATE child SET parent_id = 2 WHERE id = 1", foreign_keys: false).should be_false
    end

    context "at the boundary: a WHERE that names one row" do
      [
        "UPDATE strict_row SET a = ?, b = ? WHERE id = ?",
        "UPDATE strict_row SET a = 1 WHERE ? = id AND b > 3",
        "UPDATE strict_row SET a = 1 WHERE u = 'x'",
        "UPDATE strict_row AS s SET a = 1 WHERE s.rowid = 5",
        "UPDATE pair SET c = abs(c) WHERE a = 1 AND b = 2",
        "UPDATE child SET v = 1 WHERE id = 1",
        "UPDATE parent SET v = 1 WHERE id = 1",
        "UPDATE computed SET a = 1 WHERE id = 1",
        "UPDATE wide_key SET v = abs(v) WHERE a = 1 AND b = 2 AND c = 3 AND d = 4",
        "UPDATE wide_full INDEXED BY sqlite_autoindex_wide_full_1 SET v = abs(v) WHERE a = 1 AND b = 2 AND c IS 3 AND d = 4",
        "UPDATE narrow_indexed SET v = abs(v) WHERE a = 1 AND b = 2 AND c = 3",
        "UPDATE wide_key_indexed NOT INDEXED SET v = abs(v) WHERE a = 1 AND b = 2 AND c = 3 AND d = 4",
        "UPDATE wide_indexed INDEXED BY sqlite_autoindex_wide_indexed_1 SET v = abs(v) WHERE a = 1 AND b = 2 AND c = 3 AND d = 4",
        "UPDATE plain SET a = abs(a) WHERE id = -1",
        "UPDATE plain SET a = abs(a) WHERE id = +1",
        "UPDATE plain SET a = abs(a) WHERE id = 0 + 1",
        "UPDATE plain SET a = abs(a) WHERE id IS 1",
        "UPDATE plain SET a = abs(a) WHERE id IN (1)",
        "UPDATE plain SET a = abs(a) WHERE id = 1 COLLATE NOCASE",
        "UPDATE plain SET a = abs(a) WHERE id = (SELECT max(id) FROM parent)",
        "UPDATE plain SET a = abs(a) WHERE (id, a) = (1, 2)",
        "UPDATE plain NOT INDEXED SET a = abs(a) WHERE id = 1",
        "UPDATE cased SET v = abs(v) WHERE a = 'x' COLLATE NOCASE",
        "UPDATE lettered SET v = abs(v) WHERE k IS 'x'",
        "UPDATE lettered SET v = abs(v) WHERE k = CAST(1 AS TEXT)",
        "UPDATE lettered SET v = abs(v) WHERE n = 1",
        "UPDATE lettered INDEXED BY lettered_v SET n = abs(n) WHERE id = 1 AND v = 2",
      ].each do |sql|
        it "is no multi-write: #{sql}" do
          Fixture.flags(sql)[0].should be_false
        end
      end
    end

    context "just past the boundary: a WHERE that can name two" do
      [
        "UPDATE strict_row SET a = 1 WHERE id = 1 OR id = 2",
        "UPDATE strict_row SET a = 1 WHERE id = b",
        "UPDATE strict_row SET a = 1 WHERE id > 1",
        "UPDATE pair SET c = abs(c) WHERE a = 1",
        "UPDATE wide SET a = abs(1) WHERE a = 1 AND b = 2 AND c = 3 AND d = 4",
        "UPDATE cased SET v = abs(v) WHERE a = 1",
        "UPDATE partial SET v = abs(v) WHERE a = 1",
        "UPDATE wide_key SET v = abs(v) WHERE a = 1 AND b = 2 AND c = 3",
        "UPDATE wide_full SET v = abs(v) WHERE a = 1 AND b = 2 AND c IS 3 AND d = 4",
        "UPDATE wide_indexed SET v = abs(v) WHERE a = 1 AND b = 2 AND c = 3 AND d = 4",
        "UPDATE wide_key_indexed SET v = abs(v) WHERE a = 1 AND b = 2 AND c = 3 AND d = 4",
        "UPDATE plain SET a = abs(a) WHERE id = -b",
        "UPDATE plain SET a = abs(a) WHERE +id = 1",
        "UPDATE plain SET a = abs(a) WHERE id IS NULL",
        "UPDATE plain SET a = abs(a) WHERE id IS TRUE",
        "UPDATE plain SET a = abs(a) WHERE id IN (1, 2)",
        "UPDATE plain SET a = abs(a) WHERE id NOT IN (1)",
        "UPDATE plain SET a = abs(a) WHERE id = (SELECT max(id) FROM parent WHERE v = b)",
        "UPDATE lettered SET v = abs(v) WHERE n IS 1",
        "UPDATE lettered SET v = abs(v) WHERE k = CAST(1 AS INTEGER)",
        "UPDATE lettered SET v = abs(v) WHERE k = 'x' COLLATE NOCASE",
        "UPDATE lettered NOT INDEXED SET v = abs(v) WHERE k = 'x'",
        "UPDATE lettered INDEXED BY lettered_v SET n = abs(n) WHERE v = 2",
      ].each do |sql|
        it "has a journal: #{sql}" do
          Fixture.journal?(sql).should be_true
        end
      end

      it "has none without a check that is ABORT" do
        Fixture.journal?("UPDATE plain SET a = 1 WHERE id > 1").should be_false
      end
    end
  end

  describe "#delete" do
    it "gives a SET NULL that assigns the child's rowid a journal" do
      Fixture.flags("DELETE FROM quiet WHERE id = 1").should eq({true, true})
    end

    it "gives a function call in the WHERE of several rows a journal" do
      Fixture.journal?("DELETE FROM strict_row WHERE abs(a) = 1").should be_true
      Fixture.flags("DELETE FROM strict_row WHERE id = 1 AND abs(a) = 1").should eq({false, false})
      Fixture.flags("DELETE FROM pair WHERE b = 2 AND a = 1").should eq({false, false})
    end

    context "at the boundary: an action that cannot abort" do
      it "is a multi-write without a journal" do
        Fixture.flags("DELETE FROM loose WHERE id = 1").should eq({true, false})
        Fixture.flags("DELETE FROM parent").should eq({true, false})
        Fixture.flags("DELETE FROM child WHERE id = 1").should eq({true, false})
      end
    end

    context "just past the boundary: no action" do
      it "has no journal" do
        Fixture.journal?("DELETE FROM quiet", foreign_keys: false).should be_false
        Fixture.journal?("DELETE FROM plain WHERE a > 1").should be_false
        # OP_Clear deletes no row on its own.
        Fixture.flags("DELETE FROM strict_row")[0].should be_false
      end
    end
  end

  describe "#journal?" do
    it "needs both flags" do
      Fixture.flags("UPDATE strict_row SET a = 1").should eq({true, true})
    end

    context "at the boundary: only a multi-write" do
      it "is false" do
        Fixture.flags("UPDATE plain SET a = 1").should eq({true, false})
      end
    end

    context "just past the boundary: only a check that can abort" do
      it "is false" do
        Fixture.journal?("UPDATE strict_row SET a = 1 WHERE id = 1").should be_false
      end
    end
  end

  # Each part of the schema is walked once, so the analysis takes time in
  # step with the schema. A walk that repeats needs minutes for these, or
  # never ends.
  describe "a schema whose parts name each other" do
    limit = 2.seconds

    it "ends for virtual columns of two tables that name each other's column names" do
      found, time = Fixture.timed_flags(["CREATE TABLE invoice (id INTEGER PRIMARY KEY, net INT, tax INT, total AS (net + tax))",
                                         "CREATE TABLE quote (id INTEGER PRIMARY KEY, total INT, tax INT, net AS (total - tax))"],
        "INSERT INTO plain (a, b) SELECT invoice.total, quote.net FROM invoice JOIN quote ON invoice.id = quote.id")
      found.should eq({true, false})
      time.should be < limit
    end

    it "walks a chain of 25 virtual columns that each name the one before twice" do
      Fixture.timed_chain("c0").should eq({true, false})
      Fixture.timed_chain("abs(c0)").should eq({true, true})
    end

    it "walks 25 views and 25 WITH tables that each read the one before twice" do
      views = (1..25).map { |index| "CREATE VIEW w#{index} AS SELECT x.a FROM w#{index - 1} AS x JOIN w#{index - 1} AS y" }
      found, time = Fixture.timed_flags(["CREATE VIEW w0 AS SELECT abs(a) AS a FROM plain"] + views, "INSERT INTO plain (a) SELECT a FROM w25")
      found.should eq({true, true})
      time.should be < limit
      tables = (1..25).map { |index| "w#{index} AS (SELECT x.a FROM w#{index - 1} AS x JOIN computed AS c JOIN w#{index - 1} AS y)" }
      found, time = Fixture.timed_flags([] of String, "WITH w0 AS (SELECT a FROM plain), #{tables.join(", ")} INSERT INTO plain (a) SELECT a FROM w25")
      found.should eq({true, false})
      time.should be < limit
    end

    {10, 200}.each do |count|
      it "walks a ring of #{count} tables whose triggers write the next two" do
        setup = (0...count).map { |index| "CREATE TABLE ring#{index} (a)" }
        count.times do |index|
          setup << "CREATE TRIGGER turn#{index} AFTER INSERT ON ring#{index} BEGIN " \
                   "INSERT INTO ring#{(index + 1) % count} VALUES (1); INSERT INTO ring#{(index + 2) % count} VALUES (1); END"
        end
        found, time = Fixture.timed_flags(setup, "INSERT INTO ring0 VALUES (1)")
        found.should eq({true, true})
        time.should be < limit
      end

      it "walks a ring of #{count} foreign keys, two to a table" do
        setup = (0...count).map do |index|
          "CREATE TABLE ring#{index} (id INTEGER PRIMARY KEY, x REFERENCES ring#{(index + 1) % count}(id) ON DELETE CASCADE, " \
          "y REFERENCES ring#{(index + 2) % count}(id) ON DELETE CASCADE)"
        end
        found, time = Fixture.timed_flags(setup, "DELETE FROM ring0 WHERE id = 1")
        found.should eq({true, true})
        time.should be < limit
      end

      it "tries each of #{count} triggers that lead to a dropped table once" do
        setup = ["CREATE TABLE fired (id INTEGER PRIMARY KEY, x REFERENCES parent(id) ON DELETE CASCADE)"]
        setup.concat((0..count).map { |index| "CREATE TABLE ring#{index} (a)" })
        setup << "CREATE TRIGGER start AFTER DELETE ON fired BEGIN INSERT INTO ring0 VALUES (1); END"
        count.times do |index|
          setup << "CREATE TRIGGER turn#{index} AFTER INSERT ON ring#{index} BEGIN " \
                   "INSERT INTO ring#{Math.min(index + 2, count - 1)} VALUES (1); INSERT INTO ring#{index + 1} VALUES (1); END"
        end
        setup << "DROP TABLE ring#{count}"
        found, time = Fixture.timed_flags(setup, "DELETE FROM parent WHERE id = 1")
        found.should eq({true, true})
        time.should be < limit
      end
    end
  end

  # The analysis remembers the triggers it could not compile, and forgets
  # them when it ends: one prepared DELETE follows the schema.
  describe "a trigger whose table is missing for a while" do
    {
      "is created"                         => {["CREATE TABLE gone (a)"], [] of String},
      "is created in a rolled back change" => {["BEGIN", "CREATE TABLE gone (a)"], ["ROLLBACK"]},
    }.each do |change, (list_of_creations, list_of_removals)|
      it "works once the table #{change}" do
        Fixture.with_session do |session|
          Fixture.set_up_missing_table(session)
          delete = session.prepare("DELETE FROM parent WHERE id = 1")
          Fixture.error_of(session, delete).should eq("no such table: main.gone")
          list_of_creations.each { |statement| Fixture.run(session, statement) }
          Fixture.error_of(session, delete).should be_nil
          Fixture.run(session, "INSERT INTO parent VALUES (1, 1)")
          Fixture.run(session, "INSERT INTO fired VALUES (1, 1)")
          next if list_of_removals.empty?
          list_of_removals.each { |statement| Fixture.run(session, statement) }
          Fixture.error_of(session, delete).should eq("no such table: main.gone")
          Fixture.run(session, "CREATE TABLE gone (a)")
          Fixture.error_of(session, delete).should be_nil
        end
      end
    end

    it "works once another connection creates the table" do
      directory = File.tempname("grant_missing_table")
      Dir.mkdir_p(directory)
      path = File.join(directory, "shared.db")
      list_of_sessions = Array.new(2) do
        Fixture::Query::Session.new(Grant::SQLiteEngine::Database.new(Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::FileSystem.native, path), path))
      end
      begin
        first, second = list_of_sessions
        first.foreign_keys = true
        Fixture.run(first, "CREATE TABLE parent (id INTEGER PRIMARY KEY, v)")
        Fixture.set_up_missing_table(first)
        delete = first.prepare("DELETE FROM parent WHERE id = 1")
        Fixture.error_of(first, delete).should eq("no such table: main.gone")
        Fixture.run(second, "CREATE TABLE gone (a)")
        Fixture.error_of(first, delete).should be_nil
        Fixture.run(second, "CREATE INDEX gone_a ON gone(a)")
        Fixture.run(second, "INSERT INTO gone VALUES (2)")
        list_of_sessions.each(&.database.close)
        SQLiteFileCheck.expect_sound(path, {1, 2}, "gone")
      ensure
        FileUtils.rm_rf(directory)
      end
    end
  end

  # Grant refuses window functions and, on a view, UPDATE ... FROM and
  # RETURNING when it compiles them, so only the flags can be compared.
  describe "a statement Grant does not run yet" do
    it "reads the terms of a WINDOW and an OVER clause" do
      Fixture.journal?("UPDATE plain SET a = (SELECT sum(b) OVER w FROM plain WINDOW w AS (ORDER BY abs(a)))").should be_true
      Fixture.journal?("UPDATE plain SET a = (SELECT sum(b) OVER (PARTITION BY abs(a)) FROM plain)").should be_true
      Fixture.journal?("UPDATE plain SET a = (SELECT sum(b) OVER (ROWS abs(1) PRECEDING) FROM plain)").should be_true
      # A window function counts, whatever its terms are.
      Fixture.journal?("UPDATE plain SET a = (SELECT sum(b) OVER w FROM plain WINDOW w AS (ORDER BY a))").should be_true
    end

    it "reads the FROM and the RETURNING of a view's write" do
      Fixture.journal?("UPDATE seen SET id = 2 FROM (SELECT abs(1) AS x)").should be_true
      Fixture.journal?("UPDATE seen SET id = 2 RETURNING abs(id)").should be_true
      Fixture.journal?("INSERT INTO seen (a) VALUES (1) RETURNING abs(a)").should be_true
      Fixture.journal?("DELETE FROM seen RETURNING abs(id)").should be_true
      Fixture.journal?("UPDATE seen SET id = 2 FROM plain RETURNING id").should be_false
      Fixture.journal?("DELETE FROM seen RETURNING id").should be_false
    end
  end

  describe "#view_write" do
    it "reads the INSTEAD OF trigger's program" do
      Fixture.flags("UPDATE seen SET a = 1").should eq({true, true})
      Fixture.flags("INSERT INTO seen (a) VALUES (1)").should eq({true, false})
      Fixture.flags("DELETE FROM seen").should eq({true, false})
    end

    context "at the boundary: the trigger's column is assigned" do
      it "codes the trigger" do
        Fixture.journal?("UPDATE seen SET id = 1, a = 2").should be_true
      end
    end

    context "just past the boundary: another column is assigned" do
      it "codes no trigger" do
        Fixture.journal?("UPDATE seen SET id = 1").should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::TriggerProgramCache do
  describe "#program_for" do
    it "compiles the trigger's body for the conflict policy" do
      with_gone_trigger([] of String) do |cache, session, trigger, target|
        program = cache.program_for(session, trigger, target, Fixture::Query::ConflictAction::Ignore)
        program.trigger.should be(trigger)
        program.override.should eq(Fixture::Query::ConflictAction::Ignore)
        program.list_of_steps.size.should eq(1)
      end
    end

    context "at the boundary: a program asked for again" do
      it "serves the one it has, and another for another policy" do
        with_gone_trigger([] of String) do |cache, session, trigger, target|
          program = cache.program_for(session, trigger, target, Fixture::Query::ConflictAction::Default)
          cache.program_for(session, trigger, target, Fixture::Query::ConflictAction::Default).should be(program)
          cache.program_for(session, trigger, target, Fixture::Query::ConflictAction::Ignore).should_not be(program)
        end
      end
    end

    context "just past the boundary: the body names a dropped table" do
      it "fails every time, and keeps no half of the program" do
        with_gone_trigger(["DROP TABLE gone"]) do |cache, session, trigger, target|
          2.times do
            expect_raises(Grant::SQLiteEngine::SQLError, "no such table: main.gone") do
              cache.program_for(session, trigger, target, Fixture::Query::ConflictAction::Default)
            end
          end
        end
      end
    end
  end

  describe "#compiles?" do
    it "is true for a program whose tables are there" do
      compiles_gone_trigger?([] of String).should eq([true, true])
    end

    context "at the boundary: the table is dropped and created again" do
      it "is true" do
        compiles_gone_trigger?(["DROP TABLE gone", "CREATE TABLE gone (z)"]).should eq([true, true])
      end
    end

    context "just past the boundary: the table or its column is gone" do
      it "is false, asked once or twice" do
        dropped = compiles_gone_trigger?(["DROP TABLE gone"])
        dropped.should eq([false, false])
        dropped.first.should_not be_true
        compiles_gone_trigger?(["DROP TABLE gone", "CREATE TABLE gone (z, y)"]).should eq([false, false])
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ForeignKeyPreparation do
  describe ".referencing" do
    it "lists the child tables whose keys name the table, the newest first" do
      children_of("parent").should eq(["second", "child"])
    end

    context "at the boundary: one key" do
      it "lists its table" do
        children_of("loose").should eq(["loose_child"])
      end
    end

    context "just past the boundary: no key" do
      it "is empty" do
        children_of("plain").should be_empty
      end
    end
  end

  describe ".same_name?" do
    it "is true for one name" do
      Fixture::Query::ForeignKeyPreparation.same_name?("parent", "parent").should be_true
    end

    context "at the boundary: another case" do
      it "is true" do
        Fixture::Query::ForeignKeyPreparation.same_name?("parent", "PARENT").should be_true
      end
    end

    context "just past the boundary: one byte more" do
      it "is false" do
        Fixture::Query::ForeignKeyPreparation.same_name?("parent", "parents").should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::InsertPlan do
  describe "#run" do
    it "loses the transaction to a full database without a journal" do
      open_after_failures(["OFF"]).should eq([false])
    end

    context "at the boundary: recursive_triggers turns on between two runs" do
      it "works the journal out again" do
        open_after_failures(["OFF", "ON"]).should eq([false, true])
      end
    end

    context "just past the boundary: it turns off again" do
      it "goes back to none" do
        list_of_answers = open_after_failures(["ON", "ON", "OFF"])
        list_of_answers.should eq([true, true, false])
        list_of_answers.last.should_not be_true
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::StatementJournal do
  describe ".delete_in_rowid_order?" do
    it "collects the rows of a parent first: their actions write" do
      StatementJournalFixture.deletes_in_rowid_order?("DELETE FROM parent WHERE v = 1").should be_true
    end

    context "at the boundary: a subquery in WHERE" do
      it "collects the rows first" do
        StatementJournalFixture.deletes_in_rowid_order?("DELETE FROM plain WHERE a = (SELECT 1)").should be_true
      end
    end

    context "just past the boundary: a plain WHERE and no foreign key work" do
      it "deletes each row as the scan finds it" do
        StatementJournalFixture.deletes_in_rowid_order?("DELETE FROM plain WHERE a = 1").should be_false
        StatementJournalFixture.deletes_in_rowid_order?("DELETE FROM parent WHERE v = 1", foreign_keys: false).should be_false
      end
    end
  end

  describe ".for_delete" do
    it "is the journal of the DELETE" do
      Fixture.with_session do |session|
        statement = Fixture.delete("DELETE FROM quiet")
        Fixture::Query::StatementJournal.for_delete(session, Fixture.table(session, statement.table), statement).should be_true
      end
    end

    context "at the boundary: one parent row" do
      it "has the journal its action needs" do
        Fixture.with_session do |session|
          statement = Fixture.delete("DELETE FROM quiet WHERE id = 1")
          Fixture::Query::StatementJournal.for_delete(session, Fixture.table(session, statement.table), statement).should be_true
        end
      end
    end

    context "just past the boundary: foreign keys are off" do
      it "has none" do
        Fixture.with_session(foreign_keys: false) do |session|
          statement = Fixture.delete("DELETE FROM quiet WHERE id = 1")
          Fixture::Query::StatementJournal.for_delete(session, Fixture.table(session, statement.table), statement).should be_false
        end
      end
    end
  end

  describe ".for_view_write" do
    it "is the journal of the view's triggers" do
      view_journal?("UPDATE seen SET a = 1").should be_true
    end

    context "at the boundary: the trigger's column among others" do
      it "has a journal" do
        view_journal?("UPDATE seen SET id = 2, a = 1").should be_true
      end
    end

    context "just past the boundary: a program that cannot abort" do
      it "has none" do
        view_journal?("DELETE FROM seen").should be_false
      end
    end
  end

  describe ".source_positions" do
    it "gives the position of each column named" do
      source_positions("INSERT INTO plain (b, id) VALUES (1, 2)").should eq([2, 0])
      source_positions("INSERT INTO plain (rowid, a) VALUES (1, 2)").should eq([0, 1])
      source_positions("INSERT INTO cased (rowid, a) VALUES (1, 2)").should eq([-1, 0])
    end

    context "at the boundary: no column named" do
      it "gives every column that is not generated" do
        source_positions("INSERT INTO plain VALUES (1, 2, 3)").should eq([0, 1, 2])
        source_positions("INSERT INTO computed VALUES (1, 2)").should eq([0, 1])
      end
    end

    context "just past the boundary: DEFAULT VALUES" do
      it "gives none" do
        source_positions("INSERT INTO plain DEFAULT VALUES").should be_empty
      end
    end
  end

  describe ".several_rows?" do
    it "is true for a SELECT, whatever it returns" do
      Fixture::Query::StatementJournal.several_rows?(Fixture.insert("INSERT INTO plain SELECT 1, 2, 3")).should be_true
    end

    context "at the boundary: two VALUES rows" do
      it "is true" do
        Fixture::Query::StatementJournal.several_rows?(Fixture.insert("INSERT INTO plain VALUES (1, 2, 3), (2, 3, 4)")).should be_true
      end
    end

    context "just past the boundary: one VALUES row, or none" do
      it "is false" do
        Fixture::Query::StatementJournal.several_rows?(Fixture.insert("INSERT INTO plain VALUES (1, 2, 3)")).should be_false
        Fixture::Query::StatementJournal.several_rows?(Fixture.insert("INSERT INTO plain DEFAULT VALUES")).should be_false
      end
    end
  end
end

private def children_of(table_name : String) : Array(String)
  Fixture.with_session do |session|
    session.prepare("CREATE TABLE second (y REFERENCES Parent(id))").step
    table = session.write_table(table_name) || raise "missing #{table_name}"
    Fixture::Query::ForeignKeyPreparation.referencing(session, table).map(&.first.name)
  end
end

# Whether the transaction is still open after one prepared REPLACE of two rows
# fills the database, for each setting of recursive_triggers in turn. With it
# on, the recheck after the DELETE trigger gives the statement a journal, which
# undoes the statement alone; without a journal the whole transaction goes.
private def open_after_failures(settings : Array(String)) : Array(Bool)
  Fixture.with_session do |session|
    ["CREATE TABLE t (a UNIQUE, b)", "CREATE TRIGGER d AFTER DELETE ON t BEGIN SELECT 1; END",
     "CREATE TABLE big (a, b)", "INSERT INTO big VALUES (1, 'x'), (2, zeroblob(100000))"].each { |statement| session.prepare(statement).step }
    pages = session.prepare("PRAGMA page_count").all_rows[0][0]
    session.prepare("PRAGMA max_page_count = #{pages}").step
    replace = session.prepare("INSERT OR REPLACE INTO t SELECT a, b FROM big")
    settings.map do |setting|
      session.prepare("PRAGMA recursive_triggers = #{setting}").step
      session.prepare("BEGIN").step
      expect_raises(Grant::SQLiteEngine::SQLError, "database or disk is full") { replace.step }
      replace.reset
      still_open = session.in_transaction?
      session.prepare("SELECT count(*) FROM t").all_rows[0][0].should eq(0)
      session.prepare("ROLLBACK").step if still_open
      still_open
    end
  end
end

# Yields a new cache, and a trigger of `plain` that writes `gone`, after
# *changes* to the schema.
private def with_gone_trigger(changes : Array(String), & : Fixture::Query::TriggerProgramCache, Fixture::Query::Session, Fixture::Query::TriggerDefinition, Fixture::Query::TriggerTarget -> T) : T forall T
  Fixture.with_session do |session|
    setup = ["CREATE TABLE gone (a)", "CREATE TRIGGER r AFTER DELETE ON plain BEGIN INSERT INTO gone VALUES (1); END"]
    (setup + changes).each { |statement| session.prepare(statement).step }
    table = session.write_table("plain") || raise "missing plain"
    yield Fixture::Query::TriggerProgramCache.new, session, table.list_of_triggers(session).first, table.trigger_target
  end
end

# What one cache answers, asked twice, about that trigger.
private def compiles_gone_trigger?(changes : Array(String)) : Array(Bool)
  with_gone_trigger(changes) do |cache, session, trigger, target|
    Array.new(2) { cache.compiles?(session, trigger, target, Fixture::Query::ConflictAction::Default) }
  end
end

private def view_journal?(sql : String) : Bool
  Fixture.with_session do |session|
    view = session.view("seen") || raise "missing seen"
    statement = Fixture::SQL::Parser.parse(sql) || raise "expected a write: #{sql}"
    Fixture::Query::StatementJournal.for_view_write(session, view, statement, Fixture::Query::ConflictAction::Default)
  end
end

private def source_positions(sql : String) : Array(Int32)
  Fixture.with_session do |session|
    statement = Fixture.insert(sql)
    Fixture::Query::StatementJournal.source_positions(Fixture.table(session, statement.table), statement)
  end
end
