require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# CREATE INDEX terms written as strings, `ON users('email')` (#428): C
# SQLite 3.51.0 reads such a term as the column it names (build.c,
# sqlite3StringToId). Every scenario runs on an index each side made and on
# a file C made; each statement's rows, error and counts are compared, then
# both files as C reads them, with C's integrity_check of the engine's file.
module QuotedIndexColumnFixture
  SETUP = [
    "CREATE TABLE users(id INTEGER PRIMARY KEY, email TEXT, name TEXT)",
    "CREATE UNIQUE INDEX idx_email ON users('email')",
    "INSERT INTO users VALUES (1, 'a@x', 'A'), (2, 'b@x', 'B')",
  ]

  # Three rows whose `b` differs from another row's only by case.
  TERM_SETUP = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT, \"o'k\" TEXT)",
    "INSERT INTO t VALUES (1, 'x', 'P', 'q'), (2, 'X', 'q', 'r'), (3, NULL, 'p', NULL)",
  ]

  # Runs *setup* on both sides, or on C alone with the engine then opening a
  # copy of C's file, and *list_of_statements* on both. Returns each
  # difference; empty when the engine did what C does.
  def self.differences(setup : Array(String), list_of_statements : Array(String), file_made_by_c : Bool) : Array(String)
    directory = File.tempname("quoted-index-column")
    pair = SQLiteWriteOracle::Pair.new(directory)
    found = [] of String
    begin
      setup.each do |sql|
        if file_made_by_c
          pair.c_step(sql).outcome.error.try { |error| raise "C refused #{sql}: #{error}" }
        else
          compare(pair, sql, true, found)
        end
      end
      pair.copy_c_file_to_engine if file_made_by_c
      list_of_statements.each { |sql| compare(pair, sql, !file_made_by_c, found) }
      pair.file_difference.try { |difference| found << difference }
    ensure
      pair.close
      FileUtils.rm_rf(directory)
    end
    found
  end

  private def self.compare(pair : SQLiteWriteOracle::Pair, sql : String, counts_in_step : Bool, found : Array(String)) : Nil
    expected = pair.c_step(sql)
    actual = pair.engine_step(sql)
    difference = SQLiteWriteOracle::Pair.difference(expected, actual, true, counts_in_step, counts_in_step)
    found << "#{sql}: #{difference}" if difference
  end

  # C's error for *sql* after *setup*, nil when C runs it.
  def self.error_in_c(setup : Array(String), sql : String) : String?
    connection = SQLiteQueryOracle::Connection.new(":memory:")
    setup.each { |statement| connection.exec(statement).try { |error| raise "C refused #{statement}: #{error}" } }
    connection.exec(sql)
  ensure
    connection.try(&.close)
  end
end

