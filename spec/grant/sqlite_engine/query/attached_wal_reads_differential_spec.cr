require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../support/sqlite_engine/reference_library"

# Every read of an attached WAL file whose rows are still in its log, with no
# other connection, against C SQLite 3.51.0. Each statement is the first one
# after ATTACH and runs through the driver, as an app's do: a read that takes
# no lock on the file sees it as it was before the log.
private module AttachedWALReads
  alias Engine = Grant::SQLite3::Engine
  ENCODINGS = ["UTF-8", "UTF-16le", "UTF-16be"]
  # Keys whose order differs from one encoding to the next.
  KEYS = ["A", "Z", "\u{FE}", "\u{FF}", "\u{100}", "\u{101}", "\u{D7FF}", "\u{E000}", "\u{FF21}", "\u{FFFD}", "\u{10000}", "\u{1F600}", "\u{10FFFF}"]
  # The tables of main and of the attached file x.
  TABLES = ["CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, g)", "CREATE INDEX i ON t(a)",
            "INSERT INTO t VALUES #{KEYS.map_with_index(1) { |key, number| "(#{number}, '#{key}', #{number % 2})" }.join(", ")}",
            "CREATE TABLE p(k TEXT, n)", "INSERT INTO p SELECT a, id FROM t ORDER BY id", "INSERT INTO p VALUES ('\u{100}\u{100}', 0)",
            "CREATE TABLE u(k TEXT UNIQUE)", "INSERT INTO u SELECT k FROM p", "CREATE TABLE w(a TEXT PRIMARY KEY, v) WITHOUT ROWID", "INSERT INTO w SELECT a, id FROM t"]
  # What a statement left in x.
  AFTERWARD  = ["SELECT * FROM x.t NOT INDEXED", "SELECT a FROM x.t ORDER BY a", "SELECT k FROM x.u ORDER BY k", "SELECT * FROM x.w", "SELECT name, sql FROM x.sqlite_schema", "PRAGMA integrity_check"]
  STATEMENTS = {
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

  # The result code, error and rows of *sql*.
  def self.run(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    return "#{code} #{database.error_message}" unless code == Engine::OK_CODE
    rows = [] of String
    while (code = statement.step) == Engine::ROW_CODE
      rows << (0...statement.column_count).join('|') { |column| statement.column_type(column).null? ? "NULL" : statement.column_text(column) }
    end
    message = code == Engine::DONE_CODE ? "" : database.error_message
    statement.finalize_statement
    "#{code} #{message} #{rows}"
  end

  # Yields the folder of main.db and of x.db with its log, which C wrote.
  def self.with_files(encoding : String, & : String ->) : Nil
    folder = File.join(Dir.tempdir, "grant-attached-wal-#{Random::Secure.hex(6)}")
    FileUtils.mkdir_p(folder)
    {"main" => [] of String, "source" => ["PRAGMA journal_mode = WAL", "PRAGMA wal_autocheckpoint = 0"]}.each do |name, settings|
      _, writer = Engine::LibSQLite3Engine.new.open(File.join(folder, "#{name}.db"))
      (["PRAGMA encoding = '#{encoding}'"] + settings + TABLES).each { |sql| run(writer, sql).should match(/\A10[01] /) }
      # The last connection to close puts the log into the file, so the copy comes first.
      ["", "-wal"].each { |suffix| FileUtils.cp(File.join(folder, "source.db#{suffix}"), File.join(folder, "x.db#{suffix}")) } if name == "source"
      writer.close
    end
    yield folder
  ensure
    FileUtils.rm_rf(folder) if folder
  end

  # The answers of *engine* to *sql* and to `AFTERWARD`, on a copy of *folder*.
  def self.answers(engine : Engine, folder : String, sql : String) : Array(String)
    copy = "#{folder}-copy"
    FileUtils.cp_r(folder, copy)
    _, database = engine.open(File.join(copy, "main.db"))
    run(database, "ATTACH '#{copy}/x.db' AS x").should start_with("101")
    answers = ([sql] + AFTERWARD).map { |statement| run(database, statement) }
    database.close
    answers
  ensure
    FileUtils.rm_rf(copy) if copy
  end
end

describe "An attached WAL file with its rows in the log, against C SQLite 3.51.0" do
  AttachedWALReads::ENCODINGS.each_cartesian(AttachedWALReads::STATEMENTS.to_a) do |encoding, (kind, list_of_statements)|
    description = "gives C's answer to #{kind} in #{encoding}"
    if SQLiteEngineReferenceLibrary.linked?
      it description do
        AttachedWALReads.with_files(encoding) do |folder|
          list_of_statements.each do |sql|
            expected = AttachedWALReads.answers(Grant::SQLite3::Engine::LibSQLite3Engine.new, folder, sql)
            {sql, AttachedWALReads.answers(Grant::SQLite3::Engine::GrantEngine.new, folder, sql)}.should eq({sql, expected})
          end
        end
      end
    else
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
    end
  end
end
