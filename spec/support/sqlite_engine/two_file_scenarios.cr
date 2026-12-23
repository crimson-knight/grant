require "spec"
require "file_utils"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "./reference_library"

{% unless flag?(:win32) %}
  require "c/sys/resource"

  lib LibFileSizeLimit
    fun setrlimit(resource : LibC::Int, limit : LibC::Rlimit*) : LibC::Int
  end
{% end %}

# Lines of SQL that two connections run on a main and an attached file, on C
# SQLite and on Grant's engine, each on files of its own.
module TwoFileScenarios
  alias Engine = Grant::SQLite3::Engine

  # What Grant adds to the message of a COMMIT that failed after some files
  # became permanent.
  STORED = / \(COMMIT stored .*\)$/
  # SQLITE_BUSY_SNAPSHOT.
  BUSY_SNAPSHOT = 517

  # A line is SQL for the first connection, or, with FILE `main` or `aux`:
  # `FILE: SQL` for a second connection to that file that closes again,
  # `hold FILE: SQL` for one that stays open until `free`, for the
  # next `hold` too. `attach: NAME` attaches the file `aux` again. `step: SQL`
  # reads one row of a statement that stays open until `reset`. `prepare: SQL`
  # prepares a statement that `run` runs to its end, again and again. `limit: N`
  # makes every write past the first N bytes of a file fail until `unlimited`.
  def self.outcome(engine : Engine, directory : String, list_of_lines : Array(String)) : Array(String)
    FileUtils.mkdir_p(directory)
    files = {"main" => File.join(directory, "main.db"), "aux" => File.join(directory, "aux.db")}
    _, database = engine.open(files["main"])
    run(database, "ATTACH '#{files["aux"]}' AS aux")
    open_read = nil.as(Engine::PreparedStatement?)
    holder = nil.as(Engine::Database?)
    prepared = nil.as(Engine::PreparedStatement?)
    answers = list_of_lines.map do |line|
      verb, _, sql = line.partition(": ")
      case verb
      when "main", "aux"
        _, second = engine.open(files[verb])
        answer = run(second, sql)
        second.close
        "#{line} -> #{answer}"
      when "hold main", "hold aux"
        second = holder ||= engine.open(files[verb.lchop("hold ")])[1]
        "#{line} -> #{run(second, sql)}"
      when "attach"
        "#{line} -> #{run(database, "ATTACH '#{files["aux"]}' AS #{sql}")}"
      when "free"
        holder.try(&.close)
        holder = nil
        line
      when "step"
        _, statement = database.prepare(sql)
        open_read = statement
        "#{line} -> #{statement.step}"
      when "prepare"
        code, statement = database.prepare(sql)
        prepared = code == Engine::OK_CODE ? statement : nil
        "#{line} -> #{code} #{database.error_message}"
      when "run"
        answer = prepared.try { |statement| rows_of(database, code: Engine::OK_CODE, statement: statement) }
        prepared.try(&.reset)
        "#{line} -> #{answer}"
      when "limit"
        limit_file_size(sql.to_u64)
        line
      when "unlimited"
        limit_file_size(nil)
        line
      when "reset" then "#{line} -> #{open_read.try(&.reset)}"
      else              "#{line} -> #{run(database, line)}"
      end
    end
    open_read.try(&.finalize_statement)
    prepared.try(&.finalize_statement)
    holder.try(&.close)
    database.close
    answers + files.values.flat_map { |file| contents_of(file) }
  end

  # RLIMIT_FSIZE, 1 on macOS and Linux: a write past it fails with EFBIG once
  # its signal is ignored.
  def self.limit_file_size(bytes : UInt64?) : Nil
    {% unless flag?(:win32) %}
      Signal::XFSZ.ignore
      LibC.getrlimit(1, out limit)
      limit.rlim_cur = bytes || limit.rlim_max
      LibFileSizeLimit.setrlimit(1, pointerof(limit))
    {% end %}
  end

  # What C reads from *file* once every connection is closed.
  private def self.contents_of(file : String) : Array(String)
    _, reader = Engine::LibSQLite3Engine.new.open(file)
    contents = {"PRAGMA integrity_check", "SELECT name FROM sqlite_schema ORDER BY name", "SELECT * FROM t"}.map { |sql| "#{File.basename(file)}: #{sql} -> #{run(reader, sql)}" }
    reader.close
    contents.to_a
  end

  # The result code, message and rows of *sql*.
  def self.run(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    answer = rows_of(database, code, statement)
    statement.finalize_statement
    answer
  end

  # The result code, message and rows of *statement*, prepared with *code*.
  private def self.rows_of(database : Engine::Database, code : Int32, statement : Engine::PreparedStatement) : String
    rows = [] of String
    if code == Engine::OK_CODE
      while (code = statement.step) == Engine::ROW_CODE
        rows << (0...statement.column_count).join('|') { |column| statement.column_type(column).null? ? "NULL" : statement.column_text(column) }
      end
    end
    message = code == Engine::DONE_CODE ? "" : "#{database.error_message.sub(STORED, "")}#{" (snapshot)" if database.extended_error_code == BUSY_SNAPSHOT}"
    "#{code} #{message} #{rows}"
  end

  # An example that both engines answer *list_of_lines* alike.
  def self.matches_c(description : String, list_of_lines : Array(String)) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      work = File.join(Dir.tempdir, "grant-write-locks-#{Random::Secure.hex(6)}")
      begin
        expected = outcome(Grant::SQLite3::Engine::LibSQLite3Engine.new, File.join(work, "c"), list_of_lines)
        outcome(Grant::SQLite3::Engine::GrantEngine.new, File.join(work, "grant"), list_of_lines).should eq(expected)
      ensure
        FileUtils.rm_rf(work)
      end
    end
  end

  # An example of a known difference: C refuses *sql*, which runs after
  # *list_of_lines*, with *message*, and Grant's engine gives *answer*, its
  # code and message.
  def self.refused_only_by_c(description : String, list_of_lines : Array(String), sql : String, message : String, answer : String) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      work = File.join(Dir.tempdir, "grant-write-locks-#{Random::Secure.hex(6)}")
      begin
        lines = list_of_lines + [sql]
        outcome(Grant::SQLite3::Engine::LibSQLite3Engine.new, File.join(work, "c"), lines)[list_of_lines.size].should eq("#{sql} -> #{Engine::ERROR_CODE} #{message} []")
        outcome(Grant::SQLite3::Engine::GrantEngine.new, File.join(work, "grant"), lines)[list_of_lines.size].should start_with("#{sql} -> #{answer} [")
      ensure
        FileUtils.rm_rf(work)
      end
    end
  end
end
