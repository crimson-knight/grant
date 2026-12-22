require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# Which names RENAME COLUMN and RENAME TO change in views (#448), and in the
# table's and its indexes' own SQL (#474), against C SQLite 3.51.0. Both sides
# run every statement; rows, errors and the stored SQL are compared, then the
# files as C reads them, with C's integrity_check of the engine's file.
module AlterViewNamesFixture
  TABLES = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT)", "CREATE TABLE u(id INTEGER PRIMARY KEY, t_id INT, a TEXT, c TEXT)",
    "INSERT INTO t VALUES (1, 'ta', 'tb'), (2, 'a', 'b')", "INSERT INTO u VALUES (1, 1, 'ua', 'uc'), (2, 2, 'a', 'c')",
  ]
  SCHEMA = "SELECT type, name, sql FROM sqlite_schema ORDER BY rowid"

  def self.differences(list_of_statements : Array(String)) : Array(String)
    directory = File.tempname("alter-view-names")
    pair = SQLiteWriteOracle::Pair.new(directory)
    found = [] of String
    begin
      list_of_statements.each do |sql|
        difference = SQLiteWriteOracle::Pair.difference(pair.c_step(sql), pair.engine_step(sql), true, true, true)
        found << "#{sql}: #{difference}" if difference
      end
      pair.file_difference.try { |difference| found << difference }
    ensure
      pair.close
      FileUtils.rm_rf(directory)
    end
    found
  end
end

describe "The names ALTER TABLE changes in views, against C SQLite 3.51.0" do
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason("the comparison")
    next
  end

  [
    "SELECT t.a AS x, u.a AS y FROM u JOIN t ON t.id = u.t_id",
    "SELECT a FROM t UNION SELECT a FROM u",
    "SELECT a FROM t UNION ALL SELECT b FROM t ORDER BY a",
    "SELECT b FROM t UNION SELECT upper(a) FROM t ORDER BY upper(a)",
    "SELECT a FROM u WHERE id IN (SELECT id FROM t)",
    "SELECT a FROM u WHERE EXISTS (SELECT 1 FROM t WHERE t.a = u.a)",
    "SELECT (SELECT a FROM t WHERE t.id = u.id) FROM u",
    "SELECT a FROM t ORDER BY a DESC",
    "SELECT a, count(*) FROM t GROUP BY a HAVING a <> 'x' ORDER BY a",
    "SELECT b AS a FROM t ORDER BY a",
    "SELECT upper(a) AS a FROM t WHERE a <> 'a' ORDER BY a",
    "SELECT x.a, t.a FROM t AS x JOIN t ON x.id = t.id",
    "SELECT T.A, \"a\", [a], `a`, main.t.a, 'a' FROM t",
    "SELECT CASE a WHEN 'a' THEN a ELSE b END, CAST(a AS text), a COLLATE nocase, a IN ('a', b), a LIKE 'a%' FROM t",
    "WITH c(a) AS (SELECT a FROM t) SELECT a FROM c",
    "WITH c('a') AS (SELECT a FROM t) SELECT a FROM c",
    "WITH c AS (SELECT a FROM t) SELECT a FROM c",
    "WITH t AS (SELECT c AS a FROM u) SELECT a FROM t",
    "WITH RECURSIVE n(a) AS (SELECT 1 UNION ALL SELECT a + 1 FROM n WHERE a < 3) SELECT n.a, t.a FROM n JOIN t ON t.id = n.a",
    "SELECT a FROM (SELECT b 'a' FROM t)",
    "SELECT a FROM (SELECT a FROM t)",
    "SELECT a.b FROM t 'a'",
    "SELECT a.a FROM t a",
    "SELECT * FROM t",
    "SELECT t.* FROM t JOIN u USING (id)",
    "SELECT x.id FROM t x JOIN t y USING ('a')",
    "SELECT x.id FROM t x JOIN t y USING (a)",
    "SELECT a FROM t NATURAL JOIN (SELECT id FROM u)",
    "SELECT t.id FROM t NATURAL JOIN u",
    "SELECT 1 AS a",
    "SELECT a -- a\n, /* a */ b FROM t",
    "VALUES ('a')",
  ].each do |body|
    it "RENAME COLUMN and RENAME TO agree on #{body}" do
      read = ["SELECT * FROM v", AlterViewNamesFixture::SCHEMA]
      found = [] of String
      ["ALTER TABLE t RENAME COLUMN a TO c2", "ALTER TABLE t RENAME COLUMN a TO \"new a\"", "ALTER TABLE t RENAME COLUMN a TO c", "ALTER TABLE u RENAME COLUMN a TO b",
       "ALTER TABLE t RENAME TO t3", "ALTER TABLE u RENAME TO \"new u\""].each do |change|
        found += AlterViewNamesFixture.differences(AlterViewNamesFixture::TABLES + ["CREATE VIEW v AS #{body}", change] + read)
      end
      found.should eq([] of String)
    end
  end

  {
    "the table of the issue"  => {["CREATE TABLE status(id INTEGER PRIMARY KEY, status TEXT)", "INSERT INTO status VALUES (1, 'x')", "CREATE VIEW v AS SELECT status FROM status"], "status RENAME COLUMN status TO state"},
    "a view's column list"    => {["CREATE TABLE t(a, b)", "CREATE VIEW v('a') AS SELECT b FROM t", "CREATE VIEW w AS SELECT a FROM v"], "t RENAME COLUMN a TO c"},
    "a view over a view"      => {["CREATE TABLE t(a, b)", "CREATE VIEW v AS SELECT a FROM t", "CREATE VIEW w AS SELECT a FROM v"], "t RENAME COLUMN a TO c"},
    "a view over an alias"    => {["CREATE TABLE t(a, b)", "CREATE VIEW v AS SELECT a AS a FROM t", "CREATE VIEW w AS SELECT a FROM v"], "t RENAME COLUMN a TO c"},
    "an alias like the table" => {["CREATE TABLE t1(a)", "CREATE TABLE t2(b)", "CREATE VIEW v AS SELECT t1.b FROM t2 AS t1"], "t1 RENAME TO t3"},
    "a table and its alias"   => {["CREATE TABLE t1(a)", "CREATE VIEW v AS SELECT t1.a, x.a FROM t1, t1 AS x"], "t1 RENAME TO t3"},
  }.each do |title, (statements, change)|
    it "agrees on #{title}" do
      found = AlterViewNamesFixture.differences(statements + ["ALTER TABLE #{change}", "SELECT * FROM v", AlterViewNamesFixture::SCHEMA])
      found.should eq([] of String)
    end
  end
