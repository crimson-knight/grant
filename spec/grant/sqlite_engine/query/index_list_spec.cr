require "spec"
require "file_utils"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/query_oracle"
require "../../../support/sqlite_engine/read_counter"

# An IN list searches an index for each of its values. Every statement runs on
# C SQLite as well: the same rows, and in the same order where one is asked for.
module IndexListFixture
  # Stops a search that never ends, so its example fails.
  MOST_READS = 1_000_000

  ROWS  = 2_000
  SETUP = <<-SQL
    CREATE TABLE amounts (id INTEGER PRIMARY KEY, code TEXT, shop INTEGER, name TEXT COLLATE NOCASE, n NUMERIC, note TEXT);
    CREATE UNIQUE INDEX amounts_code ON amounts (code);
    CREATE INDEX amounts_shop ON amounts (shop, name DESC);
    CREATE INDEX amounts_number ON amounts (n) WHERE note IS NOT NULL;
    CREATE INDEX amounts_binary ON amounts (name COLLATE BINARY);
    CREATE INDEX amounts_note ON amounts (note, name DESC, id) WHERE shop > 100;
    CREATE TABLE keyed (code TEXT PRIMARY KEY, n INTEGER);
    CREATE TABLE drawn (id INTEGER PRIMARY KEY, code TEXT UNIQUE, half INTEGER, back INTEGER AS (5000 - id) VIRTUAL);
    CREATE INDEX drawn_back ON drawn (back);
    CREATE INDEX drawn_half ON drawn (half);
    WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < #{ROWS})
    INSERT INTO amounts SELECT i, CASE WHEN i % 97 = 0 THEN NULL ELSE i || '.00' END, i % 400, 'name' || (i % 7), CASE i % 3 WHEN 0 THEN i ELSE i || 'x' END,
    CASE WHEN i % 5 = 0 THEN NULL ELSE 'kept' END FROM c ORDER BY i * 7919 % 2003;
    INSERT INTO keyed SELECT code, id FROM amounts WHERE code IS NOT NULL;
    INSERT INTO drawn (id, code, half) SELECT id, id || '.00', id % 2 FROM amounts;
    SQL

  alias Value = Grant::SQLiteEngine::Value

  # The answer to *sql*, and the entries of indexes and rows of tables read for it.
  def self.counted(session : Grant::SQLiteEngine::Query::Session, sql : String, parameters : Array(Value) = [] of Value) : {SQLiteQueryOracle::Outcome, UInt64}
    steps = 0_u32
    session.progress_handler(1) { (steps += 1) > MOST_READS }
    before = SQLiteReadCounter.count
    answer = SQLiteQueryOracle.engine_query(session, sql, parameters)
    {answer, SQLiteReadCounter.count - before}
  ensure
    session.clear_progress_handler
  end

  # Each statement with its values, and the most rows and index entries it may
  # read; nil where the whole table is read.
  QUERIES = [
    {"SELECT id FROM amounts WHERE code = ?", ["10.00"] of Value, 2},
    {"SELECT id FROM amounts WHERE code = '10.00'", [] of Value, 2},
    {"SELECT id FROM amounts WHERE code = '10.00' UNION ALL SELECT id FROM amounts WHERE code = '11.00'", [] of Value, 4},
    {"SELECT id FROM amounts WHERE code IN (?)", ["10.00"] of Value, 2},
    {"SELECT id FROM amounts WHERE code IN ('10.00')", [] of Value, 2},
    {"SELECT id FROM amounts WHERE code = ? OR code = '777' OR code = '777.0'", ["10.00"] of Value, nil},
    {"SELECT id FROM amounts WHERE code IN ('7.00', '3.00') AND shop > 0", [] of Value, 8},
    {"SELECT code FROM amounts WHERE code IN ('7.00', '30.00', '11.00')", [] of Value, 6},
    {"SELECT id FROM amounts WHERE n IN (9, 3, 303) AND note IS NOT NULL AND shop > 100", [] of Value, 106},
    {"SELECT id FROM amounts WHERE code IN ('412.00', '101.00', '111.00') AND note = 'kept' AND shop > 100", [] of Value, 12},
    {"SELECT id FROM amounts WHERE code IN ('412.00', '1.00', '111.00') AND shop > 100 AND note = 'kept' ORDER BY name", [] of Value, 12},
    {"SELECT id FROM amounts WHERE shop = 3 AND name IN ('name3', 'name1', 'name5')", [] of Value, 4},
    {"SELECT id, note FROM amounts WHERE shop = 3 AND name IN ('name3', 'name1', 'name5') ORDER BY name DESC, id", [] of Value, 6},
    {"SELECT id FROM amounts WHERE code IN (?, '10', '10.0')", ["10.00"] of Value, 4},
    {"SELECT id FROM amounts WHERE code IN (?, ?, ?)", ["10.00", "10.00", nil] of Value, 2},
    {"SELECT id FROM amounts WHERE code IN (?, 11, 12.5)", ["12.00"] of Value, 4},
    {"SELECT id FROM amounts WHERE code IN (NULL)", [] of Value, 0},
    {"SELECT id FROM amounts WHERE code IN (?, '3.00', '1.00') ORDER BY code DESC LIMIT 1", ["2.00"] of Value, 1},
    {"SELECT id FROM amounts WHERE code IN ('9.00', '1.00', '5.00') ORDER BY id DESC", [] of Value, 6},
    {"SELECT id FROM amounts WHERE code IN ('9.00', '1.00') AND (typeof(code) <> 'integer' OR code IN ('9'))", [] of Value, 4},
    {"SELECT id FROM amounts WHERE code IN ('9.00', '1.00') OR id = 4", [] of Value, nil},
    {"SELECT id FROM amounts WHERE NOT code IN ('9.00', '1.00')", [] of Value, nil},
    {"SELECT id FROM amounts WHERE code NOT IN ('9.00', '1.00')", [] of Value, nil},
    {"SELECT id FROM amounts WHERE shop = ? AND name IN ('NAME1', 'name3')", [3_i64] of Value, 2},
    {"SELECT id FROM amounts WHERE shop IN (3, '4', 5.0) AND name = 'NAME1'", [] of Value, 5},
    {"SELECT id FROM amounts WHERE shop IN (3, 4) AND name IN ('name1', 'name2') ORDER BY id", [] of Value, 5},
    {"SELECT id FROM amounts WHERE shop = 3 AND code IN ('3.00', '403', '403.00')", [] of Value, 8},
    {"SELECT id FROM amounts WHERE n IN (3, '6', 9.0) AND note IS NOT NULL", [] of Value, 7},
    {"SELECT id FROM amounts WHERE n IN (3, '6', 9.0)", [] of Value, nil},
    {"SELECT id FROM amounts NOT INDEXED WHERE code IN ('9.00', '1.00')", [] of Value, nil},
    {"SELECT id FROM amounts INDEXED BY amounts_shop WHERE shop IN (1, 2) AND code IN ('1.00')", [] of Value, 63},
    {"SELECT n FROM keyed WHERE code IN (?, '10', '10.0')", ["10.00"] of Value, 5},
    {"SELECT a.id, k.n FROM keyed k JOIN amounts a ON a.code IN (k.code, k.n) WHERE k.code = '7.00'", [] of Value, 6},
    {"SELECT id FROM amounts WHERE code IN ('1.00', '2.00') AND id > 1", [] of Value, 4},
    # The order of the index that the range reads, equal ones by rowid: 10, 3, 5.
    {"SELECT id FROM drawn WHERE code IN ('10.00', '5.00', '3.00') AND half < 5", [] of Value, 12},
    # The range reads backward by a column that no row holds.
    {"SELECT id FROM drawn WHERE code IN ('1.00', '3.00', '2.00') AND back > 5", [] of Value, nil},
    {"SELECT id, (SELECT k.n FROM keyed k WHERE k.code IN (amounts.code, 'x')) FROM amounts WHERE id IN (3, 4)", [] of Value, 17},
  ]
