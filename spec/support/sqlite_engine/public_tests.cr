require "digest/sha256"
require "file_utils"
require "json"
require "yaml"
require "./write_oracle"

# SQLite's own tests, extracted by scripts/sqlite_engine_public_tests_extract.tcl,
# run on C SQLite and on Grant's engine, each on files of its own. After
# every statement the two are compared on the error, the returned rows,
# changes(), last_insert_rowid(), total_changes(), the open transaction, the
# schema and every row of every table, integrity_check and
# foreign_key_check. scripts/sqlite_engine_public_tests.cr is the program.
module SQLitePublicTests
  alias Value = Grant::SQLiteEngine::Value
  alias Outcome = SQLiteQueryOracle::Outcome
  alias StepResult = SQLiteWriteOracle::StepResult
  alias Counters = SQLiteWriteOracle::LibWriteOracle

  enum RecordKind
    Sql
    Open
    Delete
    Close
    DropAllTables
    Omitted
  end

  # How the Tcl command that ran the SQL returns its result: the values of
  # every row, the same with an error caught, each value after its column's
  # name, or the first value alone.
  enum ResultMode
    Exec
    Catch
    Names
    One
  end

  # One line of the extracted suite.
  struct Record
    include JSON::Serializable

    getter file : String
    getter test : String
    getter kind : RecordKind
    getter sql : String = ""
    getter mode : ResultMode = ResultMode::Exec
    getter path : String = ""
    @[JSON::Field(key: "expected_rows")]
    getter list_of_expected_values : Array(String)? = nil
    getter expected_error : String? = nil
    getter list_of_omissions : Hash(String, UInt32) = {} of String => UInt32

    def expects_a_result? : Bool
      !@list_of_expected_values.nil? || !@expected_error.nil?
    end
  end

  enum DifferenceKind
    # The statement's own result: error, rows or counters.
    Result
    # One side has a transaction open and the other has none.
    Transaction
    # The schema or a table's rows, read by each side's own connection.
    Rows
    # The engine's file as C reads it.
    File
    Integrity
    ForeignKeys
    # The engine raised something other than an SQL error.
    Exception
    # The rows written in the .test file, which C returns.
    Expected
  end

  # One difference between C and the engine, found after *sql*.
  struct Difference
    include JSON::Serializable

    getter position : String
    getter kind : DifferenceKind
    getter sql : String
    getter detail : String
    # The statements since the database was opened, the last ones first kept.
    getter list_of_statements : Array(String)

    def initialize(@position : String, @kind : DifferenceKind, @sql : String, @detail : String, @list_of_statements : Array(String))
    end

    # The .test file it was found in.
    def file : String
      @position.partition('/').first
    end

    # Names this difference in the list of known ones. The detail is part of
    # it, so a known difference that changes is a new one.
    def key : String
      "#{@position} #{@kind.to_s.underscore} #{Digest::SHA256.hexdigest(@detail)[0, 10]}"
    end
  end

  # A statement the engine refuses with UnsupportedSQL.
  struct Refusal
    include JSON::Serializable

    getter position : String
    getter construct : String
    getter sql : String
    getter c_error : String?

    def initialize(@position : String, @construct : String, @sql : String, @c_error : String?)
    end
  end

  class Report
    include JSON::Serializable

    getter counts : Hash(String, UInt64) = {} of String => UInt64
    getter list_of_differences : Array(Difference) = [] of Difference
    getter list_of_refusals : Array(Refusal) = [] of Refusal
    # Expected results that C itself does not return here.
    getter list_of_unreproduced_results : Array(String) = [] of String

    def initialize
    end

    def count(name : String, amount : UInt64 = 1_u64) : Nil
      @counts[name] = (@counts[name]? || 0_u64) + amount
    end

    def merge(other : Report) : Nil
      other.counts.each { |name, amount| count(name, amount) }
      @list_of_differences.concat(other.list_of_differences)
      @list_of_refusals.concat(other.list_of_refusals)
      @list_of_unreproduced_results.concat(other.list_of_unreproduced_results)
    end
  end

  # The differences that have an issue and the statements the engine is known
  # to refuse, by construct. Each entry names one statement, so a new cause
  # never passes under an old one's issue.
  struct KnownDifferences
    include YAML::Serializable

    struct Cause
      include YAML::Serializable

      getter issue : UInt32
      getter cause : String
      @[YAML::Field(key: "differences")]
      getter list_of_keys : Array(String)

      def initialize(@issue : UInt32, @cause : String, @list_of_keys : Array(String))
      end
    end

    # A cause that shows in every statement of one form, whose details say
    # nothing about the data: the entry holds how many a file has, so one more
    # is new.
    struct StatementForm
      include YAML::Serializable

      getter issue : UInt32
      getter cause : String
      # What the statement and the detail match, whatever the case.
      getter statement : String
      getter detail : String
      @[YAML::Field(key: "differences")]
      getter amount_by_file : Hash(String, UInt32)

      def initialize(@issue : UInt32, @cause : String, @statement : String, @detail : String, @amount_by_file : Hash(String, UInt32))
      end

      def matches?(difference : Difference) : Bool
        difference.kind.result? && difference.sql.matches?(Regex.new(@statement, :ignore_case)) && difference.detail.matches?(Regex.new(@detail))
      end
    end

    @[YAML::Field(key: "statement_forms")]
    getter list_of_statement_forms : Array(StatementForm) = [] of StatementForm
    @[YAML::Field(key: "causes")]
    getter list_of_causes : Array(Cause)
    @[YAML::Field(key: "refused")]
    getter refused_positions : Hash(String, Array(String))

    def initialize(@list_of_causes : Array(Cause), @refused_positions : Hash(String, Array(String)), @list_of_statement_forms : Array(StatementForm) = [] of StatementForm)
    end

    def issue_of(difference : Difference) : UInt32?
      key = difference.key
      @list_of_causes.find(&.list_of_keys.includes?(key)).try(&.issue) || @list_of_statement_forms.find(&.matches?(difference)).try(&.issue)
    end

    # What a run found that this list does not hold: the lines to print, and
    # none when the run passes.
    def failures(report : Report) : Array(String)
      lines = report.list_of_differences.reject { |difference| issue_of(difference) }.map do |difference|
        "new difference: #{difference.key}\n  #{difference.sql.strip}\n  #{difference.detail}"
      end
      report.list_of_refusals.each do |refusal|
        next if @refused_positions[refusal.construct]?.try(&.includes?(refusal.position))
        lines << "newly refused as unsupported: #{refusal.position}: #{refusal.construct}\n  #{refusal.sql}"
      end
      lines.concat(forms_with_more(report))
      lines
    end

    private def forms_with_more(report : Report) : Array(String)
      lines = [] of String
      listed_alone = @list_of_causes.flat_map(&.list_of_keys).to_set
      @list_of_statement_forms.each do |form|
        found = report.list_of_differences.select { |difference| form.matches?(difference) && !listed_alone.includes?(difference.key) }
        found.group_by(&.file).each do |file, list|
          listed = form.amount_by_file[file]? || 0_u32
          next if list.size <= listed
          lines << "more differences than listed: #{file}: #{list.size}, listed #{listed}: #{form.cause}\n  the last: #{list.last.key}\n  #{list.last.sql.strip}\n  #{list.last.detail}"
        end
      end
      lines
    end

    # Listed differences in *files* that this run did not find.
    def list_of_absent_keys(report : Report, files : Array(String)) : Array({UInt32, String})
      found = report.list_of_differences.map(&.key).to_set
      @list_of_causes.flat_map do |cause|
        absent = cause.list_of_keys.select { |key| files.includes?(key.split('/').first) && !found.includes?(key) }
        absent.map { |key| {cause.issue, key} }
      end
    end
  end

  # random(), randomblob(N) and the suite's own randstr(MIN, MAX), giving both
  # sides the same values: each side counts its own calls, from zero in every
  # statement. A side that calls them more often, or in another order, writes
  # other values and is reported.
  module RepeatableRandom
    # {name, argument count}
    LIST_OF_FUNCTIONS = [{"random", 0}, {"randomblob", 1}, {"randstr", 2}]
    LETTERS           = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"

    @[Link("sqlite3")]
    lib LibFunction
      type Context = Void*
      type Argument = Void*

      fun create_function = sqlite3_create_function_v2(database : SQLiteSQLOracle::LibOracle::Database, name : UInt8*, argument_count : Int32,
                                                       flags : Int32, data : Void*, call : Context, Int32, Argument* ->, step : Void*, final : Void*, destroy : Void*) : Int32
      fun user_data = sqlite3_user_data(context : Context) : Void*
      fun value_int64 = sqlite3_value_int64(value : Argument) : Int64
      fun result_int64 = sqlite3_result_int64(context : Context, value : Int64) : Void
      fun result_text = sqlite3_result_text(context : Context, value : UInt8*, bytes : Int32, destructor : Void*) : Void
      fun result_blob = sqlite3_result_blob(context : Context, value : Void*, bytes : Int32, destructor : Void*) : Void
    end

    UTF8 = 1

    class_property c_calls = 0_u64
    class_property engine_calls = 0_u64

    def self.start_statement(number : UInt64) : Nil
      self.c_calls = number << 32
      self.engine_calls = number << 32
    end

    def self.value(index : Int32, call : UInt64, first : Int64, second : Int64) : Value
      random = Random.new(call)
      case index
      when 0 then random.rand(Int64::MIN..Int64::MAX)
      when 1 then random.random_bytes(first.clamp(1_i64, 1_000_000_i64).to_i32)
      else
        size = random.rand(first.clamp(0_i64, 1_000_000_i64)..{first, second}.max.clamp(0_i64, 1_000_000_i64))
        String.build { |io| size.times { io << LETTERS[random.rand(LETTERS.size)] } }
      end
    end

    def self.register(connection : SQLiteQueryOracle::Connection) : Nil
      LIST_OF_FUNCTIONS.each_with_index do |(name, count), index|
        status = LibFunction.create_function(connection.handle, name, count, UTF8, Pointer(Void).new(index.to_u64), ->(context, argument_count, arguments) {
          first = argument_count > 0 ? LibFunction.value_int64(arguments[0]) : 0_i64
          second = argument_count > 1 ? LibFunction.value_int64(arguments[1]) : 0_i64
          RepeatableRandom.c_calls += 1
          case value = RepeatableRandom.value(LibFunction.user_data(context).address.to_i32, RepeatableRandom.c_calls, first, second)
          when Int64  then LibFunction.result_int64(context, value)
          when String then LibFunction.result_text(context, value, value.bytesize, SQLiteQueryOracle::TRANSIENT)
          when Bytes  then LibFunction.result_blob(context, value.to_unsafe.as(Void*), value.size, SQLiteQueryOracle::TRANSIENT)
          end
        }, nil, nil, nil)
        raise "sqlite3_create_function_v2 #{name}: #{status}" unless status == 0
      end
    end

    def self.register(session : Grant::SQLiteEngine::Query::Session) : Nil
      LIST_OF_FUNCTIONS.each_with_index do |(name, count), index|
        session.register_function(name, count) do |arguments|
          RepeatableRandom.engine_calls += 1
          RepeatableRandom.value(index, RepeatableRandom.engine_calls, arguments[0]?.as?(Int64) || 0_i64, arguments[1]?.as?(Int64) || 0_i64)
        end
      end
    end
  end

  # C's connection and the engine's session on the files of one test: C's
  # under *directory*/c and the engine's under *directory*/engine, with the
  # names the test gives them.
  class Engines
    # Settings a connection keeps that C can report and both sides take.
    LIST_OF_CARRIED_PRAGMAS = %w[
      writable_schema recursive_triggers reverse_unordered_selects legacy_alter_table short_column_names full_column_names
      ignore_check_constraints query_only foreign_keys defer_foreign_keys
    ]
    ROWID_NAMES = %w[rowid _rowid_ oid]
    # One more row than this in a table is an error, never a short read.
    ROW_LIMIT = 1_000_000

    getter connection : SQLiteQueryOracle::Connection
    getter session : Grant::SQLiteEngine::Query::Session
    getter path : String

    @c_total = 0_i64
    @engine_total = 0_i64
    # False from a statement only C ran until both run the next write.
    @changes_in_step = true
    @rowid_in_step = true
    # C's last_insert_rowid() after the last statement compared.
    @c_rowid = 0_i64
    @checked_stamp : String? = nil

    def initialize(@directory : String, @path : String)
      Dir.mkdir_p(File.join(@directory, "c"))
      Dir.mkdir_p(File.join(@directory, "engine"))
      Dir.mkdir_p(File.join(@directory, "copy"))
      @c_prefix = File.realpath(File.join(@directory, "c")) + "/"
      @engine_prefix = File.realpath(File.join(@directory, "engine")) + "/"
      @connection = SQLiteQueryOracle::Connection.new(file_of("c"))
      @session = SQLiteWriteOracle::Pair.open_session(file_of("engine"))
      RepeatableRandom.register(@connection)
      RepeatableRandom.register(@session)
    end

    def close : Nil
      @connection.close
      @session.database.close
    end

    def self.delete(directory : String, path : String) : Nil
      ["c", "engine"].each do |side|
        ["", "-journal", "-wal", "-shm"].each { |suffix| File.delete?(File.join(directory, side, "#{file_name(path)}#{suffix}")) }
      end
    end

    # The file name a test's path gets: one flat folder a side.
    def self.file_name(path : String) : String
      path.lchop("./").gsub(/[^A-Za-z0-9_.-]/, "_")
    end

    def file_of(side : String, path : String = @path) : String
      File.join(@directory, side, Engines.file_name(path))
    end

    def c_step(sql : String) : StepResult
      outcome = @connection.query(own_files(sql, "c"))
      total = Counters.total_changes64(@connection.handle)
      delta = total - @c_total
      @c_total = total
      StepResult.new(outcome, Counters.changes64(@connection.handle), Counters.last_insert_rowid(@connection.handle), delta)
    end

    # Raises the engine's UnsupportedSQL.
    def engine_step(sql : String) : StepResult
      outcome = engine_query(own_files(sql, "engine"))
      delta = @session.total_changes - @engine_total
      @engine_total = @session.total_changes
      StepResult.new(outcome, @session.changes, @session.last_insert_rowid, delta)
    end

    private def engine_query(sql : String, row_limit : Int32 = 100_000) : Outcome
      @session.begin_statement_read
      begin
        SQLiteQueryOracle.engine_query(@session, sql, row_limit: row_limit)
      ensure
        @session.end_statement_read
      end
    end

    def c_autocommit? : Bool
      Counters.get_autocommit(@connection.handle) != 0
    end

    def engine_autocommit? : Bool
      !@session.in_transaction?
    end

    # The difference between two results of *sql*, or nil.
    def result_difference(sql : String, expected : StepResult, actual : StepResult) : String?
      expected = with_neutral_paths(expected, sql)
      actual = with_neutral_paths(actual, sql)
      word = Engines.first_word(sql)
      if expected.outcome.error.nil? && actual.outcome.error.nil?
        @changes_in_step = true if word.in?("INSERT", "REPLACE", "UPDATE", "DELETE")
        # An INSERT into a table without rowid leaves the value as it was.
        set_by_c = expected.last_insert_rowid != @c_rowid || expected.last_insert_rowid == actual.last_insert_rowid
        @rowid_in_step = true if word.in?("INSERT", "REPLACE") && set_by_c
      end
      @c_rowid = expected.last_insert_rowid
      found = SQLiteWriteOracle::Pair.difference(expected, actual, Engines.ordered?(sql), @changes_in_step, @rowid_in_step)
      if found
        # The counter stays wrong until the next write: once is enough.
        @changes_in_step = false if expected.changes != actual.changes
        @rowid_in_step = false if expected.last_insert_rowid != actual.last_insert_rowid
      end
      found
    end

    # True when both return the same rows, in another order where the
    # statement asks for none.
    def order_differs?(expected : StepResult, actual : StepResult) : Bool
      return false if expected.outcome.error || actual.outcome.error
      expected.outcome.list_of_rows.map { |row| SQLiteQueryOracle.row_token(row) } !=
        actual.outcome.list_of_rows.map { |row| SQLiteQueryOracle.row_token(row) }
    end

    # What differs between the two databases now, by kind.
    def state_differences : Array({DifferenceKind, String})
      found = [] of {DifferenceKind, String}
      if c_autocommit? != engine_autocommit?
        found << {DifferenceKind::Transaction, "transaction open: C #{!c_autocommit?}, engine #{!engine_autocommit?}"}
        return found
      end
      # Reading a table outside a transaction ends defer_foreign_keys, as any
      # statement does that commits. The reads here must leave no trace.
      deferred = c_autocommit? && c_value("PRAGMA defer_foreign_keys") == 1_i64
      rows_difference.try { |detail| found << {DifferenceKind::Rows, detail} }
      if c_autocommit?
        found.concat(file_differences)
      else
        checks_inside_a_transaction(found)
      end
      if deferred
        @connection.query("PRAGMA defer_foreign_keys = ON")
        engine_query("PRAGMA defer_foreign_keys = ON")
      end
      found
    end

    # The schema and every table's rows, each side reading its own through
    # its own connection, so uncommitted and TEMP rows are seen too.
    private def rows_difference : String?
      list_of_schemas = @connection.query("PRAGMA database_list").list_of_rows.map(&.[1].as(String))
      list_of_schemas << "temp" unless list_of_schemas.includes?("temp")
      list_of_schemas.each do |schema|
        master = schema == "temp" ? "sqlite_temp_master" : "#{Engines.quoted(schema)}.sqlite_master"
        if found = query_difference("schema of #{schema}", "SELECT type, name, tbl_name, sql FROM #{master}")
          return found
        end
        each_table_query(schema, master) do |table, sql|
          if found = query_difference("rows of #{schema}.#{table}", sql)
            return found
          end
        end
      end
      nil
    end

    # Yields each table's name and the query that reads its rows from the
    # table itself, never from an index.
    private def each_table_query(schema : String, master : String, & : String, String ->) : Nil
      without_rowid = @connection.query("SELECT name FROM pragma_table_list WHERE schema = '#{schema.gsub('\'', "''")}' AND wr = 1").list_of_rows.map(&.first)
      @connection.query("SELECT name, sql FROM #{master} WHERE type = 'table'").list_of_rows.each do |row|
        table = row[0].as(String)
        next if row[1].as?(String).try(&.matches?(/\A\s*CREATE\s+VIRTUAL/i))
        source = "#{Engines.quoted(schema)}.#{Engines.quoted(table)}"
        if without_rowid.includes?(table)
          yield table, "SELECT * FROM #{source} NOT INDEXED"
        else
          columns = @connection.query("SELECT * FROM #{source} LIMIT 0").list_of_column_names.map(&.downcase)
          rowid = ROWID_NAMES.find { |name| !columns.includes?(name) }
          yield table, "SELECT #{rowid ? "#{rowid}, " : ""}* FROM #{source} NOT INDEXED"
        end
      end
    end

    private def query_difference(what : String, sql : String) : String?
      actual = begin
        engine_query(sql, ROW_LIMIT + 1)
      rescue error
        # Whatever class it is: an engine that raises has not read the table.
        return "#{what}: the engine cannot read it: #{error.message}"
      end
      Engines.outcome_difference(what, @connection.query(sql, row_limit: ROW_LIMIT + 1), actual)
    end

    # The first row one side holds and the other does not, or nil. Two reads
    # that fail alike are a difference too: nothing was compared.
    def self.outcome_difference(what : String, expected : Outcome, actual : Outcome) : String?
      if expected.error || actual.error
        return "#{what}: could not be read: C #{expected.error.inspect}, engine #{actual.error.inspect}"
      end
      if expected.list_of_rows.size > ROW_LIMIT || actual.list_of_rows.size > ROW_LIMIT
        return "#{what}: more than #{ROW_LIMIT} rows"
      end
      return if same_rows?(expected.list_of_rows, actual.list_of_rows)
      left = expected.list_of_rows.map { |row| SQLiteQueryOracle.row_token(row) }.sort!
      right = actual.list_of_rows.map { |row| SQLiteQueryOracle.row_token(row) }.sort!
      return if left == right
      "#{what}: C has #{left.size} rows, engine #{right.size}; only C: #{lines_missing(left, right)}; only engine: #{lines_missing(right, left)}"
    end

    # True when both hold the same values of the same types in the same
    # order: the usual case, found without a text for every row.
    private def self.same_rows?(left : Array(Array(Value)), right : Array(Array(Value))) : Bool
      return false unless left.size == right.size
      left.each_with_index do |row, index|
        other = right.unsafe_fetch(index)
        return false unless row.size == other.size
        row.each_with_index { |value, column| return false unless same_value?(value, other.unsafe_fetch(column)) }
      end
      true
    end

    private def self.same_value?(left : Value, right : Value) : Bool
      if left.is_a?(Float64)
        return right.is_a?(Float64) && left.unsafe_as(UInt64) == right.unsafe_as(UInt64)
      end
      return right.is_a?(Int64) && left == right if left.is_a?(Int64)
      return right.is_a?(String) && left == right if left.is_a?(String)
      return right.is_a?(Bytes) && left == right if left.is_a?(Bytes)
      right.nil?
    end

    # The first lines of *lines* that *others* lacks, counting repeats.
    private def self.lines_missing(lines : Array(String), others : Array(String)) : String
      remaining = others.tally
      missing = lines.select do |line|
        left = remaining[line]? || 0
        remaining[line] = left - 1
        left <= 0
      end
      missing.empty? ? "none" : missing.first(3).map { |line| line[0, 200] }.join(" / ")
    end

    # integrity_check and foreign_key_check inside a transaction, where no
    # other connection can read the engine's rows yet: each side checks its own.
    private def checks_inside_a_transaction(found : Array({DifferenceKind, String})) : Nil
      query_difference("integrity_check in a transaction", "PRAGMA integrity_check").try { |detail| found << {DifferenceKind::Integrity, detail} }
      expected = @connection.query("PRAGMA foreign_key_check")
      actual = engine_query("PRAGMA foreign_key_check")
      # A broken foreign key definition is an error on both sides.
      return if expected.error && expected.error == actual.error
      Engines.outcome_difference("foreign_key_check in a transaction", expected, actual).try { |detail| found << {DifferenceKind::ForeignKeys, detail} }
    end

    # The two main files as C reads them. C opens copies: closing a file in
    # this process would drop the locks the engine holds on it. A file that
    # has not changed since its last check is not read again.
    def file_differences : Array({DifferenceKind, String})
      found = [] of {DifferenceKind, String}
      stamp = String.build { |io| {"c", "engine"}.each { |side| file_stamp(io, side) } }
      return found if stamp == @checked_stamp
      # Both files through new connections: a schema loaded from the file can
      # list its tables in another order than one built statement by statement.
      list_of_readers = ["c", "engine"].map do |side|
        copy = file_of("copy", "#{side}.db")
        copy_file(file_of(side), copy)
        SQLiteQueryOracle::Connection.new(copy)
      end
      c_reader, reader = list_of_readers
      begin
        {DifferenceKind::Integrity => "integrity_check", DifferenceKind::ForeignKeys => "foreign_key_check"}.each do |kind, pragma|
          expected = c_reader.query("PRAGMA main.#{pragma}")
          actual = reader.query("PRAGMA main.#{pragma}")
          next if expected.error && expected.error == actual.error
          Engines.outcome_difference("#{pragma} of the file", expected, actual).try { |detail| found << {kind, detail} }
        end
        file_rows_difference(reader).try { |detail| found << {DifferenceKind::File, detail} }
      ensure
        list_of_readers.each(&.close)
      end
      @checked_stamp = found.empty? ? stamp : nil
      found
    end

    private def file_rows_difference(reader : SQLiteQueryOracle::Connection) : String?
      sql = "SELECT type, name, tbl_name, sql FROM main.sqlite_master"
      if found = Engines.outcome_difference("schema in the file", @connection.query(sql), reader.query(sql))
        return found
      end
      each_table_query("main", "main.sqlite_master") do |table, query|
        expected = @connection.query(query, row_limit: ROW_LIMIT + 1)
        if found = Engines.outcome_difference("rows of #{table} in the file", expected, reader.query(query, row_limit: ROW_LIMIT + 1))
          return found
        end
      end
      nil
    end

    private def file_stamp(io : IO, side : String) : Nil
      ["", "-wal"].each do |suffix|
        if info = File.info?(file_of(side) + suffix)
          io << info.size << ' ' << info.modification_time.to_unix_ns << ' '
        end
      end
    end

    private def copy_file(source : String, target : String) : Nil
      ["", "-wal", "-shm", "-journal"].each { |suffix| File.delete?(target + suffix) }
      ["", "-wal"].each { |suffix| FileUtils.cp(source + suffix, target + suffix) if File.exists?(source + suffix) }
    end

    # Gives the engine C's state after a statement only C ran, or after a
    # difference, so that the next statement starts from the same rows.
    # Returns what cannot be carried over, or nil. C must be outside a
    # transaction.
    def copy_c_to_engine : String?
      begin
        @session.database.close
      rescue Grant::SQLiteEngine::Error
        # The files are replaced below, whatever state they were in.
      end
      list_of_databases = @connection.query("PRAGMA database_list").list_of_rows
      list_of_databases.each do |row|
        file = row[2].as?(String) || ""
        next if file.empty?
        target = @engine_prefix + File.basename(file)
        File.delete?("#{target}-journal")
        copy_file(file, target)
      end
      @session = SQLiteWriteOracle::Pair.open_session(file_of("engine"))
      RepeatableRandom.register(@session)
      @engine_total = 0_i64
      @changes_in_step = false
      @rowid_in_step = false
      @checked_stamp = nil
      list_of_databases.each do |row|
        name = row[1].as(String)
        next if name.in?("main", "temp")
        file = row[2].as?(String) || ""
        if file.empty?
          # A database in memory becomes a file on the engine's side.
          file = "memory-#{name.gsub(/\W/, "_")}.db"
          File.delete?(@engine_prefix + file)
          written = @connection.query("VACUUM #{Engines.quoted(name)} INTO '#{@engine_prefix}#{file}'")
          return "an attached database in memory: #{written.error}" unless written.error.in?(nil, "not an error")
        end
        attached = engine_query("ATTACH '#{@engine_prefix}#{File.basename(file)}' AS #{Engines.quoted(name)}")
        return "ATTACH: #{attached.error}" if attached.error
      end
      problem = copy_temporary_objects
      LIST_OF_CARRIED_PRAGMAS.each do |pragma|
        value = c_value("PRAGMA #{pragma}")
        engine_query("PRAGMA #{pragma} = #{value}") if value.is_a?(Int64)
      end
      @engine_total = @session.total_changes
      problem
    rescue error : Grant::SQLiteEngine::Error
      "#{error.class}: #{error.message}"
    end

    # Creates C's TEMP objects in the engine's new session.
    private def copy_temporary_objects : String?
      objects = @connection.query("SELECT type, name, sql FROM sqlite_temp_master WHERE sql IS NOT NULL ORDER BY type = 'trigger', rowid").list_of_rows
      objects.each do |row|
        name = row[1].as(String)
        return "a TEMP #{name}" if name.starts_with?("sqlite_")
        created = engine_query(row[2].as(String).sub(/\ACREATE\s+/i, "CREATE TEMP "))
        return "a TEMP object: #{created.error}" if created.error
        next unless row[0] == "table"
        rows = @connection.query("SELECT rowid, * FROM temp.#{Engines.quoted(name)}")
        list = [Engines.quoted("rowid")]
        if rows.error
          # A table without rowid.
          rows = @connection.query("SELECT * FROM temp.#{Engines.quoted(name)}")
          return "a TEMP table: #{rows.error}" if rows.error
          list.clear
        end
        list.concat(rows.list_of_column_names[list.size..].map { |column| Engines.quoted(column) })
        rows.list_of_rows.each do |values|
          marks = Array.new(values.size, "?").join(", ")
          inserted = SQLiteQueryOracle.engine_query(@session, "INSERT INTO temp.#{Engines.quoted(name)}(#{list.join(", ")}) VALUES (#{marks})", values)
          return "a TEMP row: #{inserted.error}" if inserted.error
        end
      end
      nil
    end

    private def c_value(sql : String) : Value
      @connection.query(sql).list_of_rows.first?.try(&.first?)
    end

    # The files a statement names, in the side's own folder.
    private def own_files(sql : String, side : String) : String
      pattern = case Engines.first_word(sql)
                when "ATTACH" then /\A((?:\s|--[^\n]*\n)*ATTACH\s+(?:DATABASE\s+)?)(?:'([^']+)'|"([^"]+)")/i
                when "VACUUM" then /\A(\s*VACUUM\s+(?:\w+\s+)?INTO\s+)(?:'([^']+)'|"([^"]+)")/i
                else               return sql
                end
      sql.sub(pattern) do |text, match|
        path = match[2]? || match[3]
        next text if path == ":memory:"
        "#{match[1]}'#{file_of(side, path)}'"
      end
    end

    # The two sides' folders, in rows and messages, by one name; and
    # EXPLAIN QUERY PLAN's third column, an address C documents as unused.
    private def with_neutral_paths(result : StepResult, sql : String) : StepResult
      outcome = result.outcome
      plan = sql.matches?(/\A\s*EXPLAIN\s+QUERY\s+PLAN\b/i)
      rows = outcome.list_of_rows.map do |row|
        row.map_with_index do |value, index|
          next 0_i64.as(Value) if plan && index == 2
          value.is_a?(String) ? neutral(value).as(Value) : value
        end
      end
      result.copy_with(outcome: outcome.copy_with(list_of_rows: rows, error: outcome.error.try { |text| neutral(text) }))
    end

    private def neutral(text : String) : String
      text.gsub(@c_prefix, "/").gsub(@engine_prefix, "/").gsub(File.join(@directory, "c/"), "/").gsub(File.join(@directory, "engine/"), "/")
    end

    def self.quoted(name : String) : String
      %("#{name.gsub('"', "\"\"")}")
    end

    def self.first_word(sql : String) : String
      text = sql.lstrip
      while text.starts_with?("--")
        text = (text.split('\n', 2)[1]? || "").lstrip
      end
      text[/\A\w+/]?.try(&.upcase) || ""
    end

    def self.ordered?(sql : String) : Bool
      sql.matches?(/\bORDER\s+BY\b/i) || first_word(sql).in?("INSERT", "REPLACE", "PRAGMA")
    end
  end

  # Runs the records of one .test file in order.
  class FileRun
    # PRAGMA count_changes, which SQLite deprecates and the engine ignores
    # (#406), makes each write return its count as a row of this name.
    COUNT_CHANGES_COLUMNS = {["rows inserted"], ["rows updated"], ["rows deleted"]}
    # What the clock returns cannot be compared.
    CLOCK = /\bcurrent_(?:time|date|timestamp)\b|'now'/i

    STATEMENTS_KEPT = 60

    @engines : Engines? = nil
    @position = ""
    @statement_number = 0_u64
    @list_of_statements = [] of String
    # Why the engine is not run now: until C's transaction ends, or until
    # the test opens a database again.
    @waits_for_commit : String? = nil
    @waits_for_open : String? = nil

    # *list_of_fatal_positions* are the statements that ended this process
    # before. *current_position* is told which statement the engine runs next.
    def initialize(@directory : String, @report : Report, @list_of_fatal_positions : Array(String) = [] of String,
                   @current_position : File? = nil)
    end

    def run(records : Array(Record)) : Nil
      records.each_with_index { |record, index| run_record(record, index + 1) }
    ensure
      close
      FileUtils.rm_rf(@directory)
    end

    private def run_record(record : Record, number : Int32) : Nil
      @position = "#{record.file}/#{record.test}##{number}"
      case record.kind
      in .sql?             then run_block(record)
      in .open?            then open(record.path)
      in .delete?          then delete(record.path)
      in .close?           then close
      in .drop_all_tables? then drop_all_tables
      in .omitted?         then record.list_of_omissions.each { |reason, amount| @report.count("omitted by the extraction: #{reason}", amount.to_u64) }
      end
    end

    private def close : Nil
      @engines.try(&.close)
    rescue error : Grant::SQLiteEngine::Error
      add(DifferenceKind::Exception, "(close)", "#{error.class}: #{error.message}")
    ensure
      @engines = nil
    end

    private def open(path : String) : Engines
      close
      if path.empty? || path == ":memory:"
        path = "memory.db"
        Engines.delete(@directory, path)
      end
      @waits_for_commit = nil
      @waits_for_open = nil
      @list_of_statements.clear
      @engines = Engines.new(@directory, path)
    end

    # The suite deletes a file after closing it. A test that deletes the
    # file under its open connection gets a new one.
    private def delete(path : String) : Nil
      if (engines = @engines) && Engines.file_name(engines.path) == Engines.file_name(path)
        close
        Engines.delete(@directory, path)
        open(path)
      else
        Engines.delete(@directory, path)
      end
    end

    # tester.tcl's drop_all_tables, statement by statement on both sides.
    private def drop_all_tables : Nil
      engines = @engines || open("test.db")
      setting = engines.connection.query("PRAGMA foreign_keys").list_of_rows.first?.try(&.first?)
      step(engines, "PRAGMA foreign_keys = OFF", 0)
      number = 0
      ["sqlite_temp_master", "main.sqlite_master"].each do |master|
        engines.connection.query("SELECT type, name FROM #{master} WHERE type IN ('table', 'view') AND name NOT LIKE 'sqliteX_%' ESCAPE 'X'").list_of_rows.each do |row|
          step(engines, "DROP #{row[0]} #{Engines.quoted(row[1].as(String))}", number += 1)
        end
      end
      step(engines, "PRAGMA foreign_keys = #{setting}", number + 1)
    end

    # A block ends at its first error in C, as sqlite3_exec and the Tcl
    # interface end it.
    private def run_block(record : Record) : Nil
      engines = @engines || open("test.db")
      @report.count("SQL blocks")
      list_of_c_results = [] of StepResult
      list_of_engine_results = [] of StepResult?
      skipped = false
      statements = SQLiteSQLOracle.split_statements(record.sql).reject { |sql| comment_only?(sql) }
      statements.each_with_index do |sql, index|
        expected, actual = step(engines, sql, index + 1)
        unless expected
          skipped = true
          next
        end
        list_of_c_results << expected
        list_of_engine_results << actual
        if expected.outcome.error
          @report.count("statements after an error in their block, not run", (statements.size - index - 1).to_u64)
          break
        end
      end
      return unless record.expects_a_result?
      if skipped
        @report.count("expected results")
        @report.count("expected results the engine was not run for")
      else
        check_expected(record, list_of_c_results, list_of_engine_results)
      end
    end

    private def comment_only?(sql : String) : Bool
      Grant::SQLiteEngine::SQL::Tokenizer.new(sql).next_token.kind.end_of_input?
    end

    # Runs one statement on both and compares everything. Returns both
    # results: the engine's is nil when it did not run or refused the
    # statement, and both are when C was not given it either.
    private def step(engines : Engines, sql : String, number : Int32) : {StepResult?, StepResult?}
      @report.count("statements")
      @statement_number += 1
      RepeatableRandom.start_statement(@statement_number)
      position = "#{@position}.#{number}"
      if reason = @waits_for_open || @waits_for_commit
        note(sql)
        expected = engines.c_step(sql)
        @report.count("statements not compared: #{reason}")
        synchronize(engines, reason) if @waits_for_open.nil? && engines.c_autocommit?
        return {expected, nil}
      end
      if sql.matches?(CLOCK)
        note(sql)
        expected = engines.c_step(sql)
        @report.count("statements not compared: clock values")
        synchronize(engines, "after clock values in the same transaction")
        return {expected, nil}
      end
      return ended_the_process(engines, sql, position) if @list_of_fatal_positions.includes?(position)
      mark(position)
      # The engine goes first: what it refuses in a state that could not be
      # copied to it afterward, C is not given either.
      problem = nil.as(Exception?)
      actual = begin
        engines.engine_step(sql)
      rescue error : Grant::SQLiteEngine::UnsupportedSQL
        return refused(engines, sql, position, error.construct)
      rescue error
        problem = error
        nil
      end
      note(sql)
      expected = engines.c_step(sql)
      if actual
        if only_c_counts_changes?(sql, expected, actual)
          @report.count("writes where only C returns the row of PRAGMA count_changes (#406)")
          # Everything else is compared; the .test file's result holds the row.
          without_row = expected.copy_with(outcome: expected.outcome.copy_with(list_of_column_names: [] of String, list_of_rows: [] of Array(Value)))
          compare(engines, sql, position, without_row, actual)
          return {expected, actual.copy_with(outcome: expected.outcome)}
        end
        if only_c_names_a_column_of_alter?(sql, expected, actual)
          @report.count("ALTER TABLE ADD COLUMN where only C names a result column of its own check")
          expected = expected.copy_with(outcome: expected.outcome.copy_with(list_of_column_names: [] of String))
        end
        compare(engines, sql, position, expected, actual)
      else
        @report.count("statements compared")
        @report.count("statements differing from C")
        add(DifferenceKind::Exception, sql, "C #{expected.outcome.error || "ok"}, engine raised #{problem.class}: #{problem.try(&.message)}", position)
        synchronize(engines, "after a difference in the same transaction")
      end
      {expected, actual}
    end

    private def mark(position : String) : Nil
      return unless file = @current_position
      file.pos = 0
      file.truncate
      file.print(position)
      file.flush
    end

    # C runs the statement and the engine gets its files, so that the rest of
    # the file is compared.
    private def ended_the_process(engines : Engines, sql : String, position : String) : {StepResult?, StepResult?}
      note(sql)
      expected = engines.c_step(sql)
      @report.count("statements compared")
      @report.count("statements differing from C")
      add(DifferenceKind::Exception, sql, "C #{expected.outcome.error || "ok"}, the engine ended the process", position)
      synchronize(engines, "after a difference in the same transaction")
      {expected, nil}
    end

    private def only_c_counts_changes?(sql : String, expected : StepResult, actual : StepResult) : Bool
      expected.outcome.list_of_column_names.in?(COUNT_CHANGES_COLUMNS) && expected.outcome.error.nil? &&
        actual.outcome.error.nil? && actual.outcome.list_of_column_names.empty? && !sql.matches?(/\bRETURNING\b/i) &&
        Engines.first_word(sql).in?("INSERT", "REPLACE", "UPDATE", "DELETE", "WITH")
    end

    # C tests the stored rows against a new CHECK, NOT NULL or STRICT type with
    # a SELECT inside the ALTER, whose column name shows. It never returns a row.
    private def only_c_names_a_column_of_alter?(sql : String, expected : StepResult, actual : StepResult) : Bool
      expected.outcome.list_of_column_names.size == 1 && expected.outcome.list_of_rows.empty? && expected.outcome.error.nil? &&
        actual.outcome.error.nil? && actual.outcome.list_of_column_names.empty? && Engines.first_word(sql) == "ALTER"
    end

    private def note(sql : String) : Nil
      @list_of_statements << sql.strip
      @list_of_statements.shift if @list_of_statements.size > STATEMENTS_KEPT
    end

    # Between transactions C runs the refused statement and the engine takes
    # a copy of its files. Inside one, and for a TEMP object or an
    # auto_vacuum file, both go on without it.
    private def refused(engines : Engines, sql : String, position : String, construct : String) : {StepResult?, StepResult?}
      @report.count("statements refused as unsupported")
      if !engines.c_autocommit? || sql.matches?(/\bTEMP(?:ORARY)?\b|\bauto_vacuum\b/i)
        @report.list_of_refusals << Refusal.new(position, construct, sql.strip, "not run")
        return {nil, nil}
      end
      note(sql)
      expected = engines.c_step(sql)
      @report.list_of_refusals << Refusal.new(position, construct, sql.strip, expected.outcome.error)
      synchronize(engines, "after a refused statement in the same transaction")
      {expected, nil}
    end

    private def compare(engines : Engines, sql : String, position : String, expected : StepResult, actual : StepResult) : Nil
      @report.count("statements compared")
      @report.count("statements that fail in C") if expected.outcome.error
      result = engines.result_difference(sql, expected, actual)
      add(DifferenceKind::Result, sql, result, position) if result
      @report.count("results in another order where the statement asks for none") if result.nil? && engines.order_differs?(expected, actual)
      list = begin
        engines.state_differences
      rescue error
        [{DifferenceKind::Exception, "reading the engine's tables raised #{error.class}: #{error.message}"}]
      end
      list.each { |kind, detail| add(kind, sql, detail, position) }
      @report.count("statements matching C") if result.nil? && list.empty?
      @report.count("statements differing from C") unless result.nil? && list.empty?
      synchronize(engines, "after a difference in the same transaction") unless list.empty?
    end

    # Gives the engine C's state now, or once C's transaction ends.
    private def synchronize(engines : Engines, reason : String) : Nil
      unless engines.c_autocommit?
        @waits_for_commit = reason
        return
      end
      @waits_for_commit = nil
      if problem = engines.copy_c_to_engine
        @waits_for_open = "C's state could not be copied (#{problem})"
      end
    end

    private def add(kind : DifferenceKind, sql : String, detail : String, position : String = @position) : Nil
      @report.list_of_differences << Difference.new(position, kind, sql.strip, detail, @list_of_statements.dup)
    end

    # The result written in the .test file, against C first: a test whose
    # setup the extraction could not carry over is counted, not judged.
    private def check_expected(record : Record, list_of_c_results : Array(StepResult), list_of_engine_results : Array(StepResult?)) : Nil
      @report.count("expected results")
      if problem = ExpectedResult.difference(record, list_of_c_results)
        @report.count("expected results that C does not return here")
        @report.list_of_unreproduced_results << "#{@position}: #{problem}"
        return
      end
      ran = list_of_engine_results.compact
      if ran.size < list_of_engine_results.size
        @report.count("expected results the engine was not run for")
        return
      end
      if problem = ExpectedResult.difference(record, ran)
        add(DifferenceKind::Expected, record.sql, "the .test file: #{problem}")
      else
        @report.count("expected results that both return")
      end
    end
  end

  # The result of a block as the Tcl interface returns it, against the one
  # the .test file gives.
  module ExpectedResult
    def self.difference(record : Record, results : Array(StepResult)) : String?
      error = results.compact_map(&.outcome.error).first?
      if wanted = record.expected_error
        return if error == wanted
        return "expected error #{wanted.inspect}, got #{error.inspect}"
      end
      return "expected rows, got error #{error.inspect}" if error
      wanted = record.list_of_expected_values || [] of String
      values = list_of_values(record.mode, results)
      return if wanted.size == values.size && wanted.zip(values).all? { |text, value| same?(text, value) }
      "expected #{wanted.first(20).inspect}, got #{values.first(20).map { |value| text_of(value) }.inspect}"
    end

    private def self.list_of_values(mode : ResultMode, results : Array(StepResult)) : Array(Value)
      values = [] of Value
      results.each do |result|
        result.outcome.list_of_rows.each do |row|
          if mode.names?
            row.each_with_index { |value, index| values << result.outcome.list_of_column_names[index] << value }
          else
            values.concat(row)
          end
        end
      end
      mode.one? ? [values.first?] of Value : values
    end

    # Numbers compare by value: Tcl and SQLite print the same real apart.
    private def self.same?(text : String, value : Value) : Bool
      return true if text == text_of(value)
      return false unless value.is_a?(Float64) || value.is_a?(Int64)
      number = text.to_f64?
      return false unless number
      wanted = value.to_f64
      (number - wanted).abs <= {number.abs, wanted.abs}.max * 1e-14
    end

    private def self.text_of(value : Value) : String
      case value
      when Nil   then ""
      when Bytes then String.new(value)
      else            value.to_s
      end
    end
  end
end
