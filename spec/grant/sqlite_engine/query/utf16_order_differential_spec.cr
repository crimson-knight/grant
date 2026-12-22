require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# Statements whose answer depends on which of two texts comes first, in a
# UTF-16 database, against C SQLite 3.51.0 (#469). C compares BINARY text as
# the file stores it, so UTF-16le, UTF-16be and UTF-8 give three orders.
module UTF16Order
  ENCODINGS = ["UTF-8", "UTF-16le", "UTF-16be"]
  # Keys around U+00FF, where UTF-16le parts from UTF-8, and around the
  # surrogates, where UTF-16be does.
  LIST_OF_KEYS = {
    "U+00FF and U+0100"   => ["A", "Z", "\u{FE}", "\u{FF}", "\u{100}", "\u{101}", "Z\u{100}", "\u{100}Z", "\u{FF}Z"],
    "the surrogate range" => ["A", "\u{D7FF}", "\u{E000}", "\u{FF21}", "\u{FFFD}", "\u{10000}", "\u{1F600}", "\u{1F601}", "\u{10FFFF}"],
  }

  # The queries for one *key*, by what they compare.
  def self.queries(key : String) : Hash(String, Array(String))
    {
      "the range operators" => ["<", "<=", ">", ">="].flat_map do |operator|
        ["SELECT group_concat(id) FROM (SELECT id FROM t WHERE a #{operator} '#{key}' ORDER BY id)",
         "SELECT group_concat(id) FROM (SELECT id FROM t NOT INDEXED WHERE a #{operator} '#{key}' ORDER BY id)",
         "SELECT group_concat(id) FROM (SELECT id FROM t WHERE (g, a) #{operator} (1, '#{key}') ORDER BY id)"]
      end,
      "BETWEEN" => ["SELECT group_concat(id) FROM (SELECT id FROM t WHERE a BETWEEN '#{key}' AND 'Z\u{100}' ORDER BY id)",
                    "SELECT group_concat(id) FROM (SELECT id FROM t WHERE +a NOT BETWEEN 'A' AND '#{key}' ORDER BY id)"],
      "a WITHOUT ROWID key"      => ["SELECT v FROM w WHERE a > '#{key}'", "SELECT v FROM w WHERE a <= '#{key}' ORDER BY a DESC", "SELECT v FROM w WHERE a = '#{key}'"],
      "min and max of arguments" => ["SELECT min('#{key}', 'Z', char(256)), max('#{key}', 'Z', char(65313))"],
      "a comparison in a CASE"   => ["SELECT group_concat(CASE WHEN a < '#{key}' THEN 'l' ELSE 'r' END) FROM (SELECT a FROM t ORDER BY id)"],
      "a partial index"          => ["SELECT count(*) FROM t WHERE a > 'Z' AND b = '#{key}'", "SELECT count(*) FROM t INDEXED BY tp WHERE a > 'Z'"],
      "a join by range"          => ["SELECT group_concat(id) FROM (SELECT t.id FROM w JOIN t ON t.a < w.a WHERE w.a = '#{key}' ORDER BY t.id)"],
    }
  end

  # The queries of the whole table, by what they compare.
  SORTS = {
    "ORDER BY"         => ["SELECT id FROM t ORDER BY a", "SELECT id FROM t ORDER BY a DESC", "SELECT id FROM t ORDER BY b, id", "SELECT id FROM t ORDER BY +a LIMIT 3"],
    "NOCASE and RTRIM" => ["SELECT id FROM t ORDER BY a COLLATE NOCASE", "SELECT id FROM t ORDER BY a COLLATE RTRIM", "SELECT max(a COLLATE NOCASE) FROM t"],
    "min and max"      => ["SELECT min(a), id FROM t", "SELECT max(a), id FROM t", "SELECT min(b), max(b) FROM t", "SELECT g, max(b) FROM t GROUP BY g"],
    "GROUP BY"         => ["SELECT b, count(*) FROM t GROUP BY b", "SELECT a, count(*) FROM t GROUP BY a", "SELECT b, g FROM t GROUP BY b, g"],
    "DISTINCT"         => ["SELECT DISTINCT b FROM t ORDER BY b", "SELECT count(DISTINCT b) FROM t"],
    "compound SELECTs" => ["SELECT a FROM t UNION SELECT b FROM t", "SELECT a FROM t EXCEPT SELECT 'A'", "SELECT a FROM t INTERSECT SELECT b FROM t",
                           "SELECT a FROM t UNION ALL SELECT b FROM t ORDER BY 1"],
    "a recursive CTE"   => ["WITH RECURSIVE r(x, n) AS (SELECT a, 0 FROM t UNION SELECT x, n + 1 FROM r WHERE n < 1 ORDER BY 1) SELECT x, n FROM r"],
    "a TEMP table"      => ["SELECT a FROM k ORDER BY a", "SELECT a FROM k WHERE a > 'Z'", "SELECT count(*) FROM k JOIN t USING (a)", "SELECT max(a) FROM k"],
    "an attached file"  => ["SELECT a FROM x.n ORDER BY a", "SELECT a FROM x.n WHERE a > 'Z'", "SELECT max(a) FROM x.n"],
    "PRAGMA encoding"   => ["PRAGMA encoding", "SELECT encoding FROM pragma_encoding"],
    "the statistics"    => ["ANALYZE", "SELECT tbl, idx, stat FROM sqlite_stat1 ORDER BY tbl, idx"],
    "a trigger's WHEN"  => ["INSERT INTO t VALUES (90, 'Zz', '\u{FF}', 3)", "INSERT INTO t VALUES (91, '\u{100}z', '\u{100}', 3)", "INSERT INTO t VALUES (92, '\u{1F600}z', 'A', 3)", "SELECT * FROM log"],
    "a CHECK"           => ["INSERT INTO q VALUES ('A')", "INSERT INTO q VALUES ('\u{100}')", "INSERT INTO q VALUES ('\u{1F600}')", "INSERT INTO q VALUES ('\u{FF21}')", "SELECT count(*) FROM q"],
    "writes by a range" => ["UPDATE t SET g = 7 WHERE a > 'Z'", "SELECT id, g FROM t ORDER BY id", "DELETE FROM t WHERE a <= '\u{100}'", "SELECT id FROM t ORDER BY id"],
  }

  # Every way one table's text is looked up for each row of another. p has no
  # index, t(a) has one, and w and u are ordered by the text.
  JOINS = {
    "CROSS JOIN"        => ["SELECT p.n, t.id FROM p CROSS JOIN t ON t.a = p.k", "SELECT p.n, w.v FROM p CROSS JOIN w ON w.a = p.k", "SELECT p.n, t.id FROM u CROSS JOIN p ON p.k = u.k CROSS JOIN t ON t.a = u.k"],
    "JOIN"              => ["SELECT p.n, t.id FROM p JOIN t ON t.a = p.k", "SELECT count(*) FROM t JOIN t AS other USING (a)", "SELECT p.n, t.id FROM p JOIN t ON t.a = p.k AND t.g = 1"],
    "LEFT JOIN"         => ["SELECT p.n, t.id FROM p LEFT JOIN t ON t.a = p.k", "SELECT p.n FROM p LEFT JOIN t ON t.a = p.k WHERE t.id IS NULL"],
    "EXISTS"            => ["SELECT n FROM p WHERE EXISTS (SELECT 1 FROM t WHERE t.a = p.k)", "SELECT n FROM p WHERE NOT EXISTS (SELECT 1 FROM w WHERE w.a = p.k)"],
    "a count subquery"  => ["SELECT n, (SELECT count(*) FROM t WHERE t.a = p.k) FROM p", "SELECT n, (SELECT count(*) FROM t WHERE t.a < p.k) FROM p"],
    "IN"                => ["SELECT n FROM p WHERE k IN (SELECT a FROM t)", "SELECT id FROM t WHERE a IN (SELECT k FROM p) ORDER BY id", "SELECT id FROM t WHERE (a, id) IN (SELECT k, n FROM p) ORDER BY id"],
    "a write by a join" => ["UPDATE p SET n = -n WHERE EXISTS (SELECT 1 FROM t WHERE t.a = p.k)", "DELETE FROM t WHERE a IN (SELECT k FROM p WHERE n % 2 = 0)", "SELECT * FROM p", "SELECT id FROM t ORDER BY id"],
  }

  # Every read of an attached file x that holds `joined_tables`, as main does:
  # each must see the rows that are only in x's write-ahead log.
  ATTACHED_READS = {
    "the checks" => ["PRAGMA integrity_check", "PRAGMA x.integrity_check", "PRAGMA x.integrity_check(t)", "PRAGMA quick_check", "PRAGMA x.quick_check",
                     "SELECT * FROM pragma_integrity_check", "SELECT * FROM pragma_integrity_check('u')", "SELECT * FROM pragma_quick_check", "PRAGMA x.foreign_key_check"],
    "searches" => ["SELECT id FROM x.t WHERE a = '\u{100}'", "SELECT id FROM x.t WHERE a > '\u{FF}' ORDER BY id", "SELECT v FROM x.w WHERE a = '\u{1F600}'",
                   "SELECT v FROM x.w WHERE a BETWEEN 'Z' AND '\u{FF21}'", "SELECT rowid FROM x.u WHERE k = '\u{E000}'"],
    "joins" => ["SELECT p.n, t.id FROM x.p CROSS JOIN x.t ON t.a = p.k", "SELECT p.n, t.id FROM main.p CROSS JOIN x.t ON t.a = p.k", "SELECT p.n, t.id FROM x.p CROSS JOIN main.t ON t.a = p.k",
                "SELECT p.n, w.v FROM main.p LEFT JOIN x.w ON w.a = p.k", "SELECT p.n, t.id FROM main.u CROSS JOIN x.p ON p.k = u.k CROSS JOIN x.t ON t.a = u.k"],
    "EXISTS"   => ["SELECT n FROM main.p WHERE EXISTS (SELECT 1 FROM x.t WHERE t.a = p.k)", "SELECT n FROM x.p WHERE NOT EXISTS (SELECT 1 FROM x.w WHERE w.a = p.k)"],
    "IN"       => ["SELECT n FROM main.p WHERE k IN (SELECT a FROM x.t)", "SELECT id FROM x.t WHERE a IN (SELECT k FROM main.p) ORDER BY id", "SELECT id FROM x.t WHERE a IN ('A', '\u{100}') ORDER BY id"],
    "counts"   => ["SELECT count(*) FROM x.t", "SELECT count(*) FROM x.t WHERE a > 'Z'", "SELECT n, (SELECT count(*) FROM x.t WHERE t.a = p.k) FROM main.p", "SELECT count(DISTINCT k) FROM x.p"],
    "ORDER BY" => ["SELECT id FROM x.t ORDER BY a", "SELECT n FROM x.p ORDER BY k DESC", "SELECT min(a), max(a) FROM x.t", "SELECT a FROM x.t UNION SELECT k FROM main.p", "SELECT k, count(*) FROM x.p GROUP BY k"],
    "writes"   => ["CREATE INDEX x.j ON p(k, n)", "CREATE UNIQUE INDEX x.j ON t(a COLLATE NOCASE, id)", "REINDEX x.i", "ANALYZE x", "INSERT INTO x.u VALUES ('\u{17C}')", "INSERT OR IGNORE INTO x.u VALUES ('\u{100}')",
                 "UPDATE x.t SET a = a || 'z' WHERE a > '\u{FF}'", "DELETE FROM x.w WHERE a IN (SELECT k FROM main.p)", "INSERT INTO main.p SELECT a, id FROM x.t"],
  }

  # Runs each of *list_of_statements* as the first one after ATTACH, on a new
  # copy of a WAL file whose rows are still in its log and which no other
  # connection has open, and then looks at what the statement left.
  def self.compare_attached_reads(differences : Array(Difference), encoding : String, list_of_statements : Array(String)) : Nil
    list_of_statements.each do |sql|
      with_both(encoding, joined_tables) do |connection, session, directory|
        writer = SQLiteQueryOracle::Connection.new(File.join(directory, "source.db"))
        begin
          (["PRAGMA encoding = '#{encoding}'", "PRAGMA journal_mode = WAL", "PRAGMA wal_autocheckpoint = 0"] + joined_tables).each { |setup| writer.query(setup).error.should be_nil }
          File.size(File.join(directory, "source.db-wal")).should be > 0
          ["for-c", "for-engine"].each { |name| ["", "-wal"].each { |suffix| FileUtils.cp(File.join(directory, "source.db#{suffix}"), File.join(directory, "#{name}.db#{suffix}")) } }
        ensure
          writer.close
        end
        connection.query("ATTACH '#{File.join(directory, "for-c.db")}' AS x").error.should be_nil
        SQLiteQueryOracle.engine_query(session, "ATTACH '#{File.join(directory, "for-engine.db")}' AS x").error.should be_nil
        [sql, "SELECT * FROM x.t NOT INDEXED", "SELECT a FROM x.t ORDER BY a", "SELECT k FROM x.u ORDER BY k", "SELECT * FROM x.w", "SELECT name, sql FROM x.sqlite_schema", "PRAGMA integrity_check"].each do |statement|
          same(differences, connection, session, statement)
        end
      end
    end
  end

  # The keys of every place in t, and all of them and one stranger in p and u.
  def self.joined_tables : Array(String)
    list_of_keys = LIST_OF_KEYS.values.flatten.uniq!
    values = list_of_keys.map_with_index(1) { |key, number| "(#{number}, '#{key}', #{number % 2})" }
    ["CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, g)", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES #{values.join(", ")}", "CREATE TABLE p(k TEXT, n)",
     "INSERT INTO p SELECT a, id FROM t ORDER BY id", "INSERT INTO p VALUES ('\u{100}\u{100}', 0)", "CREATE TABLE u(k TEXT UNIQUE)", "INSERT INTO u SELECT k FROM p",
     "CREATE TABLE w(a TEXT PRIMARY KEY, v) WITHOUT ROWID", "INSERT INTO w SELECT a, id FROM t"]
  end

  def self.setup(list_of_keys : Array(String)) : Array(String)
    rows = list_of_keys.map_with_index { |key, index| "(#{index + 1}, '#{key}', '#{list_of_keys[index * 5 % 7]}', #{index % 2})" }
    ["CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT UNIQUE, b TEXT, g)", "CREATE INDEX tb ON t(b, a)", "CREATE INDEX tp ON t(b) WHERE a > 'Z'",
     "INSERT INTO t VALUES #{rows.join(", ")}", "CREATE TABLE w(a TEXT PRIMARY KEY, v) WITHOUT ROWID", "INSERT INTO w SELECT a, id FROM t",
     "CREATE TABLE log(id)", "CREATE TRIGGER r AFTER INSERT ON t WHEN new.a > 'Zz' BEGIN INSERT INTO log VALUES (new.id); END",
     "CREATE TABLE q(a TEXT CHECK (a > 'Z'))"]
  end

  # A database of *encoding* that C built from *list_of_statements*, on C and
  # on the engine, each on its own copy.
  def self.with_both(encoding : String, list_of_statements : Array(String),
                     & : SQLiteQueryOracle::Connection, Grant::SQLiteEngine::Query::Session, String ->) : Nil
    directory = File.join(Dir.tempdir, "grant-utf16-#{Random::Secure.hex(6)}")
    FileUtils.mkdir_p(directory)
    path = File.join(directory, "c.db")
    connection = SQLiteQueryOracle::Connection.new(path)
    (["PRAGMA encoding = '#{encoding}'"] + list_of_statements).each do |sql|
      error = connection.query(sql).error
      raise "C refused #{sql}: #{error}" if error
    end
    FileUtils.cp(path, File.join(directory, "engine.db"))
    session = SQLiteWriteOracle::Pair.open_session(File.join(directory, "engine.db"))
    yield connection, session, directory
  ensure
    session.try &.database.close
    connection.try &.close
    FileUtils.rm_rf(directory) if directory
  end

  # What a statement gave: its error and its rows, as text.
  alias Answer = {String?, String}
  # A statement whose answers differ: C's answer, then the engine's.
  alias Difference = {String, Answer, Answer}

  # Runs *sql* on both and adds it to *differences* when the answers differ.
  def self.same(differences : Array(Difference), connection : SQLiteQueryOracle::Connection, session : Grant::SQLiteEngine::Query::Session, sql : String) : Nil
    expected = connection.query(sql)
    actual = SQLiteQueryOracle.engine_query(session, sql)
    return if actual.error == expected.error && actual.list_of_rows == expected.list_of_rows
    differences << {sql, {expected.error, expected.list_of_rows.inspect}, {actual.error, actual.list_of_rows.inspect}}
  end

  # Registers an example that collects differences and expects none, or a
  # pending one without C.
  def self.example(description : String, &block : Array(Difference) ->) : Nil
    if SQLiteEngineReferenceLibrary.linked?
      it description do
        differences = [] of Difference
        block.call(differences)
        differences.should be_empty
      end
    else
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
    end
  end

  ALPHABET = ["A", "Z", "\u{E9}", "\u{141}", "\u{17C}", "\u{3A9}", "\u{44F}", "\u{4E2D}", "\u{E000}", "\u{FF21}", "\u{FFFD}", "\u{1F600}", "\u{10000}", "z", "0"]

  # The tables of random file *seed*.
  def self.random_tables(random : Random) : Array(String)
    ["CREATE TABLE p(k TEXT PRIMARY KEY, n)", "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT UNIQUE, f TEXT REFERENCES p(k) ON DELETE #{["CASCADE", "SET NULL", "NO ACTION"].sample(random)})",
     "CREATE INDEX tf ON t(f, a)", "CREATE TABLE w(k TEXT, v TEXT, PRIMARY KEY(k, v)) WITHOUT ROWID"]
  end

  def self.random_statement(random : Random) : String
    word = -> { Array.new(random.rand(1..2)) { ALPHABET.sample(random) }.join }
    a, b = word.call, word.call
    conflict = ["", "", " OR REPLACE", " OR IGNORE"].sample(random)
    [
      "INSERT#{conflict} INTO p VALUES ('#{a}', #{random.rand(1..9)})", "INSERT#{conflict} INTO t(a, f) SELECT '#{a}', k FROM p NOT INDEXED WHERE rowid = #{random.rand(1..30)}",
      "INSERT#{conflict} INTO t(a, f) VALUES ('#{a}', '#{b}')", "INSERT#{conflict} INTO w VALUES ('#{a}', '#{b}')",
      "DELETE FROM p WHERE k = '#{a}'", "DELETE FROM p WHERE rowid = #{random.rand(1..40)}", "DELETE FROM t WHERE a = '#{a}'",
      "UPDATE#{conflict} t SET a = '#{a}' WHERE id = #{random.rand(1..30)}", "UPDATE#{conflict} t SET a = '#{a}' WHERE a = '#{b}'",
      "UPDATE#{conflict} w SET k = '#{a}' WHERE k = '#{b}'", "UPDATE#{conflict} w SET v = '#{a}' WHERE v > '#{b}'",
      "DELETE FROM w WHERE k < '#{a}' AND v = '#{b}'", "DELETE FROM t WHERE a BETWEEN '#{a}' AND '#{b}'",
    ].sample(random)
  end

  # Two hundred random statements on one file: each gives the same error, and
  # the tables end with the same rows and in sound files.
  def self.compare_random_file(differences : Array(Difference), seed : Int32) : Nil
    random = Random.new(seed)
    with_both(seed.even? ? "UTF-16le" : "UTF-16be", random_tables(random)) do |connection, session, directory|
      statements = ["PRAGMA foreign_keys = ON"] + Array.new(200) { random_statement(random) }
      statements.each { |sql| same(differences, connection, session, sql) }
      ["SELECT * FROM p NOT INDEXED", "SELECT * FROM t NOT INDEXED", "SELECT * FROM w", "SELECT a FROM t ORDER BY a DESC", "SELECT p.n, t.id FROM p JOIN t ON t.f = p.k ORDER BY 1, 2", "SELECT id FROM t WHERE EXISTS (SELECT 1 FROM w WHERE w.k = t.a) ORDER BY id", "PRAGMA integrity_check"].each { |sql| same(differences, connection, session, sql) }
      reader = SQLiteQueryOracle::Connection.new(File.join(directory, "engine.db"))
      begin
        reader.query("PRAGMA integrity_check").list_of_rows.should eq([["ok"]])
        reader.query("PRAGMA foreign_key_check").list_of_rows.should be_empty
      ensure
        reader.close
      end
    end
  end