end

# Every kind of statement in which a list can meet an index, on groups large
# enough to tell a search from a scan: 6,000 rows, 1,500 for each shop, half of
# them 'open', 60 of them 'void'.
module IndexListKinds
  ROWS  = 6_000
  SETUP = <<-SQL
    CREATE TABLE orders (id INTEGER PRIMARY KEY, status TEXT, shop INTEGER, name TEXT COLLATE NOCASE, code TEXT, owner TEXT, n NUMERIC, note TEXT);
    CREATE INDEX orders_status ON orders (status);
    CREATE INDEX orders_shop ON orders (shop, name);
    CREATE UNIQUE INDEX orders_code ON orders (code);
    CREATE INDEX orders_owner ON orders (owner, note);
    CREATE INDEX orders_number ON orders (n) WHERE note IS NOT NULL;
    CREATE INDEX orders_back ON orders (name DESC);
    WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < #{ROWS})
    INSERT INTO orders SELECT i, CASE WHEN i % 100 = 0 THEN 'void' WHEN i % 10 < 5 THEN 'open' ELSE 'closed' END,
      CASE WHEN i % 4 = 0 THEN NULL ELSE i % 4 END, 'name' || (i % 1000), 'c' || i, 'owner' || (i % 200), i % 3000,
      CASE WHEN i % 5 = 0 THEN NULL ELSE 'note' || (i % 7) END FROM c;
    CREATE TABLE pairs (id INTEGER PRIMARY KEY, a INTEGER, b INTEGER);
    CREATE UNIQUE INDEX pairs_both ON pairs (a, b);
    INSERT INTO pairs SELECT id, id % 3, id FROM orders WHERE id <= 60;
    INSERT INTO pairs VALUES (101, NULL, 4), (102, NULL, 4), (103, NULL, 9);
    CREATE TABLE twins (id INTEGER PRIMARY KEY, a INTEGER, b INTEGER, c INTEGER, d INTEGER);
    CREATE INDEX twins_both ON twins (a, b);
    CREATE UNIQUE INDEX twins_null ON twins (c, b);
    CREATE INDEX twins_d ON twins (d);
    INSERT INTO twins (id, a, b, d) SELECT id, id, CASE WHEN id % 1000 = 0 THEN id ELSE 0 END, id FROM orders;
    CREATE TABLE tiny (id INTEGER PRIMARY KEY, code TEXT);
    CREATE INDEX tiny_code ON tiny (code);
    INSERT INTO tiny VALUES (1, 'v1'), (2, 'v2'), (3, 'x'), (4, 'y'), (5, NULL);
    CREATE TABLE keyed (code TEXT PRIMARY KEY, n INTEGER) WITHOUT ROWID;
    INSERT INTO keyed SELECT code, id FROM orders WHERE id <= 300;
    CREATE TABLE drawn (id INTEGER PRIMARY KEY, code TEXT UNIQUE, back INTEGER AS (9000 - id) VIRTUAL);
    CREATE INDEX drawn_back ON drawn (back);
    INSERT INTO drawn (id, code) SELECT id, code FROM orders WHERE id <= 300;
    CREATE TABLE long (id INTEGER PRIMARY KEY, code INTEGER);
    CREATE INDEX long_code ON long (code);
    WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 20000) INSERT INTO long SELECT i, i FROM c;
    SQL

  # The most that a statement reads beside *plain* reads of the plan without a
  # search: a quarter more, and the first search for up to 16 keys.
  def self.most_reads(plain : UInt64) : UInt64
    plain + plain // 4 + 48
  end

  # Statements that read much more when each search goes on or starts unpaid.
  # `many` has as many rows as the example says, `tiny` five.
  COSTLY = [
    "SELECT count(*) FROM many m WHERE EXISTS (SELECT 1 FROM many o WHERE o.id >= m.id AND o.kind IN (#{(1..16).join(", ")}))",
    "SELECT count(*) FROM many m WHERE EXISTS (SELECT 1 FROM many o WHERE o.kind IN (#{(1..15).join(", ")}, m.kind))",
    "SELECT count(*) FROM many m JOIN tiny t ON t.code IN ('v1', 'v2', #{(1..14).join(", ")})",
    "SELECT count(*) FROM many m, many o WHERE o.id BETWEEN m.id AND m.id + 1 AND o.kind IN (#{(1..16).join(", ")})",
    "SELECT count(*) FROM many m WHERE (SELECT o.id FROM many o WHERE o.code IN (#{(1..16).join(", ")}, m.id) ORDER BY o.kind LIMIT 1) > 0 AND m.id <= 60",
    "SELECT id FROM many WHERE part IN (1, 2) ORDER BY kind",
    "SELECT id FROM many WHERE part IN (1, 2) ORDER BY id LIMIT 1",
    "SELECT id FROM many WHERE part IN (1, 2, 3, 4, 5, 6, 7)",
    "SELECT count(*) FROM many WHERE kind IN (1, 2, 3)",
    "SELECT id FROM many WHERE code IN (#{(1..16).join(", ")}) ORDER BY kind LIMIT 1",
    # Short ranges that nearly each row matches, for 160 outer rows, and a page.
    "SELECT sum(o.part) FROM many m CROSS JOIN many o WHERE m.id <= 160 AND o.kind IN (#{(1..15).join(", ")}) AND o.id BETWEEN m.id * 300 AND m.id * 300 + 9",
    "SELECT sum(o.part) FROM many m CROSS JOIN many o WHERE m.id <= 160 AND o.kind IN (#{(1..15).join(", ")}) AND o.id BETWEEN m.id * 300 AND m.id * 300 + 49",
    "SELECT sum(o.part) FROM many m CROSS JOIN many o WHERE m.id <= 160 AND o.kind IN (#{(1..15).join(", ")}) AND o.id BETWEEN m.id * 300 AND m.id * 300 + 99",
    "SELECT sum(o.part) FROM many m CROSS JOIN many o WHERE m.id <= 160 AND o.kind IN (#{(1..15).join(", ")}) AND o.id BETWEEN m.id * 300 AND m.id * 300 + 249",
    "SELECT sum(o.part) FROM many m CROSS JOIN many o WHERE m.id <= 160 AND o.kind IN (#{(1..15).join(", ")}) AND o.id BETWEEN m.id * 300 AND m.id * 300 + 999",
    "SELECT (SELECT sum(o.part) FROM many o WHERE o.kind IN (#{(1..15).join(", ")}) AND o.id BETWEEN m.id * 300 AND m.id * 300 + 99) FROM many m WHERE m.id <= 160",
    "SELECT * FROM many WHERE kind IN (#{(1..15).join(", ")}) ORDER BY id DESC LIMIT 100",
  ]

  # *count* texts of which the table holds the first ones.
  def self.list(prefix : String, count : Int32) : String
    Array.new(count) { |key| "'#{prefix}#{key + 1}'" }.join(", ")
  end

  # *sql* with `OR 0` after each list. That changes no answer, but such a term is
  # not searched for.
  def self.without_search(sql : String) : String
    String.build do |plain|
      start = 0
      while list = sql.index(" IN (", start)
        depth = 0
        finish = (list + 4...sql.size).find! do |index|
          depth += 1 if sql[index] == '('
          depth -= 1 if sql[index] == ')'
          depth == 0
        end
        operand = sql[start...list].match!(/[\w.]+(?: COLLATE \w+)?(?: NOT)?$/).begin + start
        plain << sql[start...operand] << '(' << sql[operand..finish] << " OR 0)"
        start = finish + 1
      end
      plain << sql[start..]
    end
  end

  # What meets the list, the statement, and the most rows and index entries it
  # reads. The first word names the way: *merged* reads one place of the index
  # for each value side by side, in rowid order; *along* follows the index that
  # the statement reads anyway and leaps from value to value; *gathered* collects
  # the matches and sorts them, while the plan without a list goes on; *plain* is
  # that plan alone.
  KINDS = [
    {"merged: a list alone", "SELECT id, note FROM orders WHERE status IN ('void', 'gone')", 121},
    {"merged: a list whose columns the index holds", "SELECT status, id FROM orders WHERE status IN ('void', 'gone')", 61},
    {"merged: a repeated value and NULL", "SELECT id, note FROM orders WHERE status IN ('void', NULL, 'void')", 120},
    {"merged: only NULL", "SELECT id FROM orders WHERE status IN (NULL)", 0},
    {"merged: the first row", "SELECT * FROM orders WHERE status IN ('open', 'closed') LIMIT 1", 3},
    {"merged: the first row by id", "SELECT * FROM orders WHERE status IN ('open', 'closed') ORDER BY id LIMIT 1", 3},
    {"merged: the last row by id", "SELECT * FROM orders WHERE status IN ('open', 'closed') ORDER BY id DESC LIMIT 1", 3},
    {"merged: EXISTS", "SELECT EXISTS (SELECT 1 FROM orders WHERE status IN ('open', 'closed'))", 2},
    {"merged: a page", "SELECT * FROM orders WHERE status IN ('open', 'closed') ORDER BY id LIMIT 20 OFFSET 40", 121},
    {"merged: beside a range of ids", "SELECT id, note FROM orders WHERE status IN ('void', 'gone') AND id > 3000 AND id <= 3500", 14},
    {"merged: beside a range of ids, backward", "SELECT id, note FROM orders WHERE status IN ('void', 'gone') AND id > 3000 AND id <= 3500 ORDER BY id DESC", 14},
    {"merged: a batch", "SELECT * FROM orders WHERE status IN ('open', 'closed') AND id > 3000 ORDER BY id LIMIT 1000", 4_243},
    {"merged: a list with most rows, counted", "SELECT count(*) FROM orders WHERE status IN ('open', 'closed')", 6_009},
    {"merged: a list with most rows, summed", "SELECT sum(n) FROM orders WHERE status IN ('open', 'closed')", 6_266},
    {"merged: DISTINCT", "SELECT DISTINCT shop FROM orders WHERE status IN ('void', 'gone')", 121},
    {"merged: bare columns", "SELECT max(n), note, id FROM orders WHERE status IN ('void', 'gone')", 121},
    {"merged: ORDER BY with ties and no index", "SELECT id FROM orders WHERE status IN ('void', 'gone') ORDER BY note LIMIT 9", 121},
    {"merged: a correlated EXISTS", "SELECT t.id FROM tiny t WHERE EXISTS (SELECT 1 FROM orders o WHERE o.status IN ('void', 'gone') AND o.id = t.id * 100)", 10},
    {"merged: two lists on one index", "SELECT id, note FROM orders WHERE shop IN (1, 2) AND name IN ('NAME1', 'name5')", 28},
    {"merged: a list before an equality", "SELECT id, note FROM orders WHERE shop IN (1, '2', 3.0) AND name = 'name1'", 15},
    {"merged: values of other types", "SELECT id FROM orders WHERE n IN (7, '8', 9.0, x'39') AND note IS NOT NULL", 13},
    {"merged: a descending index", "SELECT id, note FROM orders WHERE name IN ('name3', 'NAME7')", 26},
    {"merged: a join by the outer row", "SELECT t.id, o.id FROM tiny t JOIN orders o ON o.code IN ('c' || t.id, t.code)", 25},
    {"merged: a LEFT JOIN", "SELECT t.id, o.id FROM tiny t LEFT JOIN orders o ON o.code IN ('c' || t.id, 'gone') AND o.id > 2", 34},
    {"merged: a subquery without the outer row as a value", "SELECT id FROM orders WHERE code IN ((SELECT max(code) FROM tiny), 'c4')", 7},
    {"along: beside an equality", "SELECT id, note FROM orders WHERE shop = 3 AND name IN ('name3', 'name7')", 26},
    {"along: beside IS NULL", "SELECT id, note FROM orders WHERE shop IS NULL AND name IN ('name4', 'name8')", 26},
    {"along: beside IS NULL on a unique index", "SELECT id FROM pairs WHERE a IS NULL AND b IN (4, 9)", 4},
    {"along: in the order of the index", "SELECT name, id, note FROM orders WHERE shop = 3 AND name IN ('name3', 'name7') ORDER BY name DESC", 26},
    {"along: a long list beside an equality", "SELECT id, note FROM orders WHERE shop = 3 AND name IN (#{list("name", 1_000)})", 3_000},
    {"along: beside an equality and a range on the list's column", "SELECT id, note FROM orders WHERE shop = 3 AND name IN ('name3', 'name7', 'name11') AND name > 'name2' AND name < 'name5'", 13},
    {"along: a list and a range on one column", "SELECT id, code FROM orders WHERE code IN ('c10', 'c500', 'c90') AND code > 'c4'", 4},
    {"along: a full read in the order of the index", "SELECT id, name FROM orders WHERE name IN ('name3', 'name7') ORDER BY name LIMIT 3", 3},
    {"along: a join by an equality and a list", "SELECT t.id, o.id FROM tiny t JOIN orders o ON o.shop = t.id AND o.name IN ('name1', 'name2', 'name3')", 32},
    {"gathered: the first column of a longer index", "SELECT id, code FROM orders WHERE owner IN ('owner3', 'owner7')", 451},
    {"gathered: the same, one row", "SELECT id, code FROM orders WHERE owner IN ('owner3', 'owner7') LIMIT 1", 3},
    {"gathered: a list of a hundred keys", "SELECT id FROM orders WHERE code IN (#{list("c", 100)})", 1_052},
    {"gathered: whole keys beside an equality", "SELECT id FROM orders WHERE shop = 3 AND code IN ('c3', 'c4', 'c7')", 12},
    {"gathered: IS NULL on a unique index with many such rows", "SELECT id, a FROM twins WHERE d = 7 AND c IS NULL AND b IN (0)", 3},
    {"gathered: whole keys in the order of another index", "SELECT id FROM orders WHERE code IN ('c13', 'c9', 'c1009') ORDER BY name LIMIT 2", 11},
    {"gathered: GROUP BY by another index", "SELECT shop, group_concat(id) FROM orders WHERE code IN ('c13', 'c9', 'c1009', 'c4') GROUP BY shop", 16},
    # 1,080 matches among 4,500 entries: too many to be worth the reads for their places.
    {"gathered: many matches beside a range that its index answers alone", "SELECT id FROM orders WHERE shop > 0 AND name IN (#{list("name", 180)})", 5_077},
    {"gathered: ORDER BY with ties by another index", "SELECT id FROM orders WHERE code IN ('c13', 'c9', 'c1009', 'c4') ORDER BY shop DESC LIMIT 2", 14},
    {"gathered: common values in the order of another index", "SELECT id FROM orders WHERE status IN ('open', 'closed') ORDER BY name LIMIT 1", 14},
    {"gathered: a join of a long list with a short table", "SELECT o.id, t.id FROM orders o JOIN tiny t ON t.code IN (#{list("v", 4_096)}) WHERE o.id <= 20", 121},
    {"plain: a list of more than 4,096 values", "SELECT id FROM orders WHERE code IN (#{list("c", 4_097)}) AND id < 9", nil},
    {"plain: OR", "SELECT id FROM orders WHERE code IN ('c1', 'c2') OR id = 4", nil},
    {"plain: NOT IN", "SELECT count(*) FROM orders WHERE code NOT IN ('c1', 'c2')", nil},
    {"plain: a value from the row itself", "SELECT id FROM twins WHERE a IN (b, 1)", nil},
    {"plain: only a value from the row itself", "SELECT id FROM twins WHERE a IN (b)", nil},
    {"plain: a value from the row itself, read again for each outer row", "SELECT t.id, (SELECT count(*) FROM twins WHERE a IN (b, 1) AND id <> t.id) FROM tiny t", nil},
    {"plain: only a value from the row itself, read again for each outer row", "SELECT t.id, (SELECT count(*) FROM twins WHERE a IN (b) AND id <> t.id) FROM tiny t", nil},
    {"plain: another collation than the index", "SELECT id FROM orders WHERE code COLLATE NOCASE IN ('C1', 'c2')", nil},
    {"plain: a partial index that the statement does not imply", "SELECT id FROM orders WHERE n IN (7, 8)", nil},
    {"plain: NOT INDEXED", "SELECT id FROM orders NOT INDEXED WHERE code IN ('c1', 'c2')", nil},
    {"plain: WITHOUT ROWID", "SELECT n FROM keyed WHERE code IN ('c1', 'c2')", nil},
    {"plain: an empty list", "SELECT id FROM orders WHERE code IN ()", nil},
    {"plain: the order of an index on a VIRTUAL column", "SELECT id FROM drawn WHERE code IN ('c1', 'c3', 'c2') AND back > 5", nil},
    {"plain: a value that raises an error on a table without rows", "SELECT id FROM drawn WHERE id < 0 AND code IN (abs(-9223372036854775807 - 1), 1)", nil},
    {"rowid: ids", "SELECT id FROM orders WHERE id IN (5, 3, 3, NULL) AND status IN ('open')", 2},
    {"INDEXED BY: the index that is named, not a better one", "SELECT id FROM orders INDEXED BY orders_owner WHERE owner IN ('owner3') AND code IN ('c3')", nil},
  ]
