require "spec"
require "file_utils"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "./file_check"
require "./reference_library"

{% unless flag?(:win32) %}
  require "c/sys/resource"

  lib LibFileSizeLimit
    fun setrlimit(resource : LibC::Int, limit : LibC::Rlimit*) : LibC::Int
  end
{% end %}

# Lines that a connection with a main and an attached file runs, beside other
# connections to each file, on C SQLite and on Grant's engine, each engine on
# files of its own.
module TwoFileScenarios
  alias Engine = Grant::SQLite3::Engine

  # The PRAGMA journal_mode of each file.
  record JournalModes, main : String, aux : String do
    def to_s(io : IO) : Nil
      io << "main " << main << ", aux " << aux
    end
  end

  # Each file starts with the row 10 in `t`, and `scratch` is a TEMP table.
  SETUP = {"CREATE TABLE t(a, filler)", "CREATE INDEX i ON t(a)", "INSERT INTO t(a) VALUES (10)"}

  # The files of one engine and the connections to them.
  class Files
    @paths : Hash(String, String)
    @connection : Engine::Database
    # The connections of `hold`, by file.
    @holders = {} of String => Engine::Database
    @open_statement : Engine::PreparedStatement? = nil
    # The statements of `keep`, by name.
    @kept = {} of String => Engine::PreparedStatement

    def initialize(@engine : Engine, directory : String, journal_modes : JournalModes, attaches : Bool)
      Dir.mkdir_p(directory)
      @paths = {"main", "aux"}.to_h { |file| {file, File.join(directory, "#{file}.db")} }
      {"main" => journal_modes.main, "aux" => journal_modes.aux}.each do |file, journal_mode|
        with_connection(file) do |connection|
          TwoFileScenarios.run(connection, "PRAGMA journal_mode = #{journal_mode}")
          SETUP.each { |sql| TwoFileScenarios.run(connection, sql).should eq("101 []") }
        end
      end
      @connection = open("main")
      TwoFileScenarios.run(@connection, "ATTACH '#{@paths["aux"]}' AS aux").should eq("101 []") if attaches
      TwoFileScenarios.run(@connection, "CREATE TEMP TABLE scratch(a)").should eq("101 []")
    end

    private def open(file : String) : Engine::Database
      code, connection = @engine.open(@paths[file])
      code.should eq(Engine::OK_CODE)
      connection
    end

    private def with_connection(file : String, & : Engine::Database -> T) : T forall T
      connection = open(file)
      begin
        yield connection
      ensure
        connection.close
      end
    end

    # A line is SQL for the first connection, or a verb, with FILE `main` or
    # `aux`:
    # `FILE: SQL` runs on another connection to that file, closed again;
    # `hold FILE: SQL` on one that stays open until `free`;
    # `step: SQL` reads one row of a statement of the first connection, `next`
    # its next row, and `reset` ends it;
    # `keep NAME: SQL` prepares a statement of the first connection, and
    # `run NAME` reads all of its rows and resets it;
    # `limit: N` makes every write past the first N bytes of a file fail until
    # `unlimited` (macOS and Linux).
    def answer(line : String) : String
      verb, _, rest = line.partition(": ")
      case verb
      when "main", "aux"           then with_connection(verb) { |connection| TwoFileScenarios.run(connection, rest) }
      when "hold main", "hold aux" then hold(verb.lchop("hold "), rest)
      when "free"                  then free
      when "step"                  then step(rest)
      when "next"                  then step_on
      when "reset"                 then reset
      when "limit", "unlimited"    then TwoFileScenarios.limit_file_size(rest.to_u64?)
      when .starts_with?("keep ")  then keep(verb.lchop("keep "), rest)
      when .starts_with?("run ")   then TwoFileScenarios.read_all(@connection, @kept[verb.lchop("run ")])
      else                              TwoFileScenarios.run(@connection, line)
      end
    end

    private def keep(name : String, sql : String) : String
      code, statement = @connection.prepare(sql)
      @kept[name] = statement
      code.to_s
    end

    private def hold(file : String, sql : String) : String
      TwoFileScenarios.run(@holders[file] ||= open(file), sql)
    end

    def free : String
      @holders.each_value(&.close)
      @holders.clear
      ""
    end

    private def step(sql : String) : String
      reset
      code, statement = @connection.prepare(sql)
      return "#{code} #{@connection.error_message}" unless code == Engine::OK_CODE
      @open_statement = statement
      step_on
    end

    private def step_on : String
      return "nothing to step" unless statement = @open_statement
      case code = statement.step
      when Engine::ROW_CODE  then statement.column_text(0)
      when Engine::DONE_CODE then "done"
      else                        "#{code} #{@connection.error_message}"
      end
    end

    private def reset : String
      return "nothing to reset" unless statement = @open_statement
      @open_statement = nil
      code = statement.reset
      message = @connection.error_message
      statement.finalize_statement
      "#{code} #{message}"
    end

    def close : Nil
      TwoFileScenarios.limit_file_size(nil)
      reset
      free
      @kept.each_value(&.finalize_statement)
      @connection.close.should eq(Engine::OK_CODE)
    end

    # What C reads from the files once every connection is closed.
    def expect_stored(main : Enumerable(Int32), aux : Enumerable(Int32)) : Nil
      SQLiteFileCheck.expect_sound(@paths["main"], main)
      SQLiteFileCheck.expect_sound(@paths["aux"], aux)
    end
  end

  # The result code, the message of an error and the rows of *sql*.
  def self.run(connection : Engine::Database, sql : String) : String
    code, statement = connection.prepare(sql)
    answer = code == Engine::OK_CODE ? read_all(connection, statement) : "#{code} #{connection.error_message} []"
    statement.finalize_statement
    answer
  end

  # The same of a prepared *statement*, which is reset.
  def self.read_all(connection : Engine::Database, statement : Engine::PreparedStatement) : String
    list_of_rows = [] of String
    while (code = statement.step) == Engine::ROW_CODE
      list_of_rows << (0...statement.column_count).join('|') { |column| statement.column_text(column) }
    end
    message = code == Engine::DONE_CODE ? "" : "#{connection.error_message} "
    statement.reset
    "#{code} #{message}#{list_of_rows}"
  end

  # RLIMIT_FSIZE, 1 on macOS and Linux: once its signal is ignored, a write
  # past *bytes* fails with EFBIG. nil ends the limit.
  def self.limit_file_size(bytes : UInt64?) : String
    {% unless flag?(:win32) %}
      Signal::XFSZ.ignore
      LibC.getrlimit(1, out limit)
      limit.rlim_cur = bytes || limit.rlim_max
      LibFileSizeLimit.setrlimit(1, pointerof(limit)).should eq(0)
    {% end %}
    ""
  end

  # Yields the files of *engine*, which hold the rows *main* and *aux* once
  # the block has ended and every connection is closed.
  def self.with_files(engine : Engine, journal_modes : JournalModes, main : Enumerable(Int32), aux : Enumerable(Int32), attaches : Bool = true, & : Files -> T) : T forall T
    folder = File.tempname("grant_two_files")
    begin
      files = Files.new(engine, folder, journal_modes, attaches)
      result = begin
        yield files
      ensure
        files.close
      end
      files.expect_stored(main, aux)
      result
    ensure
      FileUtils.rm_rf(folder)
    end
  end

  # The answers of *engine* to *list_of_lines*, after which its files hold the
  # rows *main* and *aux*.
  def self.answers(engine : Engine, list_of_lines : Array(String), journal_modes : JournalModes, main : Enumerable(Int32), aux : Enumerable(Int32), attaches : Bool = true) : Array(String)
    with_files(engine, journal_modes, main, aux, attaches) do |files|
      list_of_lines.map { |line| "#{line} -> #{files.answer(line)}" }
    end
  end

  # An example: both engines answer *list_of_lines* alike and store the rows
  # *main* and *aux*.
  def self.matches_c(description : String, list_of_lines : Array(String), journal_modes : JournalModes, main : Enumerable(Int32), aux : Enumerable(Int32), attaches : Bool = true) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      list_of_c_answers = answers(Engine::LibSQLite3Engine.new, list_of_lines, journal_modes, main, aux, attaches)
      answers(Engine::GrantEngine.new, list_of_lines, journal_modes, main, aux, attaches).should eq(list_of_c_answers)
    end
  end
end