describe "An index on a column written in single quotes against C SQLite 3.51.0" do
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason("the comparison")
    next
  end

  {false, true}.each do |file_made_by_c|
    describe file_made_by_c ? "in a file C made" : "made by each side" do
      {
        "stores the value on INSERT and UPDATE" => [
          "INSERT INTO users VALUES (3, 'c@x', 'C')",
          "UPDATE users SET email = 'd@x' WHERE id = 3",
          "SELECT id FROM users INDEXED BY idx_email WHERE email = 'd@x'",
        ],
        "refuses a duplicate on INSERT and UPDATE" => [
          "INSERT INTO users VALUES (3, 'b@x', 'C')",
          "UPDATE users SET email = 'a@x' WHERE id = 2",
          "SELECT * FROM users ORDER BY id",
        ],
        "replaces the row an INSERT OR REPLACE collides with" => [
          "INSERT OR REPLACE INTO users VALUES (4, 'a@x', 'D')",
          "SELECT * FROM users ORDER BY id",
        ],
        "keeps every other row when OR REPLACE or OR IGNORE adds a new value" => [
          "INSERT OR REPLACE INTO users VALUES (3, 'c@x', 'C')",
          "INSERT OR IGNORE INTO users VALUES (4, 'd@x', 'D')",
          "INSERT OR IGNORE INTO users VALUES (5, 'a@x', 'E')",
          "SELECT * FROM users ORDER BY id",
        ],
        "deletes a row" => [
          "DELETE FROM users WHERE id = 2",
          "SELECT * FROM users ORDER BY id",
        ],
        "passes integrity_check and rebuilds with REINDEX" => [
          "PRAGMA integrity_check",
          "REINDEX idx_email",
          "PRAGMA integrity_check",
        ],
        "names the column in index_list, index_info and index_xinfo" => [
          "PRAGMA index_list(users)",
          "PRAGMA index_info(idx_email)",
          "PRAGMA index_xinfo(idx_email)",
        ],
        "is an upsert's target by the column's name, and not by a string" => [
          "INSERT INTO users(email, name) VALUES ('a@x', 'Z') ON CONFLICT(email) DO UPDATE SET name = excluded.name",
          "INSERT INTO users(email, name) VALUES ('b@x', 'Y') ON CONFLICT(\"email\") DO NOTHING",
          "INSERT INTO users(email, name) VALUES ('b@x', 'Y') ON CONFLICT('email') DO NOTHING",
          "SELECT * FROM users ORDER BY id",
        ],
        "follows RENAME COLUMN" => [
          "ALTER TABLE users RENAME COLUMN email TO address",
          "SELECT name, sql FROM sqlite_schema ORDER BY name",
          "INSERT INTO users VALUES (3, 'b@x', 'C')",
          "INSERT INTO users VALUES (4, 'e@x', 'E')",
        ],
        "refuses DROP COLUMN" => [
          "ALTER TABLE users DROP COLUMN email",
          "ALTER TABLE users DROP COLUMN name",
          "SELECT * FROM users ORDER BY id",
        ],
      }.each do |name, list_of_statements|
        it name do
          QuotedIndexColumnFixture.differences(QuotedIndexColumnFixture::SETUP, list_of_statements, file_made_by_c).should be_empty
        end
      end
    end
  end

  it "makes a UNIQUE index over rows with different values" do
    setup = [
      "CREATE TABLE users(id INTEGER PRIMARY KEY, email TEXT)",
      "INSERT INTO users VALUES (1, 'a@x'), (2, 'b@x')",
    ]
    create = "CREATE UNIQUE INDEX idx_email ON users('email')"
    QuotedIndexColumnFixture.error_in_c(setup, create).should be_nil
    QuotedIndexColumnFixture.differences(setup, [create, "PRAGMA integrity_check"], false).should be_empty
  end

  # Terms C makes an index of, as columns or (a string under two COLLATEs, an
  # operator over a string) as expressions.
  [
    "'a'", "'A'", "'id'", "'o''k'", "'a' ASC", "'a' DESC", "'a', 'b' DESC",
    "'b' COLLATE NOCASE", "'b' COLLATE NOCASE DESC", "'b' COLLATE 'NOCASE'",
    "'a', lower(b)", "lower(b), 'a' DESC", "('a')", "(('a'))", "(('a')) DESC",
    "('b') COLLATE NOCASE", "('b' COLLATE NOCASE)", "(('b') COLLATE NOCASE) DESC", "(b COLLATE NOCASE)",
    "'b' COLLATE NOCASE COLLATE BINARY", "('b' COLLATE NOCASE) COLLATE BINARY", "b COLLATE BINARY COLLATE NOCASE",
    "'a' || 'b'", "+'a'", "lower('a')",
  ].each do |terms|
    it "reads ON t(#{terms}) as C does" do
      create = "CREATE INDEX i ON t(#{terms})"
      QuotedIndexColumnFixture.error_in_c(QuotedIndexColumnFixture::TERM_SETUP, create).should be_nil
      writes = [
        "INSERT INTO t VALUES (4, 'Y', 'Q', 's')",
        "UPDATE t SET a = 'z', b = 'R' WHERE id = 2",
        "DELETE FROM t WHERE id = 1",
        "PRAGMA index_xinfo(i)",
        "SELECT id, a, b FROM t ORDER BY a, b COLLATE NOCASE, id",
        "PRAGMA integrity_check",
      ]
      QuotedIndexColumnFixture.differences(QuotedIndexColumnFixture::TERM_SETUP, [create] + writes, false).should be_empty
      QuotedIndexColumnFixture.differences(QuotedIndexColumnFixture::TERM_SETUP + [create], writes, true).should be_empty
    end
  end

  {
    "'zz'"                => "no such column: zz",
    "('zz')"              => "no such column: zz",
    "'zz' COLLATE NOCASE" => "no such column: zz",
    "'a', 'zz' DESC"      => "no such column: zz",
    "''"                  => "no such column: ",
    "'rowid'"             => "no such column: rowid",
    "rowid"               => "no such column: rowid",
  }.each do |terms, message|
    it "refuses ON t(#{terms}), which names no column" do
      create = "CREATE INDEX i ON t(#{terms})"
      QuotedIndexColumnFixture.error_in_c(QuotedIndexColumnFixture::TERM_SETUP, create).should eq(message)
      QuotedIndexColumnFixture.differences(QuotedIndexColumnFixture::TERM_SETUP, [create, "SELECT name FROM sqlite_schema"], false).should be_empty
    end
  end

  it "keys a WITHOUT ROWID table's index on the column" do
    setup = [
      "CREATE TABLE w(k TEXT PRIMARY KEY, a TEXT) WITHOUT ROWID",
      "CREATE UNIQUE INDEX i ON w('a')",
      "INSERT INTO w VALUES ('1', 'x'), ('2', 'y')",
    ]
    statements = ["INSERT INTO w VALUES ('3', 'x')", "DELETE FROM w WHERE k = '1'", "INSERT INTO w VALUES ('3', 'x')", "PRAGMA index_xinfo(i)"]
    QuotedIndexColumnFixture.differences(setup, statements, false).should be_empty
    QuotedIndexColumnFixture.differences(setup, statements, true).should be_empty
  end
end
