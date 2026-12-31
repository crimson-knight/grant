require "spec"
require "file_utils"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/query_oracle"

# An IN list searches an index for each of its values. Every statement runs on
# C SQLite as well: the same rows, and in the same order where one is asked for.
module IndexListFixture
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

  # Each statement with its values, and the most rows and index entries it may
  # read; nil where the whole table is read.
  QUERIES = [
    {"SELECT id FROM amounts WHERE code = ?", ["10.00"] of Value, 4},
    {"SELECT id FROM amounts WHERE code = '10.00'", [] of Value, 4},
    {"SELECT id FROM amounts WHERE code = '10.00' UNION ALL SELECT id FROM amounts WHERE code = '11.00'", [] of Value, 8},
    {"SELECT id FROM amounts WHERE code IN (?)", ["10.00"] of Value, 4},
    {"SELECT id FROM amounts WHERE code IN ('10.00')", [] of Value, 4},
    {"SELECT id FROM amounts WHERE code = ? OR code = '777' OR code = '777.0'", ["10.00"] of Value, nil},
    {"SELECT id FROM amounts WHERE code IN ('7.00', '3.00') AND shop > 0", [] of Value, 8},
    {"SELECT code FROM amounts WHERE code IN ('7.00', '30.00', '11.00')", [] of Value, 12},
    {"SELECT id FROM amounts WHERE n IN (9, 3, 303) AND note IS NOT NULL AND shop > 100", [] of Value, 24},
    {"SELECT id FROM amounts WHERE code IN ('412.00', '101.00', '111.00') AND note = 'kept' AND shop > 100", [] of Value, 16},
    {"SELECT id FROM amounts WHERE code IN ('412.00', '1.00', '111.00') AND shop > 100 AND note = 'kept' ORDER BY name", [] of Value, 16},
    {"SELECT id FROM amounts WHERE shop = 3 AND name IN ('name3', 'name1', 'name5')", [] of Value, 24},
    {"SELECT id, note FROM amounts WHERE shop = 3 AND name IN ('name3', 'name1', 'name5') ORDER BY name DESC, id", [] of Value, 24},
    {"SELECT id FROM amounts WHERE code IN (?, '10', '10.0')", ["10.00"] of Value, 8},
    {"SELECT id FROM amounts WHERE code IN (?, ?, ?)", ["10.00", "10.00", nil] of Value, 8},
    {"SELECT id FROM amounts WHERE code IN (?, 11, 12.5)", ["12.00"] of Value, 8},
    {"SELECT id FROM amounts WHERE code IN (NULL)", [] of Value, 8},
    {"SELECT id FROM amounts WHERE code IN (?, '3.00', '1.00') ORDER BY code DESC LIMIT 1", ["2.00"] of Value, 12},
    {"SELECT id FROM amounts WHERE code IN ('9.00', '1.00', '5.00') ORDER BY id DESC", [] of Value, 12},
    {"SELECT id FROM amounts WHERE code IN ('9.00', '1.00') AND (typeof(code) <> 'integer' OR code IN ('9'))", [] of Value, 8},
    {"SELECT id FROM amounts WHERE code IN ('9.00', '1.00') OR id = 4", [] of Value, nil},
    {"SELECT id FROM amounts WHERE NOT code IN ('9.00', '1.00')", [] of Value, nil},
    {"SELECT id FROM amounts WHERE code NOT IN ('9.00', '1.00')", [] of Value, nil},
    {"SELECT id FROM amounts WHERE shop = ? AND name IN ('NAME1', 'name3')", [3_i64] of Value, 16},
    {"SELECT id FROM amounts WHERE shop IN (3, '4', 5.0) AND name = 'NAME1'", [] of Value, 24},
    {"SELECT id FROM amounts WHERE shop IN (3, 4) AND name IN ('name1', 'name2') ORDER BY id", [] of Value, 24},
    {"SELECT id FROM amounts WHERE shop = 3 AND code IN ('3.00', '403', '403.00')", [] of Value, 12},
    {"SELECT id FROM amounts WHERE n IN (3, '6', 9.0) AND note IS NOT NULL", [] of Value, 12},
    {"SELECT id FROM amounts WHERE n IN (3, '6', 9.0)", [] of Value, nil},
    {"SELECT id FROM amounts NOT INDEXED WHERE code IN ('9.00', '1.00')", [] of Value, nil},
    {"SELECT id FROM amounts INDEXED BY amounts_shop WHERE shop IN (1, 2) AND code IN ('1.00')", [] of Value, 24},
    {"SELECT n FROM keyed WHERE code IN (?, '10', '10.0')", ["10.00"] of Value, 8},
    {"SELECT a.id, k.n FROM keyed k JOIN amounts a ON a.code IN (k.code, k.n) WHERE k.code = '7.00'", [] of Value, 12},
    {"SELECT id FROM amounts WHERE code IN ('1.00', '2.00') AND id > 1", [] of Value, 8},
    # The order of the index that the range reads, equal ones by rowid: 10, 3, 5.
    {"SELECT id FROM drawn WHERE code IN ('10.00', '5.00', '3.00') AND half < 5", [] of Value, 12},
    # The range reads backward by a column that no row holds.
    {"SELECT id FROM drawn WHERE code IN ('1.00', '3.00', '2.00') AND back > 5", [] of Value, nil},
    {"SELECT id, (SELECT k.n FROM keyed k WHERE k.code IN (amounts.code, 'x')) FROM amounts WHERE id IN (3, 4)", [] of Value, 16},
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
      read = 0
      session.progress_handler(1) { (read += 1) < 0 }
      actual = SQLiteQueryOracle.engine_query(session, sql, parameters)
      session.clear_progress_handler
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

  # The limits, with values that no row holds: a search then reads nothing.
  { {"", 4_096, 0}, {"", 4_097, IndexListFixture::ROWS}, {" AND shop = 3", 64, 0}, {" AND shop = 3", 65, 5} }.each do |other, keys, rows|
    it "reads #{rows} rows for a list of #{keys} values#{other}" do
      list = Array.new(keys) { |key| "'none#{key}'" }.join(", ")
      read = 0
      session.progress_handler(1) { (read += 1) < 0 }
      answer = SQLiteQueryOracle.engine_query(session, "SELECT id FROM amounts WHERE code IN (#{list})#{other}")
      session.clear_progress_handler
      {answer.error, answer.list_of_rows.size}.should eq({nil, 0})
      rows == 0 ? read.should(eq(0)) : read.should(be >= rows)
    end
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