end

describe "an IN list on an indexed column of Grant's SQLite engine" do
  directory = Path[Dir.tempdir] / "grant-index-list-#{Process.pid}"
  Dir.mkdir_p(directory)
  Spec.after_suite { FileUtils.rm_rf(directory) }
  path = (directory / "fixture.db").to_s
  oracle = SQLiteQueryOracle::Connection.new(path)
  if message = oracle.exec(IndexListFixture::SETUP)
    raise "fixture setup failed: #{message}"
  end
  session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.open(path, read_write: true))

  IndexListFixture::QUERIES.each do |(sql, parameters, most)|
    it "answers #{sql} as C SQLite does#{", reading at most #{most} rows and entries" if most}" do
      actual, read = IndexListFixture.counted(session, sql, parameters)
      SQLiteQueryOracle.difference(oracle.query(sql, parameters), actual, sql.includes?("ORDER BY")).should be_nil
      read.should be <= most if most
    end
  end

  it "gives the rows in the order of the same statement without the index search" do
    # `OR 0` changes no answer, but such a term is not searched for.
    list_of_differences = IndexListFixture::QUERIES.compact_map do |(sql, parameters, _)|
      plain = sql.gsub(/[\w.]+ (?:NOT )?IN \([^()]*\)/) { |list| "(#{list} OR 0)" }
      searched = SQLiteQueryOracle.engine_query(session, sql, parameters)
      read = SQLiteQueryOracle.engine_query(session, plain, parameters)
      {sql, searched.error, read.error, searched.list_of_rows, read.list_of_rows} if searched.error || read.error || searched.list_of_rows != read.list_of_rows
    end
    list_of_differences.should be_empty
  end

  it "answers each list beside each other condition and order as C and as a scan do" do
    lists = {"code IN ('7.00', '3.00', '403.00', '7.00')", "code IN ('9', '9.0', '9.00')", "shop IN (3, '7', NULL)", "name IN ('NAME1', 'name3')",
             "name COLLATE BINARY IN ('name3', 'NAME1')", "n IN (3, 303, '9')", "note IN ('kept')", "+code IN ('3.00')"}
    others = {"1", "code = '3.00'", "code > '3'", "shop = 3", "shop < 9", "shop > 100", "note IS NOT NULL", "note = 'kept' AND shop > 100",
              "name = 'name3'", "name IN ('name1', 'name3')", "shop IN (3, 7)", "code IS NULL", "id > 100", "id = 403"}
    orders = {"", " ORDER BY id DESC", " ORDER BY name DESC, id", " ORDER BY code, id LIMIT 2", " ORDER BY shop DESC, id LIMIT 3 OFFSET 1"}
    walked = 0
    list_of_differences = [] of {String, String}
    Indexable.each_cartesian({lists.to_a, others.to_a, orders.to_a}) do |(list, other, order)|
      walked += 1
      sql = "SELECT id, code FROM amounts WHERE #{list} AND #{other}#{order}"
      searched = SQLiteQueryOracle.engine_query(session, sql)
      # The list on `note` also implies the condition of a partial index.
      implied = list.starts_with?("note") ? " AND note IS NOT NULL" : ""
      scanned = SQLiteQueryOracle.engine_query(session, "SELECT id, code FROM amounts WHERE (#{list} OR 0)#{implied} AND #{other}#{order}")
      list_of_differences << {sql, "a scan"} if searched.error || searched.list_of_rows != scanned.list_of_rows
      list_of_differences << {sql, "C SQLite"} if SQLiteQueryOracle.difference(oracle.query(sql), searched, !order.empty?)
    end
    list_of_differences.should be_empty
    walked.should eq(560)
  end

  # The second write breaks the unique index and FAIL keeps the first, so the row
  # that holds 'same' is the first that was written.
  {"code = 'same'", "code = 'same', name = 'moved'", "code = 'same', shop = 9"}.each do |assignments|
    it "writes the rows of UPDATE ... SET #{assignments} in the order of a scan" do
      {"code IN ('412.00', '101.00', '111.00')", "code IN ('412.00', '101.00', '111.00') AND note = 'kept' AND shop > 100",
       "name IN ('name3', 'name5', 'name4') AND shop = 3", "shop IN (103, 102) AND note IS NOT NULL"}.each do |condition|
        plain = condition.sub(/\w+ IN \([^()]*\)/) { |list| "(#{list} OR 0)" }
        first_written = {condition, plain}.map do |where|
          SQLiteQueryOracle.engine_query(session, "BEGIN").error.should be_nil
          SQLiteQueryOracle.engine_query(session, "UPDATE OR FAIL amounts SET #{assignments} WHERE #{where}").error.should eq("UNIQUE constraint failed: amounts.code")
          ids = SQLiteQueryOracle.engine_query(session, "SELECT id FROM amounts WHERE code = 'same'").list_of_rows
          SQLiteQueryOracle.engine_query(session, "ROLLBACK").error.should be_nil
          ids
        end
        first_written[0].size.should eq(1)
        first_written[0].should eq(first_written[1])
      end
    end
  end

  it "finds the rows again after a write that moves its index entries" do
    # collar: none, a local block that reads the values of one statement.
    read = ->(sql : String) { SQLiteQueryOracle.engine_query(session, sql).tap(&.error.should(be_nil)).list_of_rows.flatten }
    read.call("BEGIN")
    read.call("UPDATE amounts SET code = code || '0' WHERE code IN ('1.00', '2.00', '3.00')")
    read.call("SELECT id FROM amounts WHERE code IN ('1.000', '2.000', '3.00')").should eq([1_i64, 2_i64])
    read.call("DELETE FROM amounts WHERE code IN ('1.000', '2.000')")
    read.call("SELECT count(*) FROM amounts").should eq([1_998_i64])
    read.call("ROLLBACK")
  end