end

describe "The words ALTER TABLE changes in the table's own SQL, against C SQLite 3.51.0 (#474)" do
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason("the comparison")
    next
  end

  list = {
    "status"    => ["status(id INTEGER PRIMARY KEY, status TEXT, b TEXT, CHECK(status.b <> 'x'))", "CREATE INDEX i ON status(b) WHERE status.b <> 'x'", "CREATE INDEX i ON status(status) WHERE status.status <> 'x'"],
    "like"      => [%(t(id INTEGER PRIMARY KEY, "like" TEXT, b TEXT, CHECK(b LIKE 'q%'))), "CREATE INDEX i ON t(b) WHERE b LIKE 'q%'", %(CREATE INDEX i ON t("like") WHERE "like" LIKE 'q%')],
    "glob"      => [%(t(id INTEGER PRIMARY KEY, "glob" TEXT, b TEXT, CHECK(b GLOB 'q*'))), "CREATE INDEX i ON t(b) WHERE b GLOB 'q*'"],
    "precision" => ["t(id INTEGER PRIMARY KEY, precision INT, b TEXT, CHECK(CAST(b AS DOUBLE PRECISION) < 5))", "CREATE INDEX i ON t(CAST(b AS DOUBLE PRECISION))"],
  }
  %w[left right full cross inner outer natural].each do |word|
    list[word] = ["t(id INTEGER PRIMARY KEY, #{word} TEXT, b TEXT, CHECK(#{word} <> b), UNIQUE (#{word}, b))", "CREATE INDEX i ON t(#{word})", "CREATE INDEX i ON t(b) WHERE #{word} <> 'x'"]
  end
  list["desc"] = ["t(id INTEGER PRIMARY KEY, desc TEXT, b TEXT, CHECK(desc <> b))", "CREATE INDEX i ON t(b DESC, desc DESC)", "CREATE INDEX i ON t(b DESC) WHERE desc > 'a'"]
  list["nocase"] = ["t(id INTEGER PRIMARY KEY, nocase TEXT COLLATE nocase, b TEXT)", "CREATE INDEX i ON t(nocase COLLATE nocase, b COLLATE nocase)"]
  # A name in double quotes that is no column is a text, and stays one when a
  # column gets that name.
  list["said"] = [%(t(id INTEGER PRIMARY KEY, said TEXT, b TEXT, CHECK(b <> "c2"))), %(CREATE INDEX i ON t(b) WHERE b <> "c2"), %(CREATE VIEW v AS SELECT b, "c2" AS n FROM t WHERE b <> "it's")]
  # A UNIQUE of the column's own, and those of the table in each spelling.
  list["code"] = ["t(id INTEGER PRIMARY KEY, code TEXT UNIQUE, b TEXT)", "CREATE INDEX i ON t(code)"]
  list["mark"] = ["t(id INTEGER PRIMARY KEY, mark TEXT, b TEXT, UNIQUE (b, 'mark' COLLATE NOCASE))", "CREATE INDEX i ON t(b, 'mark')"]
  list["tag"] = [%(t(id INTEGER PRIMARY KEY, tag TEXT, b TEXT, UNIQUE (b, "tag"))), "CREATE INDEX i ON t(b) WHERE t.tag <> 'x'"]
  list.each do |word, statements|
    table = statements.first
    indexes = statements.skip(1)
    it "agrees on a column named #{word}" do
      name = table.partition('(').first
      after = [AlterViewNamesFixture::SCHEMA, "INSERT INTO #{name}(id, b) VALUES (3, 'qq')", "SELECT * FROM #{name}"]
      found = [] of String
      (indexes.map { |index| [index] } + [[] of String]).each do |index|
        create = ["CREATE TABLE #{table}"] + index
        ["RENAME COLUMN \"#{word}\" TO c2", "RENAME TO other", "DROP COLUMN \"#{word}\""].each do |change|
          found += AlterViewNamesFixture.differences(create + ["ALTER TABLE #{name} #{change}"] + (change == "RENAME TO other" ? after.map(&.sub("INTO #{name}(", "INTO other(").sub("FROM #{name}", "FROM other")) : after))
        end
      end
      found.should eq([] of String)
    end
  end
