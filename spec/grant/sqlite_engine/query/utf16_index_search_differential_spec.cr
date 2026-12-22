require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# Searches for one text key through an index of a UTF-16 database, against C
# SQLite 3.51.0, which stores BINARY text in the order of its UTF-16 bytes
# (#384). Each group of keys sorts differently as UTF-8.
module UTF16IndexSearch
  def self.with_both(encoding : String, list_of_keys : Array(String), & : SQLiteQueryOracle::Connection, Grant::SQLiteEngine::Query::Session ->) : Nil
    directory = File.join(Dir.tempdir, "grant-utf16-#{Random::Secure.hex(6)}")
    FileUtils.mkdir_p(directory)
    path = File.join(directory, "c.db")
    connection = SQLiteQueryOracle::Connection.new(path)
    values = list_of_keys.map { |key| "('#{key}', '#{key}')" }.join(", ")
    ["PRAGMA encoding = '#{encoding}'", "CREATE TABLE t(a TEXT UNIQUE, n TEXT COLLATE NOCASE UNIQUE)", "INSERT INTO t VALUES #{values}",
     "CREATE TABLE w(a TEXT, n TEXT, PRIMARY KEY(a DESC)) WITHOUT ROWID", "INSERT INTO w SELECT * FROM t"].each do |sql|
      error = connection.query(sql).error
      raise "C refused #{sql}: #{error}" if error
    end
    FileUtils.cp(path, File.join(directory, "engine.db"))
    session = SQLiteWriteOracle::Pair.open_session(File.join(directory, "engine.db"))
    yield connection, session
  ensure
    session.try &.database.close
    connection.try &.close
    FileUtils.rm_rf(directory) if directory
  end

  def self.check(description : String, encoding : String, list_of_keys : Array(String)) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      with_both(encoding, list_of_keys) do |connection, session|
        statements = list_of_keys.flat_map do |key|
          ["SELECT rowid FROM t WHERE a = '#{key}'", "SELECT rowid FROM t WHERE n = '#{key}'", "SELECT n FROM w WHERE a = '#{key}'",
           "UPDATE t SET n = n || '2' WHERE a = '#{key}'", "DELETE FROM w WHERE a = '#{key}'"]
        end
        (statements + ["SELECT count(*) FROM t WHERE n LIKE '%2'", "SELECT count(*) FROM w"]).each do |sql|
          expected = connection.query(sql)
          actual = SQLiteQueryOracle.engine_query(session, sql)
          {sql, actual.error, actual.list_of_rows}.should eq({sql, expected.error, expected.list_of_rows})
        end
        connection.query("SELECT count(*) FROM w").list_of_rows.should eq([[0_i64]])
      end
    end
  end
end

describe "A search for one text key in a UTF-16 database, against C SQLite 3.51.0 (#384)" do
  UTF16IndexSearch.check("finds every key at U+00FF and U+0100 in UTF-16le", "UTF-16le", ["A", "Z", "\u{FE}", "\u{FF}", "\u{100}", "\u{101}", "\u{100}Z", "Z\u{100}"])
  UTF16IndexSearch.check("finds every key at U+00FF and U+0100 in UTF-16be", "UTF-16be", ["A", "Z", "\u{FE}", "\u{FF}", "\u{100}", "\u{101}", "\u{100}Z", "Z\u{100}"])
  surrogates = ["A", "\u{D7FF}", "\u{E000}", "\u{FF21}", "\u{FFFD}", "\u{10000}", "\u{1F600}", "\u{10FFFF}"]
  UTF16IndexSearch.check("finds every key around the surrogate range in UTF-16le", "UTF-16le", surrogates)
  UTF16IndexSearch.check("finds every key around the surrogate range in UTF-16be", "UTF-16be", surrogates)
  UTF16IndexSearch.check("finds every key in UTF-8", "UTF-8", surrogates)
end