end

describe "The order of text in a UTF-16 database, against C SQLite 3.51.0 (#469)" do
  UTF16Order::ENCODINGS.each do |encoding|
    UTF16Order::LIST_OF_KEYS.each do |place, list_of_keys|
      describe "#{encoding}, keys around #{place}" do
        UTF16Order.queries("A").each_key do |kind|
          UTF16Order.example("orders #{kind}") do |differences|
            UTF16Order.with_both(encoding, UTF16Order.setup(list_of_keys)) do |connection, session, _|
              list_of_keys.each { |key| UTF16Order.queries(key)[kind].each { |sql| UTF16Order.same(differences, connection, session, sql) } }
            end
          end
        end
        UTF16Order::SORTS.each do |kind, list_of_queries|
          UTF16Order.example("orders #{kind}") do |differences|
            UTF16Order.with_both(encoding, UTF16Order.setup(list_of_keys)) do |connection, session, directory|
              {connection, session}.each_with_index do |side, index|
                run = ->(sql : String) { side.is_a?(SQLiteQueryOracle::Connection) ? side.query(sql).error : SQLiteQueryOracle.engine_query(side, sql).error }
                ["CREATE TEMP TABLE k(a TEXT UNIQUE)", "INSERT INTO k SELECT a FROM t", "ATTACH '#{File.join(directory, "new#{index}.db")}' AS x",
                 "CREATE TABLE x.n(a TEXT UNIQUE)", "INSERT INTO x.n SELECT a FROM t"].each { |sql| run.call(sql).should be_nil }
              end
              list_of_queries.each { |sql| UTF16Order.same(differences, connection, session, sql) }
            end
          end
        end
      end
    end
  end

  describe "joins and subqueries by a text key" do
    UTF16Order::ENCODINGS.each_cartesian(UTF16Order::JOINS.to_a) do |encoding, (kind, list_of_queries)|
      UTF16Order.example("#{kind} in #{encoding}") do |differences|
        UTF16Order.with_both(encoding, UTF16Order.joined_tables) do |connection, session, _|
          list_of_queries.each { |sql| UTF16Order.same(differences, connection, session, sql) }
        end
      end
    end
  end

  describe "an attached WAL file with its rows in the log" do
    UTF16Order::ENCODINGS.each_cartesian(UTF16Order::ATTACHED_READS.to_a) do |encoding, (kind, list_of_statements)|
      UTF16Order.example("gives C's answer to #{kind} in #{encoding}") { |differences| UTF16Order.compare_attached_reads(differences, encoding, list_of_statements) }
    end
  end

  describe "ATTACH" do
    UTF16Order::ENCODINGS.each_cartesian(UTF16Order::ENCODINGS) do |main, other|
      UTF16Order.example("of a #{other} file to a #{main} one") do |differences|
        UTF16Order.with_both(other, ["CREATE TABLE n(a)", "INSERT INTO n VALUES ('x')"]) do |_, _, directory|
          UTF16Order.with_both(main, ["CREATE TABLE t(a)"]) do |connection, session, _|
            ["ATTACH '#{File.join(directory, "engine.db")}' AS x", "SELECT * FROM x.n", "SELECT count(*) FROM t"].each { |sql| UTF16Order.same(differences, connection, session, sql) }
          end
        end
      end
    end
    UTF16Order.example("of a UTF-16 file to a main file without a page") do |differences|
      UTF16Order.with_both("UTF-16le", ["CREATE TABLE n(a)"]) do |_, _, directory|
        connection = SQLiteQueryOracle::Connection.new(File.join(directory, "empty.db"))
        session = SQLiteWriteOracle::Pair.open_session(File.join(directory, "empty.db"))
        UTF16Order.same(differences, connection, session, "ATTACH '#{File.join(directory, "engine.db")}' AS x")
        session.database.close
        connection.close
      end
    end
  end

  describe "random files" do
    count = ENV["GRANT_UTF16_FILES"]?.try(&.to_i) || 40
    (0...count).each_slice(20) do |seeds|
      UTF16Order.example("#{seeds.first} to #{seeds.last} end with C's rows") { |differences| seeds.each { |seed| UTF16Order.compare_random_file(differences, seed) } }
    end
  end