end

describe "each kind of statement with a list, on Grant's SQLite engine" do
  directory = Path[Dir.tempdir] / "grant-index-list-kinds-#{Process.pid}"
  Dir.mkdir_p(directory)
  Spec.after_suite { FileUtils.rm_rf(directory) }
  path = (directory / "kinds.db").to_s
  oracle = SQLiteQueryOracle::Connection.new(path)
  if message = oracle.exec(IndexListKinds::SETUP)
    raise "fixture setup failed: #{message}"
  end
  session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.open(path, read_write: true))
  # collar: none, a local block that counts what one statement reads.
  counted = ->(sql : String) { IndexListFixture.counted(session, sql) }

  IndexListKinds::KINDS.each do |(kind, sql, most)|
    it "gives the rows and the order of the plan without a search, #{kind}" do
      plain = IndexListKinds.without_search(sql)
      searched, read = counted.call(sql)
      expected, plain_read = counted.call(plain)
      searched.error.should be_nil
      searched.list_of_rows.should eq(expected.list_of_rows)
      # C chooses its own order, and so its own rows under LIMIT.
      unless sql.matches?(/LIMIT|group_concat|807/)
        SQLiteQueryOracle.difference(oracle.query(sql), searched, false).should be_nil
      end
      read.should be <= most if most
      read.should be <= IndexListKinds.most_reads(plain_read)
    end
  end

  # One statement of each way, stopped after some rows for a write that takes
  # away, moves or adds rows on both sides of its place.
  it "goes on after a write between two rows as the plan without a search does" do
    selects = {"SELECT id, note FROM orders WHERE status IN ('void', 'gone') AND id < 900",
               "SELECT id, note FROM orders WHERE status IN ('open', 'closed') AND id < 900 ORDER BY id DESC",
               "SELECT id, note FROM orders WHERE shop = 3 AND name IN ('name3', 'name7', 'name11')",
               "SELECT id, note FROM orders WHERE owner IN ('owner3', 'owner7') AND id < 3000",
               "SELECT id, note FROM orders WHERE owner IN ('owner3', 'owner7')",
               "SELECT id, note FROM orders WHERE code IN ('c3', 'c803', 'c7', 'c807', 'c603', 'c607')",
               "SELECT id, note FROM orders WHERE code IN ('c3', 'c803', 'c7', 'c807', 'c603', 'c607') ORDER BY name",
               # The search comes after 72 rows. Here the 72nd is a match, so the write comes right before it.
               "SELECT id, note FROM orders WHERE code IN (#{IndexListKinds.list("none", 14)}, 'c72', 'c100', 'c200')",
               "SELECT id, note FROM orders WHERE code IN (#{IndexListKinds.list("none", 14)}, 'c108', 'c5108', 'c200') ORDER BY name"}
    writes = {"DELETE FROM orders WHERE id IN (72, 108, 5108)", "DELETE FROM orders WHERE id <= 72 OR name <= 'name108'",
              "DELETE FROM orders WHERE id > 100 AND id < 700 AND id % 4 = 3", "DELETE FROM orders WHERE id IN (3, 7, 200, 807)",
              "UPDATE orders SET note = 'new', name = 'name5' WHERE id > 500 AND id < 700", "UPDATE orders SET status = 'gone', owner = 'owner3' WHERE id IN (50, 650, 660)",
              "INSERT INTO orders (id, status, shop, name, code, owner) SELECT id + 10000, 'open', shop, name, 'd' || id, owner FROM orders WHERE id < 50",
              "INSERT INTO orders (id, status, shop, name, code, owner) VALUES (-5, 'void', 3, 'name7', 'e', 'owner7')", "ROLLBACK", "DROP INDEX orders_number"}
    # collar: none, a local block that reads one statement around a write.
    read_around = ->(sql : String, write : String, before : UInt32) do
      SQLiteQueryOracle.engine_query(session, "BEGIN").error.should be_nil
      SQLiteQueryOracle.engine_query(session, "DELETE FROM pairs WHERE id = 60").error.should be_nil
      query = session.prepare(sql)
      session.begin_statement_read
      session.add_open_read(query)
      list_of_rows = [] of String
      begin
        before.times { list_of_rows << query.row.join(",") if query.step }
        SQLiteQueryOracle.engine_query(session, write).error.should be_nil
        while query.step
          list_of_rows << query.row.join(",")
        end
      rescue error : Grant::SQLiteEngine::SQLError
        list_of_rows << error.message.to_s
      end
      session.forget_open_read(query)
      session.end_statement_read
      SQLiteQueryOracle.engine_query(session, "ROLLBACK") unless write == "ROLLBACK"
      list_of_rows
    end
    list_of_differences = [] of {String, String, UInt32}
    selects.to_a.cartesian_product(writes.to_a).each do |(sql, write)|
      {0_u32, 1_u32, 2_u32, 3_u32, 6_u32, 200_u32}.each do |before|
        searched = read_around.call(sql, write, before)
        plain = read_around.call(IndexListKinds.without_search(sql), write, before)
        list_of_differences << {sql, write, before} unless searched == plain
      end
    end
    list_of_differences.should be_empty
  end

  # The rows of the plan pay for a search, so after a few writes one is allowed at
  # once. The second list has keys without a row, which cost less than was paid.
  {"UPDATE orders SET note = 'new' WHERE id = 6000", "DELETE FROM orders WHERE id = "}.each do |write|
    it "goes on after a write after each row as the plan without a search does, #{write}" do
      {"SELECT id FROM orders WHERE code IN ('c3', 'c1003', 'c7', 'c1007', 'c2007', 'c3007') ORDER BY name",
       "SELECT id FROM orders WHERE code IN ('c3', 'c7', 'c1007', 'c2007', #{IndexListKinds.list("none", 5)}) ORDER BY name",
       "SELECT id FROM orders WHERE code IN ('c3', 'c7', 'c1007', 'c2007', #{IndexListKinds.list("none", 5)}) ORDER BY name DESC",
       "SELECT id FROM orders WHERE owner > 'owner' AND code IN ('c3', 'c203', 'c7', 'c207', 'c407', 'c607')",
       "SELECT id FROM orders WHERE code IN ('c3', 'c4', 'c400', 'c401', 'c402', 'c900', 'none') ORDER BY id DESC",
       "SELECT id FROM orders WHERE status IN ('open', 'closed')"}.each do |sql|
        list_of_answers = {sql, IndexListKinds.without_search(sql)}.map do |statement|
          SQLiteQueryOracle.engine_query(session, "BEGIN").error.should be_nil
          query = session.prepare(statement)
          session.begin_statement_read
          session.add_open_read(query)
          list_of_ids = [] of Grant::SQLiteEngine::Value
          while list_of_ids.size < 700 && query.step
            list_of_ids << query.row[0]
            of_the_row = query.row[0] if write.ends_with?("= ")
            SQLiteQueryOracle.engine_query(session, "#{write}#{of_the_row}").error.should be_nil
          end
          session.forget_open_read(query)
          session.end_statement_read
          SQLiteQueryOracle.engine_query(session, "ROLLBACK").error.should be_nil
          list_of_ids
        end
        list_of_answers[0].should eq(list_of_answers[1])
        list_of_answers[0].size.should be >= 4
      end
    end
  end

  it "computes a value that changes from call to call for each row" do
    sql = "SELECT count(*) FROM orders WHERE status IN (CASE abs(random()) % 2 WHEN 0 THEN 'open' ELSE 'closed' END)"
    # Half of 5,940 rows, with a spread of 39. One value for all rows gives 1,500.
    (2_600_i64..3_340_i64).should contain(counted.call(sql)[0].list_of_rows[0][0].should(be_a(Int64)))
    # A search for one value would read 60 entries or none.
    counted.call("SELECT id FROM orders WHERE status IN (CASE abs(random()) % 2 WHEN 0 THEN 'void' ELSE 'gone' END)")[1].should be >= IndexListKinds::ROWS
  end

  it "searches for the values bound now when a prepared statement runs again" do
    query = session.prepare("SELECT id FROM orders WHERE code IN (?, ?) ORDER BY id")
    list_of_answers = { {"c3", "c7"}, {"c9", "c5"}, {"c9", "none"} }.map do |values|
      query.reset
      values.each_with_index { |value, index| query.bind(index + 1, value) }
      list_of_ids = [] of Grant::SQLiteEngine::Value
      while query.step
        list_of_ids << query.row[0]
      end
      list_of_ids
    end
    list_of_answers.should eq({[3_i64, 7_i64], [5_i64, 9_i64], [9_i64]})
  end

  it "reads as little when a prepared statement runs again" do
    {"SELECT id FROM orders WHERE code IN ('c3', 'c7')", "SELECT id FROM orders WHERE code IN ('c3', 'c7') ORDER BY name"}.each do |sql|
      query = session.prepare(sql)
      list_of_reads = Array.new(3) do
        query.reset
        SQLiteReadCounter.reads do
          while query.step
          end
        end
      end
      list_of_reads.should eq(Array.new(3, list_of_reads[0]))
      list_of_reads[0].should be <= 12
    end
  end

  it "ends once, also when it is asked for another row" do
    list = IndexListKinds.list("none", 17)
    # The first turn of the search comes after 76 rows: 60 to 90 are around it.
    (60..90).each do |rows|
      query = session.prepare("SELECT id FROM orders WHERE id <= #{rows} AND (note, 1) IS NOT (1, 1) AND code IN (#{list}, 'c2')")
      list_of_ids = [] of Grant::SQLiteEngine::Value
      while query.step
        list_of_ids << query.row[0]
      end
      list_of_ids.should eq([2_i64])
      query.step.should be_false
    end
    # A sorter reads to the end before it gives a row, with many matches and with one.
    {"status IN (#{list}, 'open')", "code IN (#{list}, 'c2')"}.each do |condition|
      (60..90).each do |rows|
        sql = "SELECT id FROM orders WHERE id <= #{rows} AND (note, 1) IS NOT (1, 1) AND #{condition} ORDER BY note, id LIMIT 200"
        counted.call(sql)[0].list_of_rows.should eq(counted.call(IndexListKinds.without_search(sql))[0].list_of_rows)
      end
    end
  end

  # Each write finds its rows by a list, and reads the table that it changes.
  {"INSERT INTO orders (id, status, code) SELECT id + 10000, status, 'd' || id FROM orders WHERE status IN ('void', 'gone')",
   "INSERT INTO orders (id, status, code) SELECT id - 10000, 'open', 'd' || id FROM orders WHERE owner IN ('owner3', 'owner7')",
   "REPLACE INTO orders (id, status, code) SELECT id + 4, 'void', 'c' || (id + 8) FROM orders WHERE code IN ('c4', 'c8', 'c12')",
   "UPDATE orders SET shop = 3, name = 'name9' WHERE shop IN (1, 2) AND name IN ('name1', 'name2', 'name5')",
   "UPDATE orders SET status = 'open' WHERE status IN ('void', 'gone') AND id > 700",
   "UPDATE orders SET note = t.id FROM tiny t WHERE orders.code IN ('c' || t.id, t.code)",
   "DELETE FROM orders WHERE owner IN ('owner3', 'owner7')",
   "DELETE FROM orders WHERE id IN (SELECT id FROM orders o WHERE o.code IN ('c9', orders.code)) AND status IN ('void')",
  }.each do |write|
    it "leaves the table that the plan without a search leaves after #{write}" do
      list_of_tables = {write, IndexListKinds.without_search(write)}.map do |sql|
        SQLiteQueryOracle.engine_query(session, "BEGIN").error.should be_nil
        SQLiteQueryOracle.engine_query(session, sql).error.should be_nil
        rows = SQLiteQueryOracle.engine_query(session, "SELECT * FROM orders ORDER BY id").list_of_rows
        SQLiteQueryOracle.engine_query(session, "PRAGMA integrity_check").list_of_rows.should eq([["ok"]])
        SQLiteQueryOracle.engine_query(session, "ROLLBACK").error.should be_nil
        rows
      end
      list_of_tables[0].should eq(list_of_tables[1])
      list_of_tables[0].size.should_not eq(0)
    end
  end

  {120_u32, 50_000_u32}.each do |rows|
    it "reads a quarter more than the plan without a search at most, in a table of #{rows} rows" do
      SQLiteQueryOracle.engine_query(session, "BEGIN").error.should be_nil
      ["CREATE TABLE many (id INTEGER PRIMARY KEY, kind INTEGER, part INTEGER, code INTEGER)",
       "CREATE INDEX many_kind ON many (kind)", "CREATE INDEX many_part ON many (part, code)", "CREATE UNIQUE INDEX many_code ON many (code)",
       "WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < #{rows}) INSERT INTO many SELECT i, i % 16 + 1, i % 8, i FROM c",
      ].each { |sql| SQLiteQueryOracle.engine_query(session, sql).error.should be_nil }
      list_of_faults = IndexListKinds::COSTLY.compact_map do |sql|
        searched, read = counted.call(sql)
        plain, plain_read = counted.call(IndexListKinds.without_search(sql))
        {sql, plain_read, read} if searched.error || searched.list_of_rows != plain.list_of_rows || read > IndexListKinds.most_reads(plain_read)
      end
      SQLiteQueryOracle.engine_query(session, "ROLLBACK").error.should be_nil
      list_of_faults.should be_empty
    end
  end

  # On both sides of each limit, with values that no row holds. The index that
  # INDEXED BY names has 30 entries for its key, so its search takes 31 steps,
  # which 124 rows pay for. Its turns come after 8, 24, 40, 60, 90 and 135 rows.
  # 29 of its rows lie past the 135th: 135 + 31 + 29 reads.
  { {"a list of 16 whole keys goes first", "orders WHERE shop = 3 AND code IN (#{IndexListKinds.list("none", 16)})", 0, 4},
   {"a list of 17 waits for 72 rows", "orders WHERE shop = 3 AND code IN (#{IndexListKinds.list("none", 17)})", 144, 148},
   {"16 keys are read side by side", "orders WHERE status IN (#{IndexListKinds.list("none", 16)})", 0, 16},
   {"17 keys are gathered", "orders WHERE status IN (#{IndexListKinds.list("none", 17)})", 72, 76},
   {"4,096 keys are searched", "long WHERE code IN (#{(1..4_096).join(", ") { |key| -key }})", 16_388, 16_392},
   {"INDEXED BY searches the index that it names, not a quicker one", "orders INDEXED BY orders_owner WHERE owner IN ('owner3') AND code IN ('none')", 195, 195},
   {"NOT INDEXED reads the table", "orders NOT INDEXED WHERE code IN ('none')", 6_000, 6_001},
   {"4,097 keys are not", "long WHERE code IN (#{(1..4_097).join(", ") { |key| -key }})", 20_000, 20_002},
  }.each do |limit, from, least, most|
    it "keeps the limit that #{limit}" do
      answer, read = counted.call("SELECT id FROM #{from}")
      {answer.error, answer.list_of_rows.size}.should eq({nil, 0})
      (least..most).should contain(read)
    end
  end
