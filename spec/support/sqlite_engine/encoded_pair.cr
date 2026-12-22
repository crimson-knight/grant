require "spec"
require "file_utils"
require "./reference_library"
require "./write_oracle"

# One database of a given text encoding, on C SQLite 3.51.0 and on the engine,
# and statements that must answer alike on both. A spec's module extends it.
module EncodedPair
  # A database of *encoding* that C built from *list_of_statements*, on C and
  # on the engine, each on its own copy.
  def with_both(encoding : String, list_of_statements : Array(String),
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
  def same(differences : Array(Difference), connection : SQLiteQueryOracle::Connection, session : Grant::SQLiteEngine::Query::Session, sql : String) : Nil
    expected = connection.query(sql)
    actual = SQLiteQueryOracle.engine_query(session, sql)
    return if actual.error == expected.error && actual.list_of_rows == expected.list_of_rows
    differences << {sql, {expected.error, expected.list_of_rows.inspect}, {actual.error, actual.list_of_rows.inspect}}
  end

  # Registers an example that collects differences and expects none, or a
  # pending one without C.
  def example(description : String, &block : Array(Difference) ->) : Nil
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
end