end

describe Grant::SQLiteEngine::Collation do
  binary = Grant::SQLiteEngine::Collation::Binary
  utf16_le = Grant::SQLiteEngine::TextEncoding::UTF16LE
  utf16_be = Grant::SQLiteEngine::TextEncoding::UTF16BE

  describe "#ordered_in" do
    it "gives BINARY its order in the encoding" do
      binary.ordered_in(utf16_le).should eq(Grant::SQLiteEngine::Collation::BinaryUTF16LE)
      binary.ordered_in(utf16_be).should eq(Grant::SQLiteEngine::Collation::BinaryUTF16BE)
    end

    context "at the boundary: UTF-8, where BINARY stays as it is" do
      it "returns BINARY" do
        binary.ordered_in(Grant::SQLiteEngine::TextEncoding::UTF8).should eq(binary)
      end
    end

    context "just past the boundary: NOCASE and RTRIM, which compare UTF-8 in every database" do
      it "returns them unchanged, not a UTF-16 order" do
        [Grant::SQLiteEngine::Collation::NoCase, Grant::SQLiteEngine::Collation::RTrim].each do |collation|
          (collation.ordered_in(utf16_le) != collation).should be_false
        end
      end
    end
  end

  describe ".compare_utf16" do
    order = ->(left : String, right : String, low : Bool) { Grant::SQLiteEngine::Collation.compare_utf16(left, right, low_byte_first: low) }

    it "orders as the UTF-16 bytes do, for every pair of a list" do
      texts = UTF16Order::LIST_OF_KEYS.values.flatten + ["", "A\u{1F600}", "A\u{1F600}B"]
      {true => utf16_le, false => utf16_be}.each do |low, encoding|
        texts.each_cartesian(texts) do |left, right|
          bytes = {left, right}.map { |text| Grant::SQLiteEngine::RecordEncoder.text_bytes(text, encoding) }
          {left, right, order.call(left, right, low)}.should eq({left, right, Grant::SQLiteEngine::Collation.compare_binary(bytes[0], bytes[1])})
        end
      end
    end

    context "at the boundary: equal texts, and one that is the start of the other" do
      it "gives 0, and puts the shorter first" do
        order.call("\u{1F600}", "\u{1F600}", true).should eq(0)
        order.call("A", "A\u{1}", true).should eq(-1)
        order.call("", "", false).should eq(0)
      end
    end

    context "just past the boundary: the first character pair the two byte orders part on" do
      it "puts U+0100 before U+00FF only with the low byte first" do
        order.call("\u{100}", "\u{FF}", true).should eq(-1)
        (order.call("\u{100}", "\u{FF}", false) < 0).should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::IndexOrder do
  describe ".of" do
    binary = Grant::SQLiteEngine::Collation::Binary
    utf16_be = Grant::SQLiteEngine::TextEncoding::UTF16BE
    column = ->(collation : Grant::SQLiteEngine::Collation) { [Grant::SQLiteEngine::KeyColumn.new(collation, true)] }

    it "orders the key columns, and those after them, in the encoding" do
      order = Grant::SQLiteEngine::Query::IndexOrder.of(column.call(binary), utf16_be)
      order.should eq(Grant::SQLiteEngine::Query::IndexOrder.new([Grant::SQLiteEngine::Collation::BinaryUTF16BE], [true], Grant::SQLiteEngine::Collation::BinaryUTF16BE))
    end

    context "at the boundary: an index without a key column, and a UTF-8 file" do
      it "keeps the order of the columns after the key, and BINARY" do
        Grant::SQLiteEngine::Query::IndexOrder.of([] of Grant::SQLiteEngine::KeyColumn, utf16_be).tail.should eq(Grant::SQLiteEngine::Collation::BinaryUTF16BE)
        Grant::SQLiteEngine::Query::IndexOrder.of(column.call(binary), Grant::SQLiteEngine::TextEncoding::UTF8).collations.should eq([binary])
      end
    end

    context "just past the boundary: a NOCASE key in a UTF-16 file" do
      it "keeps NOCASE, not a UTF-16 order" do
        order = Grant::SQLiteEngine::Query::IndexOrder.of(column.call(Grant::SQLiteEngine::Collation::NoCase), utf16_be)
        (order.collations != [Grant::SQLiteEngine::Collation::NoCase]).should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PragmaPlan do
  describe ".encoding_name" do
    names = Grant::SQLiteEngine::TextEncoding.values.map { |encoding| Grant::SQLiteEngine::Query::PragmaPlan.encoding_name(encoding) }

    it "gives C's name for UTF-8" do
      names.first.should eq("UTF-8")
    end

    context "at the boundary: every encoding a file can have" do
      it "gives C's three names" do
        names.should eq(["UTF-8", "UTF-16le", "UTF-16be"])
      end
    end

    context "just past the boundary: the name without a byte order, which only the setter takes" do
      it "is never given" do
        names.includes?("UTF-16").should be_false
      end
    end
  end
end
