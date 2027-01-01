require "spec"
require "file_utils"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/query_oracle"
require "../../../support/sqlite_engine/read_counter"

# One example for each rule of the planner and of the list searches that no other
# example settles: which index is searched, when a list is left to the plan without
# a search, and what a damaged file, an error or an interrupt does to a search.
module IndexListRules
  alias Core = Grant::SQLiteEngine
  alias Query = Grant::SQLiteEngine::Query
  alias Value = Grant::SQLiteEngine::Value

  # Stops a search that never ends, so its example fails.
  MOST_STEPS = 200_000_u32

  # 3,000 rows; `rare` matches one row in 100, `late` only rows from 2,001 on.
  SETUP = <<-SQL
    CREATE TABLE facts (id INTEGER PRIMARY KEY, code TEXT, tag TEXT, rare INTEGER, a INTEGER, b INTEGER, late INTEGER, wide INTEGER, v TEXT);
    CREATE UNIQUE INDEX facts_code ON facts (code);
    CREATE UNIQUE INDEX facts_tag ON facts (tag);
    CREATE INDEX facts_ab ON facts (a, b);
    CREATE INDEX facts_late ON facts (late);
    CREATE INDEX facts_late_v ON facts (late, v);
    CREATE INDEX facts_a ON facts (a);
    CREATE INDEX facts_rare ON facts (rare);
    CREATE INDEX facts_wide ON facts (wide, abs(b));
    CREATE INDEX facts_wide_v ON facts (abs(wide), wide);
    WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 3000)
    INSERT INTO facts SELECT i, 'c' || i, 't' || i, i % 100, i % 5, i % 40, CASE WHEN i > 2000 THEN i % 100 END, i % 100, 'v' || i FROM c;
    CREATE TABLE other (id INTEGER PRIMARY KEY, n INTEGER);
    INSERT INTO other SELECT id, id FROM facts WHERE id <= 30;
    CREATE TABLE keyless (id TEXT PRIMARY KEY, k INTEGER, v INTEGER) WITHOUT ROWID;
    CREATE INDEX keyless_k ON keyless (k);
    INSERT INTO keyless SELECT 'p' || id, rare, id FROM facts;
    CREATE TABLE edges (id INTEGER PRIMARY KEY, k INTEGER);
    INSERT INTO edges VALUES (-9223372036854775808, 1), (-9223372036854775807, 2), (-1, 3), (0, 1), (7, 2), (9223372036854775806, 1), (9223372036854775807, 2);
    CREATE INDEX edges_k ON edges (k);
    CREATE TABLE patches (id INTEGER PRIMARY KEY, k INTEGER);
    WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 40000)
    INSERT INTO patches SELECT i, i <= 16850 OR (i - 16851) % 200 = 0 FROM c;
    CREATE INDEX patches_k ON patches (k);
    CREATE TABLE pairs (id INTEGER PRIMARY KEY, p INTEGER, q INTEGER);
    INSERT INTO pairs SELECT id, id % 2, id FROM facts;
    CREATE UNIQUE INDEX pairs_pq ON pairs (p, q);
    CREATE TABLE halves (id INTEGER PRIMARY KEY, low INTEGER, high INTEGER);
    INSERT INTO halves VALUES (1, 1, 16850), (2, 16851, 40000);
    SQL

  # An error for each row that the plan without a search reads.
  OVERFLOW = "abs(-9223372036854775807 - 1)"

  # Each way of a search with a list that ends with LAST. *along* needs the plan
  # that reads the index of both columns; no row with a = 1 has b = 2.
  WAYS = {
    "merged"            => "facts WHERE rare IN (1, LAST)",
    "along"             => "facts INDEXED BY facts_ab WHERE a = 1 AND b IN (2, LAST)",
    "gathered in turns" => "facts WHERE rare IN (#{(1..17).join(", ")}, LAST)",
    "gathered at once"  => "facts WHERE code IN ('c3', 'c4', LAST) AND a >= 0",
  }

  def self.session(path : String) : Query::Session
    Query::Session.new(Core::Database.open(path, read_write: true))
  end

  # The rows of *sql*, or what it raised, and the entries and rows read for it.
  def self.run(session : Query::Session, sql : String) : {Array(Array(Value)) | String, UInt64}
    steps = 0_u32
    session.progress_handler(1) { (steps += 1) > MOST_STEPS }
    before = SQLiteReadCounter.count
    answer = begin
      outcome = SQLiteQueryOracle.engine_query(session, sql)
      outcome.error || outcome.list_of_rows
    rescue error : Core::CorruptDatabase
      error.message.to_s
    end
    {answer, SQLiteReadCounter.count - before}
  ensure
    session.clear_progress_handler
  end

  # *sql* with `OR 0` after its lists, which no search takes.
  def self.without_search(sql : String) : String
    String.build do |text|
      rest = sql
      while found = rest.match(/[\w.]+ IN \(/)
        depth = 1
        last = found.end
        while depth > 0
          depth += 1 if rest[last] == '('
          depth -= 1 if rest[last] == ')'
          last += 1
        end
        text << found.pre_match << '(' << rest[found.begin...last] << " OR 0)"
        rest = rest[last..]
      end
      text << rest
    end
  end

  # Runs *setup* on a new file and gives a session on it.
  def self.with_file(directory : Path, name : String, setup : String, & : Query::Session ->) : Nil
    path = (directory / "#{name}.db").to_s
    FileUtils.rm_rf(path)
    oracle = SQLiteQueryOracle::Connection.new(path)
    message = oracle.exec(setup)
    oracle.close
    raise "setup failed: #{message}" if message
    yield session(path)
    FileUtils.rm_rf(path)
  end
end

describe "the rules of a list search on Grant's SQLite engine" do
  directory = Path[Dir.tempdir] / "grant-index-list-rules-#{Process.pid}"
  Dir.mkdir_p(directory)
  Spec.after_suite { FileUtils.rm_rf(directory) }
  path = (directory / "rules.db").to_s
  oracle = SQLiteQueryOracle::Connection.new(path)
  if message = oracle.exec(IndexListRules::SETUP)
    raise "fixture setup failed: #{message}"
  end
  session = IndexListRules.session(path)

  describe "the choice of the planner" do
    # The rule, the statement, and the most entries and rows it reads; the plan
    # without a search or with another index reads more.
    {
      {"takes the index that names whole keys before one that a longer key fits", "SELECT id FROM facts WHERE a IN (1, 2) AND b IN (1, 2) AND code IN ('c2901', 'c2902')", 8},
      {"takes the index with the most columns that lists name before a newer one", "SELECT id FROM facts WHERE a IN (1) AND b IN (36)", 80},
      {"takes the index that the statement reads anyway", "SELECT id, v FROM facts WHERE late IN (7, 9) ORDER BY late, v LIMIT 1", 3},
      {"takes the index without further columns before a newer, longer one", "SELECT id, v FROM facts WHERE late IN (7, 9) LIMIT 1", 3},
      {"reads the columns from the index that holds them", "SELECT id, rare FROM facts WHERE rare IN (7, 9)", 64},
    }.each do |(rule, sql, most)|
      it rule do
        plain, plain_read = IndexListRules.run(session, IndexListRules.without_search(sql))
        answer, read = IndexListRules.run(session, sql)
        answer.should eq(plain)
        plain_read.should be > most
        read.should be <= most
      end
    end

    # Each of them reads what the plan without a search reads, no entry more.
    {
      {"leaves a WITHOUT ROWID table to it", "SELECT id, v FROM keyless WHERE k IN (1, 2)"},
      {"leaves a row that a unique index names to it", "SELECT id FROM facts WHERE code = 'c5' AND tag IN ('t1', 't2', 't3', 't4', 't5')"},
      {"passes over an index with an expression among its columns", "SELECT id FROM facts WHERE wide IN (3, 4)"},
      {"leaves a list with a subquery on the same row to it", "SELECT id FROM facts WHERE rare IN ((SELECT facts.b), 99)"},
      {"finds nothing beside a bound that is NULL", "SELECT id FROM facts WHERE a = 1 AND b IN (1, 2) AND b > NULL"},
    }.each do |(rule, sql)|
      it rule do
        plain, plain_read = IndexListRules.run(session, IndexListRules.without_search(sql))
        answer, read = IndexListRules.run(session, sql)
        answer.should eq(plain)
        SQLiteQueryOracle.difference(oracle.query(sql), SQLiteQueryOracle.engine_query(session, sql), false).should be_nil
        read.should eq(plain_read)
      end
    end

    # Every row with `a` 1 is a match, more than the 256 before the first look.
    it "leaves no stretch to the index of an equality, which has no start by rowid" do
      sql = "SELECT id FROM facts WHERE a = 1 AND b IN (1, 6, 11, 16, 21, 26, 31, 36)"
      plain, plain_read = IndexListRules.run(session, IndexListRules.without_search(sql))
      answer, read = IndexListRules.run(session, sql)
      answer.should eq(plain)
      answer.size.should eq(600)
      (read * 4).should be <= plain_read * 5 + 192
    end

    # Each value of `p` has 1,500 rows, so a statement that stops early does not
    # wait for all of them.
    it "takes turns with the plan where the list names a part of a unique key" do
      sql = "SELECT id FROM pairs WHERE p IN (0) LIMIT 1"
      plain, plain_read = IndexListRules.run(session, IndexListRules.without_search(sql))
      answer, read = IndexListRules.run(session, sql)
      answer.should eq(plain)
      (read * 4).should be <= plain_read * 5 + 192
    end

    # Such a function can give another value to each row.
    {"beside an equality"                     => "SELECT id FROM facts WHERE a = next_a() AND b IN (1, 6, 12)",
     "in a subquery that reads the outer row" => "SELECT f.id FROM other o CROSS JOIN facts f WHERE o.id <= 2 AND f.rare IN ((SELECT o.id + next_a()), 99)",
    }.each do |place, sql|
      it "calls a function #{place} as often as the plan does" do
        calls = 0
        session.register_function("next_a", 0) { |_| ((calls += 1).to_i64 % 5).as(IndexListRules::Value) }
        found = [IndexListRules.without_search(sql), sql].map do |statement|
          calls = 0
          {IndexListRules.run(session, statement), calls}
        end
        found[1].should eq(found[0])
        calls.should be > 0
      end
    end

    it "calls a function of the app for each row" do
      calls = 0
      session.register_function("turn", 0) { |_| (calls += 1).to_i64 % 2 == 0 ? 1_i64.as(IndexListRules::Value) : 200_i64.as(IndexListRules::Value) }
      answer, _ = IndexListRules.run(session, "SELECT count(*) FROM facts WHERE rare IN (turn())")
      calls.should eq(3_000)
      # Every second row of `rare` 1 gets the value 1, or none of them.
      answer.should eq(IndexListRules.run(session, "SELECT count(*) FROM facts WHERE (rare IN (turn()) OR 0)")[0])
    end
  end

  describe "a value of the list" do
    IndexListRules::WAYS.each do |way, condition|
      it "raises its error as the plan without a search does, #{way}" do
        ["", " ORDER BY id DESC", " AND id > 100"].each do |ending|
          sql = "SELECT id FROM #{condition.sub("LAST", IndexListRules::OVERFLOW)}#{ending}"
          IndexListRules.run(session, IndexListRules.without_search(sql))[0].should eq("integer overflow")
          IndexListRules.run(session, sql)[0].should eq("integer overflow")
        end
      end

      it "raises no error when no row is read, #{way}" do
        none = condition.includes?("a ") ? condition.sub("a = 1", "a = 77").sub("a >= 0", "a >= 77") : "#{condition} AND id > 9000"
        IndexListRules.run(session, "SELECT id FROM #{none.sub("LAST", IndexListRules::OVERFLOW)}").should eq({[] of Array(IndexListRules::Value), 0})
      end

      it "ends the statement when its subquery is interrupted, #{way}" do
        sql = "SELECT id FROM #{condition.sub("LAST", "(SELECT max(n) FROM other)")}"
        # One interrupt at each step until the statement ends without one.
        endings = (1..400).map do |step|
          steps = 0
          session.progress_handler(1) { (steps += 1) == step }
          error = SQLiteQueryOracle.engine_query(session, sql).error
          session.clear_progress_handler
          {error, steps >= step}
        end
        endings.each { |error, reached| error.should eq(reached ? "interrupted" : nil) }
        endings.count(&.[1]).should be >= 30
      end
    end

    it "is not read when the statement ends before the search" do
      sql = "SELECT id FROM facts WHERE id > 9000 AND rare IN (#{(1..17).join(", ")}, (SELECT max(n) FROM other))"
      IndexListRules.run(session, sql).should eq({[] of Array(IndexListRules::Value), 0})
    end
  end

  describe "a search in rowid order" do
    it "reads up to the lowest and the highest rowid there are, also after a write after each row" do
      ["", " ORDER BY id", " ORDER BY id DESC", " AND id >= 0", " AND id <= 0 ORDER BY id DESC"].each do |ending|
        ["1, 2", "2", "1", "3", (1..17).join(", ")].each do |list|
          sql = "SELECT id FROM edges WHERE k IN (#{list})#{ending}"
          {false, true}.each do |writes|
            answers = {sql, IndexListRules.without_search(sql)}.map do |statement|
              query = session.prepare(statement)
              session.begin_statement_read
              session.add_open_read(query)
              list_of_ids = [] of IndexListRules::Value
              while list_of_ids.size < 20 && query.step
                list_of_ids << query.row[0]
                SQLiteQueryOracle.engine_query(session, "UPDATE other SET n = n WHERE id = 1").error.should be_nil if writes
              end
              session.forget_open_read(query)
              session.end_statement_read
              list_of_ids
            end
            answers[0].should eq(answers[1])
            answers[0].should eq(answers[0].uniq)
          end
        end
      end
    end

    # The first outer row meets 16,850 matches in a row and ends in a stretch of
    # 16,384 rows. The second one meets one match in 200, the first of them close by.
    it "learns how close the matches lie anew for each outer row" do
      sql = "SELECT h.id, (SELECT count(*) FROM patches p WHERE p.k IN (1) AND p.id BETWEEN h.low AND h.high) FROM halves h"
      answer, read = IndexListRules.run(session, sql)
      answer.should eq([[1, 16_850], [2, 116]])
      _, first_read = IndexListRules.run(session, "#{sql} WHERE h.id = 1")
      (read - first_read).should be <= 300
    end

    # 170 matches in 3,000 rows. A run that reads fewer rows than the one before is
    # credited with the rest of the table, so the next search waits for fewer.
    it "keeps a gathered search in a joined table cheap" do
      sql = "SELECT count(*) FROM other o CROSS JOIN facts f WHERE f.late IN (#{(1..17).join(", ")})"
      plain, plain_read = IndexListRules.run(session, IndexListRules.without_search(sql))
      answer, read = IndexListRules.run(session, sql)
      answer.should eq(plain)
      (read * 5).should be < plain_read
    end

    # The first two outer rows have a range of 3,000 rows, the other ones one row
    # each. Each search reads an entry for each of 16 values.
    it "takes no credit for a whole table where it reads a range of rowids" do
      list = (0..15).join(", ") { |value| "#{value}.5" }
      sql = "SELECT count(*) FROM facts o CROSS JOIN facts f WHERE f.rare IN (#{list}) AND f.id BETWEEN o.id AND CASE WHEN o.id <= 2 THEN 3000 ELSE o.id END"
      plain, plain_read = IndexListRules.run(session, IndexListRules.without_search(sql))
      answer, read = IndexListRules.run(session, sql)
      answer.should eq(plain)
      plain_read.should be > 9_000
      (read * 4).should be <= plain_read * 5 + 192
    end

    it "keeps rare matches in a joined table cheap" do
      sql = "SELECT count(*) FROM other o CROSS JOIN facts f WHERE f.rare IN (7, 9) AND f.id BETWEEN o.id * 90 AND o.id * 90 + 1000"
      plain, plain_read = IndexListRules.run(session, IndexListRules.without_search(sql))
      answer, read = IndexListRules.run(session, sql)
      answer.should eq(plain)
      (read * 5).should be < plain_read
    end
  end

  # The whole table has paid for the next search, so it goes first again. The rows
  # of `facts` are read in the order of an index, and the keys have no row.
  it "searches first for each outer row once whole tables have paid for it" do
    {"ORDER BY f.code", ""}.each do |order|
      sql = "SELECT o.id, (SELECT f.id FROM facts f WHERE f.tag IN ('x' || o.id, 'y', 'z') #{order} LIMIT 1) FROM other o"
      answer, read = IndexListRules.run(session, sql)
      answer.should eq(IndexListRules.run(session, IndexListRules.without_search(sql))[0])
      read.should be <= 30 * 5 + 30
    end
  end

  # The first outer row reads 3,000 rows of one key, the other ones a single row.
  it "keeps the promise when a write deletes rows between two outer rows" do
    IndexListRules.with_file(directory, "deleted", "CREATE TABLE t (id INTEGER PRIMARY KEY, k INTEGER); WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 3000) INSERT INTO t SELECT i, 1 FROM c; INSERT INTO t VALUES (9000, 9000); CREATE INDEX tk ON t (k); CREATE TABLE outer_rows (id INTEGER PRIMARY KEY); INSERT INTO outer_rows SELECT id FROM t") do |changing|
      sql = "SELECT o.id, (SELECT count(*) FROM t WHERE t.k IN (o.id, -1, -2)) FROM outer_rows o"
      reads = {sql, IndexListRules.without_search(sql)}.map do |statement|
        SQLiteQueryOracle.engine_query(changing, "BEGIN").error.should be_nil
        query = changing.prepare(statement)
        changing.begin_statement_read
        changing.add_open_read(query)
        read = SQLiteReadCounter.reads do
          query.step.should be_true
          query.row[1].should eq(3_000)
          SQLiteQueryOracle.engine_query(changing, "DELETE FROM t WHERE k = 1").error.should be_nil
          while query.step
          end
        end
        changing.forget_open_read(query)
        changing.end_statement_read
        SQLiteQueryOracle.engine_query(changing, "ROLLBACK")
        read
      end
      (reads[0] * 4).should be <= reads[1] * 5 + 192
    end
  end

  it "runs again after a run that a rollback ended" do
    ["rare IN (1, 2)", "a = 1 AND b IN (1, 2)", "rare IN (#{(1..17).join(", ")})"].each do |condition|
      query = session.prepare("SELECT id FROM facts WHERE #{condition}")
      # collar: none, a local block that reads two rows with a write between them.
      two_rows = ->(write : String) do
        query.reset
        SQLiteQueryOracle.engine_query(session, "BEGIN").error.should be_nil
        session.begin_statement_read
        session.add_open_read(query)
        begin
          2.times do
            query.step.should be_true
            write.split("; ").each { |sql| SQLiteQueryOracle.engine_query(session, sql).error.should be_nil }
          end
          nil
        rescue error : Grant::SQLiteEngine::SQLError
          error.message
        ensure
          session.forget_open_read(query)
          session.end_statement_read
          SQLiteQueryOracle.engine_query(session, "ROLLBACK")
        end
      end
      two_rows.call("UPDATE other SET n = n WHERE id = 1").should be_nil
      # The second one leaves the plan as it was, so the next run uses it again.
      ["CREATE TABLE added (x); ROLLBACK", "SAVEPOINT s; CREATE TABLE added (x); ROLLBACK TO s"].each do |rollback|
        two_rows.call(rollback).should eq("abort due to ROLLBACK")
        two_rows.call("UPDATE other SET n = n WHERE id = 1").should be_nil
      end
    end
  end

  describe "an index that does not fit its table" do
    # The rows 2 and 5 are taken away while the schema does not show the index. Row
    # 3 behind the first gap matches too.
    it "passes over an entry whose row is gone" do
      setup = <<-SQL
        CREATE TABLE t (id INTEGER PRIMARY KEY, k INTEGER, v TEXT);
        INSERT INTO t VALUES (1, 1, 'a'), (2, 1, 'b'), (3, 1, 'c'), (4, 2, 'd'), (5, 1, 'e');
        CREATE INDEX tk ON t (k);
        CREATE TABLE kept AS SELECT * FROM sqlite_schema WHERE name = 'tk';
        PRAGMA writable_schema = ON;
        DELETE FROM sqlite_schema WHERE name = 'tk';
        PRAGMA writable_schema = RESET;
        DELETE FROM t WHERE id IN (2, 5);
        PRAGMA writable_schema = ON;
        INSERT INTO sqlite_schema SELECT * FROM kept;
        PRAGMA writable_schema = OFF;
        SQL
      IndexListRules.with_file(directory, "gone", setup) do |damaged|
        ["", " ORDER BY id DESC"].each do |ending|
          sql = "SELECT id, v FROM t WHERE k IN (1, 7)#{ending}"
          answer, _ = IndexListRules.run(damaged, sql)
          answer.should eq(IndexListRules.run(damaged, IndexListRules.without_search(sql))[0])
        end
      end
    end

    # The entries of one key lie by falling rowids. Thirty rows are found without a
    # stretch of the scan, so only the entry before shows it.
    it "raises when the rowids of a key are out of order" do
      {30 => ["", " ORDER BY id DESC"], 900 => ["", " ORDER BY id DESC", " AND id > 200", " AND id < 200 ORDER BY id DESC"]}.each do |rows, list_of_endings|
        setup = <<-SQL
          CREATE TABLE t (id INTEGER PRIMARY KEY, k INTEGER, z INTEGER);
          WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < #{rows}) INSERT INTO t SELECT i, i % 3, 1000 - i FROM c;
          CREATE INDEX tk ON t (k, z);
          PRAGMA writable_schema = ON;
          UPDATE sqlite_schema SET sql = 'CREATE INDEX tk ON t (k)' WHERE name = 'tk';
          PRAGMA writable_schema = OFF;
          SQL
        IndexListRules.with_file(directory, "falling", setup) do |damaged|
          list_of_endings.each do |ending|
            IndexListRules.run(damaged, "SELECT id FROM t WHERE k IN (1, 2)#{ending}")[0]
              .should eq("database disk image is malformed: an index entry lies before the rowid that a search asked for")
          end
        end
      end
    end

    # One row at a time says that it is row 5. Where a stretch of the scan ends
    # there, the search would start again at row 6.
    it "raises when the scan ends at a row that is out of order, not to read rows twice" do
      file = directory / "rows.db"
      table = SQLiteQueryOracle::Connection.new(file.to_s)
      table.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, k INTEGER, v TEXT); WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 900) INSERT INTO t SELECT i, 1, 'row-' || i FROM c; CREATE INDEX tk ON t (k)").should be_nil
      table.close
      bytes = File.open(file, &.getb_to_end)
      message = "database disk image is malformed: a row lies before the rowid that a scan has reached"
      endings = (200..600).map do |row|
        changed = bytes.dup
        # The rowid takes two bytes, before a header of four.
        place = (0..bytes.size - 7).find! { |at| bytes[at, 7] == "row-#{row}".to_slice } - 6
        ((bytes[place].to_u32 & 0x7f) << 7 | bytes[place + 1]).should eq(row)
        changed[place] = 0x80
        changed[place + 1] = 5
        File.write(file, changed)
        answer, _ = IndexListRules.run(IndexListRules.session(file.to_s), "SELECT id FROM t WHERE k IN (1, 2)")
        answer.is_a?(String) ? answer : answer.size <= 900
      end
      endings.uniq.map(&.to_s).sort!.should eq([message, "true"])
    end
  end

  # An index built in one collation whose definition names another: the 216 files
  # of three rows. The healthy ones among them answer as the plan without a search.
  it "ends each search of an index that is out of order, with a named error or an answer" do
    list_of_messages = {"key", "rowid"}.map { |place| "database disk image is malformed: an index entry lies before the #{place} that a search asked for" }
    ended = Hash(String, UInt32).new(0_u32)
    list_of_faults = [] of String
    letters = ["a", "B", "c", "E", "F", "f"]
    letters.each_repeated_permutation(3) do |values|
      entries = values.map_with_index { |value, index| {value, index} }.sort!
      in_order = entries == entries.sort_by { |(value, index)| {value.downcase, index} }
      setup = <<-SQL
        CREATE TABLE t (id INTEGER PRIMARY KEY, k TEXT COLLATE NOCASE, z INTEGER);
        INSERT INTO t (k, z) VALUES #{values.map_with_index { |value, index| "('#{value}', #{3 - index})" }.join(", ")};
        CREATE INDEX tk ON t (k COLLATE BINARY);
        PRAGMA writable_schema = ON;
        UPDATE sqlite_schema SET sql = 'CREATE INDEX tk ON t (k)' WHERE name = 'tk';
        PRAGMA writable_schema = OFF;
        SQL
      IndexListRules.with_file(directory, "collation", setup) do |damaged|
        ["'a', 'b', 'f'", "'a', 'c'", "'b', 'e'"].each do |list|
          ["", " ORDER BY k", " ORDER BY k DESC", " ORDER BY z", " AND k > 'a' ORDER BY k", " GROUP BY k"].each do |ending|
            sql = "SELECT id, k FROM t WHERE k IN (#{list})#{ending}"
            answer, _ = IndexListRules.run(damaged, sql)
            case answer
            when .in?(list_of_messages) then ended["named error"] += 1
            when String                 then list_of_faults << "#{values} #{sql}: #{answer}"
            else                             ended["answer"] += 1
            end
            next unless in_order
            plain = IndexListRules.run(damaged, IndexListRules.without_search(sql))[0]
            list_of_faults << "#{values} #{sql}: #{answer}, not #{plain}" if answer != plain
            ended["in order"] += 1
          end
        end
      end
    end
    list_of_faults.first(3).should be_empty
    (ended["named error"] + ended["answer"]).should eq(216 * 3 * 6)
    ended["named error"].should be > 0
    ended["in order"].should be > 0
  end

  # 300 rows, ten for each of 26 keys and some more. One letter of one entry becomes 'u'.
  it "ends each search of an index with one changed byte" do
    sound_path = (directory / "sound.db").to_s
    sound = SQLiteQueryOracle::Connection.new(sound_path)
    sound.exec("PRAGMA page_size = 1024; CREATE TABLE t (id INTEGER PRIMARY KEY, k TEXT); WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 300) INSERT INTO t SELECT i, 'key-' || char(97 + i * 7 % 26) FROM c; CREATE INDEX tk ON t (k)").should be_nil
    sound.close
    bytes = File.open(sound_path, &.getb_to_end)
    list_of_places = [] of Int32
    (1...bytes.size // 1024).each do |page|
      next unless bytes[page * 1024].in?(0x0a_u8, 0x02_u8)
      (page * 1024...(page + 1) * 1024 - 4).each { |at| list_of_places << at + 4 if bytes[at, 4] == "key-".to_slice }
    end
    list_of_places.size.should be >= 300
    damaged_path = (directory / "changed.db").to_s
    endings = Hash(String, UInt32).new(0_u32)
    list_of_places.each do |place|
      changed = bytes.dup
      changed[place] = changed[place] == 'u'.ord ? 'b'.ord.to_u8 : 'u'.ord.to_u8
      File.write(damaged_path, changed)
      damaged = IndexListRules.session(damaged_path)
      ["", " ORDER BY k", " ORDER BY k DESC", " GROUP BY k"].each do |ending|
        answer, _ = IndexListRules.run(damaged, "SELECT id FROM t WHERE k IN ('key-l', 'key-j', 'key-e')#{ending}")
        endings[answer.is_a?(String) ? answer : "answer"] += 1
      end
    end
    endings.keys.sort!.should eq(["answer", "database disk image is malformed: an index entry lies before the key that a search asked for"])
  end
end