end

# What a statement with a list can meet, each axis declared once. The examples
# cross them, for a fault sits where two of them meet: a row of the outer table
# that changes and a write, or a value of the list on a strict bound.
module IndexListAxes
  SETUP = <<-SQL
    CREATE TABLE items (id INTEGER PRIMARY KEY, status TEXT, shop INTEGER, kind INTEGER, code TEXT, owner TEXT, name TEXT, note TEXT);
    CREATE INDEX items_status ON items (status);
    CREATE INDEX items_kind ON items (shop, kind);
    CREATE UNIQUE INDEX items_code ON items (code);
    CREATE INDEX items_owner ON items (owner, note);
    WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 1200)
    INSERT INTO items SELECT i * 2, CASE WHEN i % 10 = 0 THEN 'void' WHEN i % 10 < 5 THEN 'open' ELSE 'closed' END, i % 3 + 1, i % 20,
      'c' || i, 'owner' || (i % 100), 'name' || i, 'note' || (i % 7) FROM c;
    CREATE TABLE ranges (id INTEGER PRIMARY KEY, low INTEGER, high INTEGER);
    INSERT INTO ranges VALUES (1, 1, 600), (2, 801, 860), (3, 1001, 2200), (4, 50, 40);
    CREATE TABLE pair (id INTEGER PRIMARY KEY);
    INSERT INTO pair VALUES (1), (2);
    CREATE TABLE heavy (id INTEGER PRIMARY KEY, a INTEGER, b INTEGER, c INTEGER, pad TEXT);
    CREATE INDEX heavy_b ON heavy (b);
    CREATE INDEX heavy_ab ON heavy (a, b);
    CREATE INDEX heavy_c ON heavy (c DESC);
    WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 700)
    INSERT INTO heavy SELECT i, 1, CASE WHEN i % 100 < 10 THEN i % 100 WHEN i % 2 = 0 THEN 3 ELSE 5 END, 0, 'pad' FROM c;
    UPDATE heavy SET c = b;
    CREATE TABLE stops (id INTEGER PRIMARY KEY, at INTEGER);
    WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 80)
    INSERT INTO stops SELECT i, CASE WHEN i % 4 = 1 THEN 256 ELSE 1 END FROM c;
    CREATE TABLE few (id INTEGER PRIMARY KEY, kind INTEGER, area INTEGER);
    CREATE INDEX few_kind ON few (kind);
    CREATE INDEX few_area ON few (area);
    CREATE INDEX few_both ON few (kind, area);
    INSERT INTO few SELECT id / 2, (id / 2) % 16, 1 FROM items WHERE id <= 500;
    CREATE TABLE spaced (id INTEGER PRIMARY KEY, fourth INTEGER, rarer INTEGER);
    CREATE INDEX spaced_fourth ON spaced (fourth);
    CREATE INDEX spaced_rarer ON spaced (rarer);
    WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 6500)
    INSERT INTO spaced SELECT i, i % 4 = 0, i % 65 % 4 = 0 AND i % 65 > 0 FROM c;
    SQL

  # Each search with its condition for one row `r` of `ranges`. The first range
  # of *merged* ends inside a stretch that the scan reads where the entries are
  # enough, the second while the search gives the rows, and the third goes from
  # the search to the scan and back. *gathered in turns* ends its first two ranges
  # in the search, after rows of the plain plan; *gathered at once* reads its few
  # whole keys before the plain plan. *along* has no scan to change to.
  SEARCHES = {
    "merged"            => "o.status IN ('open', 'closed') AND o.id BETWEEN r.low AND r.high",
    "along"             => "o.shop = r.id AND o.kind IN (4, 9, 14, 17)",
    "gathered in turns" => "o.owner IN ('owner25', 'owner41', 'owner43') AND o.id BETWEEN r.low AND r.high",
    "gathered at once"  => "o.shop = r.id AND o.code IN ('c3', 'c4', 'c5', 'c40', 'c41', 'c42', 'c401', 'c402', 'c403', 'c1001', 'c1002', 'c1003')",
  }

  # Where the searched table stands. Behind a third table the read stands on one
  # row for two steps; with entries alone the second range of *merged* starts with
  # the search, while the scan still rests in the first one. The subquery stops at
  # its first row, at a later one (for *merged* inside a stretch) or finds none,
  # and runs again for the next row.
  PLACES = {
    "a single table"                            => "SELECT o.id, 3, o.name, o.code FROM items o WHERE THIRD_RANGE",
    "an inner table"                            => "SELECT o.id, r.id, o.name, o.code FROM ranges r CROSS JOIN items o WHERE CONDITION",
    "an inner table with a third one behind it" => "SELECT o.id, r.id, o.name, o.code, p.id FROM ranges r CROSS JOIN items o CROSS JOIN pair p WHERE CONDITION",
    "an inner table read from entries alone"    => "SELECT o.id, r.id, o.status, p.id FROM ranges r CROSS JOIN items o CROSS JOIN pair p WHERE CONDITION",
    "a subquery that stops at its first row"    => "SELECT (SELECT o.id FROM items o WHERE CONDITION LIMIT 1), r.id, p.id FROM ranges r CROSS JOIN pair p",
    "a subquery that stops at a later row"      => "SELECT (SELECT o.id FROM items o WHERE CONDITION LIMIT 1 OFFSET 258), r.id, p.id FROM ranges r CROSS JOIN pair p",
    "a subquery that reads to the end"          => "SELECT (SELECT max(o.id) FROM items o WHERE CONDITION), r.id, p.id FROM ranges r CROSS JOIN pair p",
  }

  # What is written after which row of the answer: here nothing.
  NO_WRITE = {} of UInt32 => String

  # What happens while the read stands on the row whose id is ROW; without a
  # write each statement runs once before them.
  WRITES = {
    "a row outside the answer"      => "UPDATE items SET note = 'new' WHERE id = 2400",
    "the row it stands on"          => "UPDATE items SET name = 'new' WHERE id = ROW",
    "the row it stands on, deleted" => "DELETE FROM items WHERE id = ROW",
    "a row ahead"                   => "INSERT INTO items SELECT id + 1, status, shop, kind, NULL, owner, 'ahead', note FROM items WHERE id = ROW",
    "rows ahead, deleted"           => "DELETE FROM items WHERE id > ROW AND id < ROW + 8",
    "a row behind"                  => "INSERT INTO items SELECT id - 1, status, shop, kind, NULL, owner, 'behind', note FROM items WHERE id = ROW",
    "rows behind, deleted"          => "DELETE FROM items WHERE id < ROW AND id > ROW - 8",
    "a rollback"                    => "ROLLBACK",
    "a rollback of a new table"     => "SAVEPOINT s; CREATE TABLE added (x); ROLLBACK TO s",
  }

  # Bounds on the list's own column. The list is (1, 3, 5, 8); 3 and 5 have 300
  # rows each, so a search that enters a group past its bound reads far too much.
  # 2 and 4 have rows but are absent from the list.
  LOW_BOUNDS  = {"", ">= 3", "> 3", ">= 2", "> 2", "> 3.0", "> '3'", "> 8"}
  HIGH_BOUNDS = {"", "<= 5", "< 5", "<= 4", "< 4", "< 5.0", "< 1"}
  # The first key column, one behind an equality, and one that lies descending.
  BOUNDED = { {"b", "1"}, {"b", "a = 1"}, {"c", "1"} }
  ORDERS  = {"", "ORDER BY COLUMN", "ORDER BY COLUMN DESC"}

  def self.statement(place : String, search : String) : String
    condition = SEARCHES[search]
    third = condition.gsub("r.low", "1001").gsub("r.high", "2200").gsub("r.id", "3")
    PLACES[place].sub("CONDITION", condition).sub("THIRD_RANGE", third)
  end

  def self.bounded(column : String, beside : String, low : String, high : String, order : String) : String
    list_of_terms = ["#{column} IN (1, 3, 5, 8)", beside]
    {low, high}.each { |bound| list_of_terms << "#{column} #{bound}" unless bound.empty? }
    "SELECT id, #{column}, pad FROM heavy WHERE #{list_of_terms.join(" AND ")} #{order.sub("COLUMN", column)}"
  end

  # The rows after which a write comes: each one around the second row of the
  # outer table, and every 61st, which meets both changes between search and scan.
  # Each row of a short answer.
  def self.rows_to_write_after(list_of_rows : Array(String)) : Array(UInt32)
    return (1_u32..list_of_rows.size.to_u32).to_a if list_of_rows.size <= 40
    outer = list_of_rows.map(&.split(",")[1])
    second = (outer.index { |id| id != outer[0] } || 0).to_u32
    first = second < 3 ? 1_u32 : second - 2
    (1_u32..list_of_rows.size.to_u32).select { |row| row % 61 == 1 || first <= row <= second + 8 }
  end
