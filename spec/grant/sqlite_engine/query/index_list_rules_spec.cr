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

  # The rows of each of *runs* runs of one prepared statement, with *write* after
  # each row.
  def self.rows_of_runs(session : Query::Session, sql : String, runs : UInt32, write : String?) : Array(Array(Array(Value)))
    query = session.prepare(sql)
    Array.new(runs) { rows_of_run(session, query, 100_u32, write) }
  end

  # The first *most* rows of the next run of *query*, with *write* after each row.
  def self.rows_of_run(session : Query::Session, query : Query::PreparedQuery, most : UInt32, write : String? = nil) : Array(Array(Value))
    query.reset
    session.begin_statement_read
    session.add_open_read(query)
    rows = [] of Array(Value)
    while rows.size < most && query.step
      rows << query.row.dup
      if write && (error = SQLiteQueryOracle.engine_query(session, write).error)
        raise error
      end
    end
    rows
  ensure
    if query
      session.forget_open_read(query)
      session.end_statement_read
    end
  end

  # The rows of *sql* when *write* comes after the first one. The write is undone.
  def self.rows_around_write(session : Query::Session, sql : String, write : String) : Array(Array(Value))
    SQLiteQueryOracle.engine_query(session, "BEGIN").error.should be_nil
    query = session.prepare(sql)
    session.begin_statement_read
    session.add_open_read(query)
    rows = [] of Array(Value)
    while query.step
      rows << query.row.dup
      SQLiteQueryOracle.engine_query(session, write).error.should be_nil if rows.size == 1
    end
    rows
  ensure
    if query
      session.forget_open_read(query)
      session.end_statement_read
    end
    SQLiteQueryOracle.engine_query(session, "ROLLBACK").error.should be_nil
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
      {"stops before the entries that are equal to a strict bound", "SELECT id FROM facts WHERE rare IN (1, 2, 5) AND rare < 5", 61},
      {"searches beside an index that is not unique, each column of it named", "SELECT id, v FROM facts WHERE a = 1 AND b = 1 AND code IN ('c1', 'c41')", 10},
      {"searches for the value of a function that always gives the same", "SELECT id FROM facts WHERE rare IN (abs(-7), 9)", 62},
      {"finds the index that INDEXED BY names in other letters", "SELECT id FROM facts INDEXED BY FACTS_AB WHERE a = 1 AND b IN (1, 6)", 152},
    }.each do |(rule, sql, most)|
      it rule do
        plain, plain_read = IndexListRules.run(session, IndexListRules.without_search(sql))
        answer, read = IndexListRules.run(session, sql)
        answer.should eq(plain)
        plain_read.should be > most
        read.should be <= most
      end
    end

    # Neither list tells how many rows its values have. The planner takes the index
    # made last, so the same file always gives the same plan.
    it "takes the newest of two indexes that fit alike" do
      sql = "SELECT id, v FROM two WHERE a IN (1, 2) AND b IN (1, 2)"
      table = "CREATE TABLE two (id INTEGER PRIMARY KEY, a INTEGER, b INTEGER, v INTEGER); WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 20000) INSERT INTO two SELECT i, i % 1000, i % 3, i FROM c"
      rare = "CREATE INDEX two_a ON two (a)"
      common = "CREATE INDEX two_b ON two (b)"
      reads = {"rare" => "#{common}; #{rare}", "common" => "#{rare}; #{common}"}.map do |newest, indexes|
        found = nil
        IndexListRules.with_file(directory, "two_#{newest}", "#{table}; #{indexes}") do |two|
          plain, plain_read = IndexListRules.run(two, IndexListRules.without_search(sql))
          answer, read = IndexListRules.run(two, sql)
          answer.should eq(plain)
          plain_read.should eq(20_000)
          found = read
        end
        found
      end
      # 20 rows for each value of `a`, about 6,667 for each of `b`.
      reads.should eq([82, 20_175])
    end

    it "reads the same with either of two indexes on the same columns" do
      sql = "SELECT id, v FROM two WHERE a IN (1, 2)"
      table = "CREATE TABLE two (id INTEGER PRIMARY KEY, a INTEGER, v INTEGER, w INTEGER); WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 20000) INSERT INTO two SELECT i, i % 1000, i, i FROM c"
      reads = ["CREATE INDEX two_v ON two (a, v); CREATE INDEX two_w ON two (a, w)", "CREATE INDEX two_w ON two (a, w); CREATE INDEX two_v ON two (a, v)"].map do |indexes|
        found = nil
        IndexListRules.with_file(directory, "alike", "#{table}; #{indexes}") do |two|
          plain, _ = IndexListRules.run(two, IndexListRules.without_search(sql))
          answer, read = IndexListRules.run(two, sql)
          answer.should eq(plain)
          found = read
        end
        found
      end
      reads[0].should eq(reads[1])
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

    it "is found as a text in a column of texts" do
      setup = "CREATE TABLE t (id INTEGER PRIMARY KEY, code TEXT); INSERT INTO t (code) VALUES ('5'), ('6'), ('6.5'), (5), ('x'); CREATE INDEX t_code ON t (code)"
      IndexListRules.with_file(directory, "texts", setup) do |texts|
        IndexListRules.run(texts, "SELECT id FROM t WHERE code IN (5, 6.5)")[0].should eq([[1], [3], [4]])
      end
    end

    it "is not read when the statement ends before the search" do
      sql = "SELECT id FROM facts WHERE id > 9000 AND rare IN (#{(1..17).join(", ")}, (SELECT max(n) FROM other))"
      IndexListRules.run(session, sql).should eq({[] of Array(IndexListRules::Value), 0})
    end
  end

  # The filter rejects each row, so nothing else asks for an interrupt. Along an
  # index and merged, a row is read with its entry.
  {
    "the whole table"   => {"facts WHERE v = 'none'", 1},
    "without rowids"    => {"keyless WHERE v = -1", 1},
    "along"             => {"facts INDEXED BY facts_ab WHERE a = 1 AND b IN (1, 6) AND v = 'none'", 2},
    "merged"            => {"facts WHERE rare IN (1, 2) AND v = 'none'", 2},
    "a gathered search" => {"facts WHERE code IN (#{(1..16).join(", ") { |value| "'c#{value}'" }}) AND v = 'none' ORDER BY a", 1},
  }.each do |place, (source, reads_for_a_step)|
    it "asks for an interrupt at each entry and row that is read, #{place}" do
      steps = 0_u32
      session.progress_handler(1) { (steps += 1) > IndexListRules::MOST_STEPS }
      read = SQLiteReadCounter.reads do
        SQLiteQueryOracle.engine_query(session, "SELECT id FROM #{source}").list_of_rows.should be_empty
      end
      session.clear_progress_handler
      (steps * reads_for_a_step).should be >= read
    end
  end

  # 600 rows have a = 1, 75 of them each of b = 1 and b = 6. One entry more shows the end.
  it "ends the range of an index that no list searches at its bound" do
    {"b <= 6" => {150, 151}, "b < 6" => {75, 76}}.each do |range, (rows, reads)|
      answer, read = IndexListRules.run(session, "SELECT count(*) FROM facts INDEXED BY facts_ab WHERE a = 1 AND #{range}")
      {answer, read}.should eq({[[rows]], reads})
    end
  end

  # The write moves the entries of the page where the gathered search stood. Once,
  # after one of the first rows.
  it "starts a gathered search at the root of its index again after a write" do
    setup = "CREATE TABLE t (id INTEGER PRIMARY KEY, k INTEGER, v TEXT); WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 3000) INSERT INTO t SELECT i, i % 40, 'v' || i FROM c; CREATE INDEX tk ON t (k); CREATE TABLE two (n INTEGER PRIMARY KEY); INSERT INTO two VALUES (1), (2)"
    sql = "SELECT n, t.id, v FROM two CROSS JOIN t WHERE t.k IN (#{(1..16).join(", ")}, n + 20)"
    ["INSERT INTO t VALUES (9001, 3, 'new')", "DELETE FROM t WHERE k = 1 AND id > 2000", "UPDATE t SET k = 99 WHERE k < 9 AND id > 1000"].each do |write|
      [1, 60, 300].each do |row|
        answers = {sql, IndexListRules.without_search(sql)}.map do |statement|
          rows = [] of Array(IndexListRules::Value)
          IndexListRules.with_file(directory, "moved", setup) do |moved|
            query = moved.prepare(statement)
            moved.begin_statement_read
            moved.add_open_read(query)
            while query.step
              rows << query.row.dup
              SQLiteQueryOracle.engine_query(moved, write).error.should be_nil if rows.size == row
            end
            moved.forget_open_read(query)
            moved.end_statement_read
          end
          rows
        end
        answers[0].should eq(answers[1])
      end
    end
  end

  it "reads the columns of a row that a write has deleted as NULL" do
    setup = <<-SQL
      CREATE TABLE t (id INTEGER PRIMARY KEY, k INTEGER UNIQUE, v TEXT);
      INSERT INTO t VALUES (1, 1, 'a'), (2, 2, 'b'), (3, 3, 'c');
      CREATE INDEX tv ON t (v);
      CREATE TABLE two (n INTEGER PRIMARY KEY);
      INSERT INTO two VALUES (1), (2);
      SQL
    ["", " ORDER BY t.v"].each do |ending|
      IndexListRules.with_file(directory, "deleted", setup) do |small|
        # The row behind the first one is there, behind the last one is none.
        {1 => "a", 3 => "c"}.each do |row, text|
          query = small.prepare("SELECT t.id, t.v, n FROM t CROSS JOIN two WHERE t.k IN (#{row}, 9)#{ending}")
          IndexListRules.rows_of_run(small, query, 2, "DELETE FROM t WHERE id = #{row}").should eq([[row, text, 1], [nil, nil, 2]])
        end
      end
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
    # The first outer row leaves 176 rows to pay. The second search reads 17 entries
    # and the row of each, 34 reads, so it waits for 136 rows more: 312 entries with
    # their rows, 624 reads. Then it reads 49 itself.
    it "waits for the rows that pay for each entry and each row of whole keys" do
      codes = (1..16).join(", ") { |value| "'c#{value}'" }
      reads = {1, 2}.map do |outer_rows|
        IndexListRules.run(session, "SELECT count(*) FROM other o CROSS JOIN facts f WHERE o.id <= #{outer_rows} AND f.a = 1 AND f.code IN (#{codes})")[1]
      end
      (reads[1] - reads[0]).should eq(624 + 49)
    end

    it "gives the last row of a range after a write at the row before it" do
      query = session.prepare("SELECT id FROM facts WHERE rare IN (1, 2) AND id <= 102")
      IndexListRules.rows_of_run(session, query, 10, "UPDATE other SET n = n WHERE id = 1").should eq([[1], [2], [101], [102]])
    end

    # The searches of the outer rows 1 to 11 use up what may be owed, so those of 10
    # and 11 come after rows with a = 4. The list of 12 has no value, so its rows
    # pay, and the search of 13 goes first, at a place before the one of 11.
    it "forgets where the outer row before ended, in the order of an index" do
      list = {1, 2, 3, 4, 6, 7}.join(", ") { |id| "'c#{id}' || CASE WHEN o.id <> 12 THEN '' END" }
      sql = "SELECT o.id, f.id FROM other o CROSS JOIN facts f WHERE o.id < 15 AND f.a = CASE WHEN o.id BETWEEN 10 AND 12 THEN 4 ELSE 1 END AND f.code IN (#{list})"
      answer = IndexListRules.run(session, sql)[0]
      expected = (1..14).flat_map do |id|
        case id
        when 10, 11 then [[id, 4]]
        when 12     then [] of Array(Int32)
        else             [[id, 1], [id, 6]]
        end
      end
      answer.should eq(expected)
      answer.should eq(IndexListRules.run(session, IndexListRules.without_search(sql))[0])
    end

    # A term of an outer join is tested after the row is read, so the scan reads
    # its rows without a term, and pauses for the search all the same.
    it "searches the inner table of an outer join" do
      sql = "SELECT o.id, f.id, f.v FROM other o LEFT JOIN facts f ON f.rare IN (1, 2) WHERE o.id < 4"
      answer, reads = IndexListRules.run(session, sql)
      plain, plain_reads = IndexListRules.run(session, IndexListRules.without_search(sql))
      answer.should eq(plain)
      answer.size.should eq(180)
      plain_reads.should be >= 9_000
      reads.should be < 1_000
    end

    # 351 matches in a row, then one in 200. The limit allows 37,500 reads. This is
    # the exact count: a scan that read two rows after a write on its last row
    # before a pause, where one is enough, would read 1,468.
    it "reads one more row after a write on the last row before a pause" do
      query = session.prepare("SELECT id FROM patches WHERE k IN (1) AND id >= 16500")
      session.begin_statement_read
      session.add_open_read(query)
      rows = 0
      reads = SQLiteReadCounter.reads do
        while query.step
          rows += 1
          SQLiteQueryOracle.engine_query(session, "UPDATE other SET n = n WHERE id = 1").error.should be_nil
        end
      end
      session.forget_open_read(query)
      session.end_statement_read
      rows.should eq(467)
      reads.should be <= 1_467
    end

    # The first term rejects a row before the list is evaluated. The list of outer
    # row 3 cannot be searched, so the scan goes on alone to the end of its rows.
    it "goes on alone beside a list that raises an error, and raises it at a row that comes to the list" do
      list = "CASE o.id WHEN 3 THEN abs(-9223372036854775807 - 1) ELSE 1 END, 2"
      sql = "SELECT o.id, f.id, f.v FROM other o CROSS JOIN facts f WHERE f.v = 'TEXT' AND f.rare IN (#{list}) AND o.id < 10"
      none, reads = IndexListRules.run(session, sql)
      none.should eq([] of Array(IndexListRules::Value))
      IndexListRules.run(session, IndexListRules.without_search(sql))[0].should eq(none)
      reads.should be >= 3_000
      [sql, IndexListRules.without_search(sql)].each do |statement|
        IndexListRules.run(session, statement.sub("TEXT", "v2900"))[0].should eq("integer overflow")
      end
    end

    it "goes on alone after a write beside a gathered list that raises an error" do
      list = "#{(0..19).join(", ")}, CASE o.id WHEN 3 THEN abs(-9223372036854775807 - 1) END"
      sql = "SELECT o.id, f.id, f.v FROM other o LEFT JOIN facts f ON f.v = 'none' AND f.rare IN (#{list}) WHERE o.id < 10"
      rows = IndexListRules.rows_of_runs(session, sql, 2_u32, "UPDATE other SET n = n WHERE id = 1")
      rows.should eq(Array.new(2) { (1..9).map { |id| [id, nil, nil] } })
    end

    # A comparison with NULL is never true, so the range is empty.
    it "reads no row of a range whose bound is NULL" do
      sql = "SELECT o.id, f.id FROM other o CROSS JOIN facts f WHERE f.rare IN (1, 2) AND f.id > 3 AND f.id < NULL AND o.id < 3"
      answer, reads = IndexListRules.run(session, sql)
      answer.should eq([] of Array(IndexListRules::Value))
      # The two outer rows, and an entry for each of the two values in the first.
      reads.should be <= 4
    end

    # A seek for each of the two keys would read an entry behind the range.
    it "looks for no entry after a write at the last row of a range" do
      query = session.prepare("SELECT id FROM facts WHERE rare IN (1, 2) AND id <= 102")
      session.begin_statement_read
      session.add_open_read(query)
      4.times do
        query.step.should be_true
        SQLiteQueryOracle.engine_query(session, "UPDATE other SET n = n WHERE id = 1").error.should be_nil
      end
      SQLiteReadCounter.reads { query.step.should be_false }.should be <= 1
      session.forget_open_read(query)
      session.end_statement_read
    end

    # The first outer row reads 3,000 rows, which pay for the searches after each
    # write. Each of the ten matches then takes five reads; a turn of the scan before
    # each search would add twelve.
    it "goes on with the search after a write when nothing is owed" do
      setup = "CREATE TABLE t (id INTEGER PRIMARY KEY, k INTEGER); WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 3000) INSERT INTO t SELECT i, 1 + (i % 300 = 0) FROM c; CREATE INDEX tk ON t (k); CREATE TABLE two (n INTEGER PRIMARY KEY); INSERT INTO two VALUES (1), (2)"
      IndexListRules.with_file(directory, "paid", setup) do |paid|
        query = paid.prepare("SELECT n, t.id FROM two CROSS JOIN t WHERE t.k IN (n, -1, -2)")
        paid.begin_statement_read
        paid.add_open_read(query)
        2_990.times { query.step.should be_true }
        reads = 0_u64
        (1..10).each do |match|
          reads += SQLiteReadCounter.reads { query.step.should be_true }
          query.row.should eq([2, match * 300])
          SQLiteQueryOracle.engine_query(paid, "UPDATE two SET n = n WHERE n = 1").error.should be_nil
        end
        paid.forget_open_read(query)
        paid.end_statement_read
        reads.should be <= 10 * 5
      end
    end

    # Every row matches for an odd outer row, none for an even one. The first outer
    # row reads 3,000 rows, a later one 101, which pay for 25 entries. Only a search
    # without a match ends before its rows do.
    it "takes no credit for a whole table where a gathered search reads a range of rowids" do
      list = (0..16).join(", ") { |value| "#{value} + o.id % 2 * 100 - 100" }
      sql = "SELECT count(*) FROM other o CROSS JOIN facts f WHERE f.a IN (#{list}) AND f.id BETWEEN o.id AND CASE o.id WHEN 1 THEN 3000 ELSE o.id + 100 END"
      plain, plain_read = IndexListRules.run(session, IndexListRules.without_search(sql))
      answer, read = IndexListRules.run(session, sql)
      answer.should eq(plain)
      (read * 4).should be <= plain_read * 5 + 192
    end

    it "takes no credit for a whole table where it reads a range of rowids" do
      list = (0..15).join(", ") { |value| "#{value}.5" }
      sql = "SELECT count(*) FROM facts o CROSS JOIN facts f WHERE f.rare IN (#{list}) AND f.id BETWEEN o.id AND CASE WHEN o.id <= 2 THEN 3000 ELSE o.id END"
      plain, plain_read = IndexListRules.run(session, IndexListRules.without_search(sql))
      answer, read = IndexListRules.run(session, sql)
      answer.should eq(plain)
      plain_read.should be > 9_000
      (read * 4).should be <= plain_read * 5 + 192
    end

    # The plan reads one or two entries for each outer row, the search one for each
    # of 16 values. So it has to wait until rows have paid for it.
    it "keeps a search for whole keys cheap where the plan reads one row" do
      list = (1..16).join(", ") { |value| "'t#{value}x'" }
      sql = "SELECT count(*) FROM facts o CROSS JOIN facts f WHERE f.code >= 'c999' AND f.tag IN (#{list})"
      plain, plain_read = IndexListRules.run(session, IndexListRules.without_search(sql))
      answer, read = IndexListRules.run(session, sql)
      answer.should eq(plain)
      plain_read.should be < 10_000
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

  describe "a prepared statement that runs again" do
    # Seven matches for each outer row, one of them at each end of the rowids. The
    # other 3,000 rows keep the scan going while the list is searched.
    lists = {"few values" => "1, 2", "many values" => "1, 2, #{(100..130).join(", ")}"}
    setup = <<-SQL
      CREATE TABLE t (id INTEGER PRIMARY KEY, k INTEGER);
      CREATE INDEX t_k ON t (k);
      WITH RECURSIVE c(i) AS (SELECT 10 UNION ALL SELECT i + 1 FROM c WHERE i < 3000) INSERT INTO t SELECT i, 0 FROM c;
      INSERT INTO t VALUES (#{Int64::MIN}, 1), (-5, 1), (1, 1), (2, 2), (7, 1), (5000, 1), (#{Int64::MAX}, 2);
      CREATE TABLE w (id INTEGER PRIMARY KEY);
      INSERT INTO w VALUES (1), (2), (3);
      CREATE TABLE other (n INTEGER);
      INSERT INTO other VALUES (1);
      SQL
    {"after a write on the last rowid there is" => "UPDATE other SET n = n + 1", "after a plain end" => nil}.each do |ending, write|
      lists.each do |size, list|
        it "starts at the first row again #{ending}, #{size}" do
          IndexListRules.with_file(directory, "again", setup) do |again|
            {"", "DESC"}.each do |direction|
              sql = "SELECT w.id, t.id FROM w CROSS JOIN t WHERE t.k IN (#{list}) ORDER BY w.id, t.id #{direction}"
              plain = IndexListRules.rows_of_runs(again, IndexListRules.without_search(sql), 2_u32, write)
              plain.map(&.size).should eq([21, 21])
              IndexListRules.rows_of_runs(again, sql, 2_u32, write).should eq(plain)
            end
          end
        end
      end
    end

    # The scan stands on the last rowid there is when the search takes its place.
    # An outer join leaves each row to the scan, whether it matches or not.
    it "ends at the last rowid there is, also where a write comes after each row" do
      IndexListRules.with_file(directory, "last", setup + "ALTER TABLE t ADD COLUMN v TEXT;") do |last|
        {"SELECT id, v FROM t WHERE k IN (1, 2)", "SELECT w.id, t.id, t.v FROM w LEFT JOIN t ON t.k IN (1, 2)"}.each do |sql|
          {nil, "UPDATE other SET n = n + 1"}.each do |write|
            plain = IndexListRules.rows_of_runs(last, IndexListRules.without_search(sql), 1_u32, write)
            plain[0].last[-2].should eq(Int64::MAX)
            IndexListRules.rows_of_runs(last, sql, 1_u32, write).should eq(plain)
          end
        end
      end
    end

    # Each search beside each source that it takes the place of, in both
    # directions. `patches` has 16,850 matches in a row, then few.
    {
      "merged, whole table"             => "id, k FROM patches WHERE k IN (1)",
      "merged, rare values"             => "id, v FROM facts WHERE rare IN (1, 2)",
      "merged, a range of rowids"       => "id, v FROM facts WHERE rare IN (1, 2) AND id BETWEEN 90 AND 2500",
      "merged, beside an equality"      => "id, v FROM facts WHERE a = 1 AND b IN (1, 6, 11)",
      "along"                           => "id, v FROM facts INDEXED BY facts_ab WHERE a = 1 AND b IN (1, 6)",
      "along, within a bound"           => "id, v FROM facts WHERE rare IN (1, 2, 5) AND rare > 1",
      "gathered, whole table"           => "id, v FROM facts WHERE rare IN (#{(1..17).join(", ")})",
      "gathered, a range of rowids"     => "id, v FROM facts WHERE rare IN (#{(1..17).join(", ")}) AND id BETWEEN 90 AND 2500",
      "gathered, beside an equality"    => "id, v FROM facts WHERE a = 1 AND rare IN (#{(1..17).join(", ")})",
      "gathered at once"                => "id, v FROM facts WHERE code IN ('c3', 'c4', 'c2000')",
      "gathered in the order of a list" => "id, v FROM facts WHERE a IN (1, 2) AND rare IN (1, 2, 3)",
      "merged, in a joined table"       => "id, n, v FROM (SELECT f.id, o.n, f.v FROM other o CROSS JOIN facts f WHERE f.rare IN (1, 2))",
      "gathered, in a joined table"     => "id, n, v FROM (SELECT f.id, o.n, f.v FROM other o CROSS JOIN facts f WHERE f.late IN (#{(1..17).join(", ")}))",
      "gathered at once, in a join"     => "id, n, v FROM (SELECT f.id, o.n, f.v FROM other o CROSS JOIN facts f WHERE f.code >= 'c999' AND f.tag IN ('t3', 't999', 'x'))",
    }.each do |way, condition|
      it "gives the rows of a new statement with as many reads, #{way}" do
        ["", " ORDER BY id DESC"].each do |order|
          sql = "SELECT #{condition}#{order}"
          fresh = nil
          reads = SQLiteReadCounter.reads { fresh = IndexListRules.rows_of_run(session, session.prepare(sql), 50_000_u32) }
          fresh.should eq(IndexListRules.run(session, IndexListRules.without_search(sql))[0])
          {nil, "UPDATE other SET n = n WHERE id = 1"}.each do |write|
            {1_u32, 2_u32, 25_u32, 300_u32, 700_u32, 50_000_u32}.each do |most|
              next if write && most > 700
              query = session.prepare(sql)
              IndexListRules.rows_of_run(session, query, most, write)
              again = nil
              read = SQLiteReadCounter.reads { again = IndexListRules.rows_of_run(session, query, 50_000_u32) }
              {again == fresh, read}.should eq({true, reads})
            end
          end
        end
      end
    end
  end

  # The inner table gives a second row beside the one that the write changes.
  describe "after a write on the row that a read stands on" do
    setup = <<-SQL
      CREATE TABLE orders (id INTEGER PRIMARY KEY, shop INTEGER, name TEXT, note TEXT, owner TEXT, part INTEGER);
      CREATE INDEX orders_shop ON orders (shop, name);
      CREATE INDEX orders_owner ON orders (owner, part);
      CREATE UNIQUE INDEX orders_name ON orders (name);
      CREATE INDEX orders_note ON orders (note);
      INSERT INTO orders VALUES (2, 1, 'a', 'n2', 'x', 1), (4, 2, 'b', 'n4', 'y', 1), (6, 1, 'c', 'n6', 'x', 1), (8, 3, 'd', 'n8', 'z', 1);
      CREATE TABLE w (n INTEGER PRIMARY KEY);
      INSERT INTO w VALUES (1), (2);
      SQL
    name_changed = "UPDATE orders SET name = 'zz' WHERE id = 2"
    shop_changed = "UPDATE orders SET shop = 9 WHERE id = 2"
    note_changed = "UPDATE orders SET note = 'new' WHERE id = 2"
    deleted = "DELETE FROM orders WHERE id = 2"

    # The entry (1, 'a', 2) is gone from the index after each write but that of `note`.
    # The entry (1, 'zz', 2) lies behind the one of row 6.
    {"in a range"           => "SELECT o.id, o.name, w.n FROM orders o CROSS JOIN w WHERE o.shop IN (1, 2) AND o.shop < 3",
     "in the order of both" => "SELECT o.id, o.name, w.n FROM orders o CROSS JOIN w WHERE o.shop IN (1, 2) ORDER BY o.shop, o.name",
    }.each do |place, sql|
      it "gives NULL where the index that holds every column has lost the entry, #{place}" do
        IndexListRules.with_file(directory, "entry_lost", setup) do |orders|
          others = [[6, "c", 1], [6, "c", 2], [4, "b", 1], [4, "b", 2]]
          {
            name_changed => [[2, "a", 1], [nil, nil, 2], [6, "c", 1], [6, "c", 2], [2, "zz", 1], [2, "zz", 2], [4, "b", 1], [4, "b", 2]],
            shop_changed => [[2, "a", 1], [nil, nil, 2]] + others,
            deleted      => [[2, "a", 1], [nil, nil, 2]] + others,
            note_changed => [[2, "a", 1], [2, "a", 2]] + others,
          }.each do |write, rows|
            IndexListRules.rows_around_write(orders, sql, write).should eq(rows)
            IndexListRules.rows_around_write(orders, IndexListRules.without_search(sql), write).should eq(rows)
          end
        end
      end
    end

    it "gives the row as the table has it where the index lacks a column" do
      IndexListRules.with_file(directory, "row_kept", setup) do |orders|
        sql = "SELECT o.id, o.name, o.note, w.n FROM orders o CROSS JOIN w WHERE o.shop IN (1, 2) AND o.shop < 3"
        {name_changed => [2, "zz", "n2", 2], shop_changed => [2, "a", "n2", 2], note_changed => [2, "a", "new", 2], deleted => [nil, nil, nil, 2]}.each do |write, row|
          rows = IndexListRules.rows_around_write(orders, sql, write)
          rows.first(3).should eq([[2, "a", "n2", 1], row, [6, "c", "n6", 1]])
          IndexListRules.rows_around_write(orders, IndexListRules.without_search(sql), write).should eq(rows)
        end
      end
    end

    # The plan without a search reads the table here, so the entry has no say.
    it "gives the row as the table has it where the scan reads the table" do
      IndexListRules.with_file(directory, "table_read", setup) do |orders|
        {
          "SELECT o.id, o.owner, o.part, w.n FROM orders o CROSS JOIN w WHERE o.owner IN ('x', 'y') AND o.part IN (1, 3)" => {"UPDATE orders SET part = 7 WHERE id = 2", [2, "x", 7, 2]},
          "SELECT o.id, o.name, w.n FROM orders o CROSS JOIN w WHERE o.name IN ('a', 'c') ORDER BY o.note"                => {name_changed, [2, "zz", 2]},
        }.each do |sql, (write, row)|
          rows = IndexListRules.rows_around_write(orders, sql, write)
          rows[1].should eq(row)
          IndexListRules.rows_around_write(orders, IndexListRules.without_search(sql), write).should eq(rows)
          IndexListRules.rows_around_write(orders, sql, deleted)[1].should eq(Array(IndexListRules::Value).new(row.size - 1, nil) << 2_i64)
        end
      end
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
      # Both have the statement prepared again, so the next run starts with new sources.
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

    it "passes over an entry without a row, also where the rows are sorted" do
      file = directory / "gone.db"
      table = SQLiteQueryOracle::Connection.new(file.to_s)
      table.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, k INTEGER, v TEXT); INSERT INTO t VALUES (10, 5, 'c'), (11, 6, 'b'), (12, 7, 'a'), (100, 8, 'd'); CREATE UNIQUE INDEX tk ON t (k); CREATE INDEX tv ON t (v)").should be_nil
      table.close
      bytes = File.open(file, &.getb_to_end)
      # An entry is a header of three bytes, the key and the rowid. 11 becomes 99.
      entry = Bytes[3, 1, 1, 6, 11]
      place = (0..bytes.size - 5).find! { |at| bytes[at, 5] == entry }
      bytes[place + 4] = 99
      File.write(file, bytes)
      {"" => [[10, "c"], [12, "a"]], " ORDER BY v" => [[12, "a"], [10, "c"]]}.each do |ending, rows|
        IndexListRules.run(IndexListRules.session(file.to_s), "SELECT id, v FROM t WHERE k IN (5, 6, 7)#{ending}")[0].should eq(rows)
      end
    end

    it "raises when two entries of a key name the same row" do
      file = directory / "twice.db"
      table = SQLiteQueryOracle::Connection.new(file.to_s)
      table.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, k INTEGER); INSERT INTO t VALUES (10, 5), (11, 5), (12, 5); CREATE INDEX tk ON t (k)").should be_nil
      table.close
      bytes = File.open(file, &.getb_to_end)
      # An entry is a header of three bytes, the key and the rowid.
      entry = Bytes[3, 1, 1, 5, 11]
      place = (0..bytes.size - 5).find! { |at| bytes[at, 5] == entry }
      bytes[place + 4] = 10
      File.write(file, bytes)
      ["", " ORDER BY id DESC"].each do |ending|
        IndexListRules.run(IndexListRules.session(file.to_s), "SELECT id FROM t WHERE k IN (5, 6)#{ending}")[0]
          .should eq("database disk image is malformed: an index entry lies before the rowid that a search asked for")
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
