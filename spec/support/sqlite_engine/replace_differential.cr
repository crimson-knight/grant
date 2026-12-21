require "./reference_library"
require "./write_oracle"

# Runs the statements of a REPLACE workload on C SQLite and on Grant's
# engine and compares, after every statement: the error and its result code,
# the rows it returns, changes(), total_changes() and last_insert_rowid();
# the rows of every table as each connection sees them; and, outside a
# transaction, both files as C reads them, with C's integrity_check and
# foreign_key_check.
#
# The two checks are compared, not required to be clean: C SQLite 3.51.0
# itself leaves a file its integrity_check refuses after some REPLACEs whose
# triggers write the table.
module ReplaceDifferential
  alias Value = Grant::SQLiteEngine::Value
  alias StepResult = SQLiteWriteOracle::StepResult

  @[Link("sqlite3")]
  lib LibResultCode
    fun errcode = sqlite3_errcode(database : SQLiteSQLOracle::LibOracle::Database) : Int32
  end

  # The line `c_reads` gives for a file integrity_check passes.
  SOUND = %(integrity_check: t:"ok")

  # C's checks of one file.
  FILE_CHECKS = ["PRAGMA integrity_check", "PRAGMA foreign_key_check"]

  # What a workload saw: its first difference, or nil; how many statements
  # failed in C; how many left both files refused by C's integrity_check; and
  # whether the workload ended because C damaged an index of its own file
  # while the engine's holds the same rows and passes.
  record Result, difference : String?, error_count : UInt32, unsound_count : UInt32, only_c_unsound : Bool = false

  # Registers one example that runs *list_of_statements* on both sides. The
  # spec file requires "spec"; a script that calls only `run` does not.
  #
  # C alone runs *list_of_c_statements* first, for rows the engine has no way
  # to write, and the engine starts from a copy of C's file.
  #
  # Without *compares_total_changes*, total_changes() is left out: when a
  # statement fails inside a foreign key action, the engine has counted the
  # rows the action changed so far, and C counts them when the action ends
  # (#376).
  def self.check(description : String, list_of_statements : Array(String), list_of_c_statements : Array(String) = [] of String,
                 compares_total_changes : Bool = true) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      run(list_of_statements, list_of_c_statements, compares_total_changes).difference.should be_nil
    end
  end

  # Yields a pair of new database files, removed afterward.
  def self.with_pair(& : SQLiteWriteOracle::Pair -> T) : T forall T
    directory = File.join(Dir.tempdir, "grant-replace-#{Random::Secure.hex(6)}")
    pair = SQLiteWriteOracle::Pair.new(directory, "replace")
    begin
      yield pair
    ensure
      pair.close
      FileUtils.rm_rf(directory)
    end
  end

  # Runs the statements up to the first difference.
  def self.run(list_of_statements : Array(String), list_of_c_statements : Array(String) = [] of String,
               compares_total_changes : Bool = true) : Result
    with_pair do |pair|
      unless list_of_c_statements.empty?
        list_of_c_statements.each { |sql| pair.c_step(sql) }
        pair.copy_c_file_to_engine
      end
      errors = 0_u32
      unsound = 0_u32
      list_of_statements.each_with_index do |sql, position|
        expected, expected_code = c_step(pair, sql)
        actual, actual_code = engine_step(pair, sql)
        actual = actual.copy_with(total_changes: expected.total_changes) unless compares_total_changes
        errors += 1 if expected.outcome.error
        found = SQLiteWriteOracle::Pair.difference(expected, actual, ordered: true, compare_changes: pair.changes_in_step?, compare_rowid: pair.rowid_in_step?)
        found ||= "result code: C #{expected_code}, engine #{actual_code}" if expected_code != actual_code
        found ||= live_difference(pair)
        if found.nil? && pair.autocommit? && !pair.session.in_transaction?
          expected_checks, expected_rows = c_reads(pair.c_path)
          actual_checks, actual_rows = c_reads(pair.engine_path)
          found = list_difference(expected_rows, actual_rows)
          c_is_sound = expected_checks.first == SOUND
          if found.nil? && !c_is_sound && actual_checks.first == SOUND
            return Result.new(nil, errors, unsound, only_c_unsound: true)
          end
          unsound += 1 unless c_is_sound
          found ||= list_difference(expected_checks, actual_checks)
        end
        next unless found
        script = list_of_statements[0..position].map { |line| "  #{line};" }.join('\n')
        return Result.new("#{found}\nafter the last statement of:\n#{script}", errors, unsound)
      end
      Result.new(nil, errors, unsound)
    end
  end

  # Runs *sql* on C; returns its result and primary result code.
  def self.c_step(pair : SQLiteWriteOracle::Pair, sql : String) : {StepResult, Int32}
    result = pair.c_step(sql)
    code = result.outcome.error ? LibResultCode.errcode(pair.c_connection.handle) & 0xff : 0
    {result, code}
  end

  # Runs *sql* on the engine; returns its result and result code.
  def self.engine_step(pair : SQLiteWriteOracle::Pair, sql : String) : {StepResult, Int32}
    session = pair.session
    before = session.total_changes
    code = 0
    rows = [] of Array(Value)
    session.begin_statement_read
    outcome = begin
      query = session.prepare(sql)
      while query.step
        rows << query.row.dup
      end
      SQLiteQueryOracle::Outcome.new(query.list_of_column_names, rows, nil, [] of Bool)
    rescue error : Grant::SQLiteEngine::SQLError
      code = error.result_code
      SQLiteQueryOracle::Outcome.new([] of String, [] of Array(Value), error.message, [] of Bool)
    ensure
      session.end_statement_read
    end
    {StepResult.new(outcome, session.changes, session.last_insert_rowid, session.total_changes - before), code}
  end

  # The first difference between the rows the two connections see, inside a
  # transaction too, read from the tables and not from their indexes.
  private def self.live_difference(pair : SQLiteWriteOracle::Pair) : String?
    tables = pair.c_connection.query("SELECT name, wr FROM pragma_table_list WHERE schema = 'main' AND type = 'table' AND name NOT LIKE 'sqlite%' ORDER BY name")
    tables.list_of_rows.each do |row|
      columns = row[1] == 1 ? "*" : "rowid, *"
      sql = %(SELECT #{columns} FROM "#{row[0]}" NOT INDEXED)
      expected = pair.c_connection.query(sql)
      actual, _ = engine_step(pair, sql)
      if found = SQLiteQueryOracle.difference(expected, actual.outcome, ordered: true)
        return "rows of #{row[0]} in the connection: #{found}"
      end
    end
    nil
  end

  # C's checks of the file at *path*, and its schema and rows.
  private def self.c_reads(path : String) : {Array(String), Array(String)}
    connection = SQLiteQueryOracle::Connection.new(path)
    begin
      checks = FILE_CHECKS.flat_map do |check|
        result = connection.query(check)
        name = check.lchop("PRAGMA ")
        next ["#{name} failed: #{result.error}"] if result.error
        result.list_of_rows.map { |row| "#{name}: #{SQLiteQueryOracle.row_token(row)}" }
      end
      {checks, SQLiteWriteOracle::Pair.dump(connection)}
    ensure
      connection.close
    end
  end

  private def self.list_difference(expected : Array(String), actual : Array(String)) : String?
    return if expected == actual
    position = (0..Math.max(expected.size, actual.size)).find(0) { |index| expected[index]? != actual[index]? }
    "files: C #{expected[position]? || "(end)"}, engine #{actual[position]? || "(end)"}"
  end
end