end

describe "a list search where two things meet, on Grant's SQLite engine" do
  directory = Path[Dir.tempdir] / "grant-index-list-axes-#{Process.pid}"
  Dir.mkdir_p(directory)
  Spec.after_suite { FileUtils.rm_rf(directory) }
  path = (directory / "axes.db").to_s
  oracle = SQLiteQueryOracle::Connection.new(path)
  if message = oracle.exec(IndexListAxes::SETUP)
    raise "fixture setup failed: #{message}"
  end
  session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.open(path, read_write: true))

  # collar: none, a local block that reads up to *most* rows of one statement, with
  # a write after each row that *script* names, and counts what the read reads.
  read_with = ->(sql : String, script : Hash(UInt32, String), most : UInt32) do
    SQLiteQueryOracle.engine_query(session, "BEGIN").error.should be_nil
    query = session.prepare(sql)
    session.begin_statement_read
    session.add_open_read(query)
    list_of_rows = [] of String
    read = 0_u64
    begin
      while list_of_rows.size < most
        steps = 0_u32
        session.progress_handler(1) { (steps += 1) > IndexListFixture::MOST_READS }
        more = false
        read += SQLiteReadCounter.reads { more = query.step }
        session.clear_progress_handler
        break unless more
        list_of_rows << query.row.join(",")
        next unless write = script[list_of_rows.size.to_u32]?
        write.gsub("ROW", query.row[0] || 0).split("; ").each do |statement|
          SQLiteQueryOracle.engine_query(session, statement).error.should be_nil
        end
      end
    rescue error : Grant::SQLiteEngine::SQLError
      session.clear_progress_handler
      list_of_rows << error.message.to_s
    end
    session.forget_open_read(query)
    session.end_statement_read
    SQLiteQueryOracle.engine_query(session, "ROLLBACK") unless script.has_value?("ROLLBACK")
    {list_of_rows, read}
  end

  # collar: none, a local block that tells what is wrong with one statement, nil when nothing is.
  fault_of = ->(sql : String, script : Hash(UInt32, String), most : UInt32) do
    rows, read = read_with.call(sql, script, most)
    plain, plain_read = read_with.call(IndexListKinds.without_search(sql), script, most)
    different = (0...Math.max(rows.size, plain.size)).find { |index| rows[index]? != plain[index]? }
    if different
      "#{sql} #{script.first?}: row #{different + 1} is #{rows[different]?}, not #{plain[different]?}"
    elsif read > IndexListKinds.most_reads(plain_read)
      "#{sql} #{script.first?}: #{read} reads beside #{plain_read}"
    end
  end

  IndexListAxes::SEARCHES.each_key do |search|
    IndexListAxes::PLACES.each_key do |place|
      it "gives the rows of the plan without a search with each kind of write, #{search} in #{place}" do
        sql = IndexListAxes.statement(place, search)
        rows, read = read_with.call(sql, IndexListAxes::NO_WRITE, UInt32::MAX)
        plain, plain_read = read_with.call(IndexListKinds.without_search(sql), IndexListAxes::NO_WRITE, UInt32::MAX)
        rows.should eq(plain)
        rows.size.should be > 3
        # The reads tell that a search ran.
        read.should_not eq(plain_read)
        read.should be <= IndexListKinds.most_reads(plain_read)
        list_of_faults = [] of String
        IndexListAxes::WRITES.each_value do |write|
          IndexListAxes.rows_to_write_after(rows).each do |after|
            fault_of.call(sql, {after => write}, after + 40).try { |fault| list_of_faults << fault }
          end
        end
        list_of_faults.first(3).should be_empty
      end
    end
  end

  it "reads within each bound on the list's own column, strict or not, in both directions" do
    cases = 0_u32
    list_of_faults = [] of String
    IndexListAxes::BOUNDED.each do |column, beside|
      IndexListAxes::LOW_BOUNDS.each do |low|
        IndexListAxes::HIGH_BOUNDS.each do |high|
          IndexListAxes::ORDERS.each do |order|
            cases += 1
            sql = IndexListAxes.bounded(column, beside, low, high, order)
            fault_of.call(sql, IndexListAxes::NO_WRITE, UInt32::MAX).try { |fault| list_of_faults << fault }
            searched = SQLiteQueryOracle.engine_query(session, sql)
            SQLiteQueryOracle.difference(oracle.query(sql), searched, !order.empty?).try { |difference| list_of_faults << "#{sql}: #{difference}" }
          end
        end
      end
    end
    list_of_faults.first(3).should be_empty
    cases.should eq(504)
  end

  # The strict bound starts after a write as it starts without one.
  it "goes on within a strict bound after a write after each row" do
    elsewhere = "UPDATE items SET note = 'new' WHERE id = 2400"
    script = (1_u32..700_u32).to_h { |row| {row, elsewhere} }
    IndexListAxes::BOUNDED.each do |column, beside|
      IndexListAxes::ORDERS.each do |order|
        fault_of.call(IndexListAxes.bounded(column, beside, "> 3", "", order), script, UInt32::MAX).should be_nil
        fault_of.call(IndexListAxes.bounded(column, beside, "", "< 5", order), script, UInt32::MAX).should be_nil
      end
    end
  end

  # Each write lets the cursors of 16 keys find their places again. Rows of the
  # plain plan pay for them first, also beside an equality on another index.
  {"kind IN (LIST)", "kind IN (LIST) AND area = 1", "kind IN (LIST) AND id > 4", "kind IN (LIST) ORDER BY id DESC"}.each do |condition|
    it "keeps the read limit with a write after each of 250 rows, #{condition}" do
      sql = "SELECT id FROM few WHERE #{condition.sub("LIST", (0..15).join(", "))}"
      {1, 2, 4}.each do |gap|
        script = (1_u32..250_u32).select(&.divisible_by?(gap)).to_h { |row| {row, "UPDATE items SET note = 'new' WHERE id = 2400"} }
        fault_of.call(sql, script, UInt32::MAX).should be_nil
      end
    end
  end

  it "goes back to the search after a write, once rows of the scan have paid for it" do
    # 14 of 700 rows match.
    rows, read = read_with.call("SELECT id FROM heavy WHERE b IN (1, 2)", {1_u32 => "UPDATE items SET note = 'new' WHERE id = 2400"}, UInt32::MAX)
    rows.size.should eq(14)
    read.should be <= 100
  end

  # Each fourth run reads 256 rows and the ones between stop at once: they spend
  # all that the long run has paid for.
  it "keeps the read limit where long runs and runs that stop at once take turns" do
    list = (-6..9).join(", ")
    fault_of.call("SELECT count(*) FROM stops s WHERE EXISTS (SELECT 1 FROM heavy o WHERE o.b IN (#{list}) AND o.id >= 1 AND +o.id >= s.at)", IndexListAxes::NO_WRITE, UInt32::MAX).should be_nil
  end

  # `spaced` has a match in each fourth row, or 16 in 65 rows. The scan reads each
  # row of its stretches.
  context "at the boundary: one match in four rows" do
    it "leaves the table to the scan" do
      read_with.call("SELECT id FROM spaced WHERE fourth IN (1)", IndexListAxes::NO_WRITE, UInt32::MAX)[1].should be > 4_000
    end
  end

  context "just past the boundary: 16 matches in 65 rows" do
    it "finds each match by the index" do
      rows, read = read_with.call("SELECT id FROM spaced WHERE rarer IN (1)", IndexListAxes::NO_WRITE, UInt32::MAX)
      rows.size.should eq(1_600)
      read.should_not be > 4_000
      read.should be <= 1_900
    end
  end

  # The second run stops in a stretch of the scan, whose test of `kind` has not
  # decoded it, and does not read it either. The runs after it get their rows from
  # the search and read `kind`.
  it "reads each column of the row that a search gives after a subquery stopped on a row of the scan" do
    sql = "SELECT (SELECT o.id || o.note || o.name || ' ' || CASE WHEN r.id = 2 THEN 'unread' ELSE o.kind END FROM items o WHERE o.status IN ('open', 'closed', 'void') AND +o.id >= r.low * (r.id = 2) AND o.kind < 90 LIMIT 1), r.id FROM ranges r"
    rows, read = read_with.call(sql, IndexListAxes::NO_WRITE, UInt32::MAX)
    rows.should eq(["2note1name1 1,1", "802note2name401 unread,2", "2note1name1 1,3", "2note1name1 1,4"])
    plain, plain_read = read_with.call(IndexListKinds.without_search(sql), IndexListAxes::NO_WRITE, UInt32::MAX)
    plain.should eq(rows)
    read.should_not eq(plain_read)
    read.should be <= IndexListKinds.most_reads(plain_read)
  end
end