end

# collar: none, a schema has no bounds
describe "A name in double quotes that is no column, through ALTER TABLE, against C SQLite 3.51.0 (#448)" do
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason("the comparison")
    next
  end

  tables = ["CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT)", "CREATE TABLE log(m)", "INSERT INTO t VALUES (1, 'x', 'q')"]
  {
    "a view"                      => tables + [%(CREATE VIEW v AS SELECT "b", "c2" AS n FROM t WHERE b <> "c2")],
    "a CHECK of the table"        => [%(CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT, CHECK("b" <> "c2"))), "CREATE TABLE log(m)"],
    "a CHECK of a column"         => [%(CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT CHECK(b NOT IN ("c2", "it's")))), "CREATE TABLE log(m)"],
    "a CHECK of another table"    => tables + [%(CREATE TABLE o(x CHECK(x <> "c2")))],
    "the WHERE of an index"       => tables + [%(CREATE INDEX i ON t(id) WHERE "b" <> "c2")],
    "an index's expression"       => tables + [%(CREATE INDEX i ON t(b || "c2"))],
    "a whole key term"            => tables + [%(CREATE INDEX i ON t("c2"))],
    "the body of a trigger"       => tables + [%(CREATE TRIGGER g AFTER INSERT ON log BEGIN UPDATE t SET b = "c2" WHERE "b" <> "c2"; END)],
    "a SELECT in a trigger"       => tables + [%(CREATE TRIGGER g AFTER UPDATE ON t BEGIN INSERT INTO log SELECT "c2" FROM t WHERE id = new.id; END)],
    "the WHEN of a trigger"       => tables + [%(CREATE TRIGGER g AFTER INSERT ON t WHEN new.b = "c2" BEGIN INSERT INTO log VALUES ("c2"); END)],
    "a trigger that fires others" => tables + [%(CREATE TRIGGER g AFTER INSERT ON log BEGIN UPDATE t SET b = "c2"; END), %(CREATE TRIGGER h AFTER UPDATE ON t BEGIN DELETE FROM log WHERE m = "c2"; END)],
    "a trigger on a view"         => tables + [%(CREATE VIEW v AS SELECT id, b FROM t), %(CREATE TRIGGER g INSTEAD OF INSERT ON v BEGIN INSERT INTO log VALUES ("c2"); END)],
  }.each do |place, statements|
    it "stays a text in #{place}" do
      after = ["INSERT INTO t(id, b) VALUES (2, 'c2')", "INSERT INTO log VALUES ('w')", "UPDATE t SET b = 'r' WHERE id = 1", "SELECT * FROM t ORDER BY id", "SELECT * FROM log", AlterViewNamesFixture::SCHEMA, "PRAGMA integrity_check"]
      after << "SELECT * FROM v" if place == "a view"
      found = ["RENAME COLUMN a TO c2", "RENAME COLUMN a TO c3", "DROP COLUMN a"].flat_map do |change|
        AlterViewNamesFixture.differences(statements + ["ALTER TABLE t #{change}"] + after)
      end
      found.should eq([] of String)
    end
  end
end
