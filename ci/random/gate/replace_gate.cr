# Decides whether every difference between Grant's SQLite engine and C SQLite
# 3.51.0 on generated REPLACE workloads has one of these causes.
#
# - #382: pinned C differs from the engine, patched C (3.51.0 whose recheck
#   follows "an UPDATE's own key always passes; any other row's key is always
#   refused") does not; and at the first difference the engine's file passes
#   pinned C's integrity_check. With foreign_keys ON, the engine's statement
#   leaves no row without its parent that C's file does not have.
# - #421, #422: such a row, which patched C's file has as well, and which names a
#   parent in its own table by a key with ON DELETE SET NULL.
# - an index C damaged (#382's last sentence): C's file fails its own
#   integrity_check, or C met the damage and undid the statement, in both
#   builds, and the engine's file is sound.
# - #382, section 5 (an INSERT that is skipped, where patched C still loses the
#   row), #376, #381, #399: as `ReplaceDifferential::Named` recognizes them.
#
require "json"
require "../grant/spec/support/sqlite_engine/replace_workload"

module ReplaceGate
  alias Named = ReplaceDifferential::Named

  # What one build of C made of a workload: the names of its differences and
  # its first difference with no name.
  record Answer, list_of_names : Array(String), difference : String? do
    include JSON::Serializable
  end

  OTHER_ISSUES = {
    "total_changes"                     => "#376",
    "EngineCommittedADeferredViolation" => "#381",
    "CKeptPartOfARefusedStatement"      => "#382, section 4",
    "CKeptAnOrphan"                     => "#399 or #382, C stored a row without its parent",
    "CRefusedAValidKey"                 => "#382 and #471, C refused a valid key",
    "CLostTheRowOfASkippedInsert"       => "#382, section 5",
    "CDamagedAnIndex"                   => "#382, C damaged an index",
  }

  # What `fault_of_engine` gives for a row without its parent in t, when t names
  # itself by a key with ON DELETE SET NULL: only patched C agreeing makes it a cause.
  ORPHAN_IN_BOTH = "#421 or #422"

  # The causes of a workload's difference, or nil when it is not explained.
  # *patched* and *fault* (`fault_of_engine`) are read only when a difference
  # is not of OTHER_ISSUES alone.
  def self.causes(pinned : Answer, fault : -> String?, & : -> Answer) : Array(String)?
    others = names_of_other_issues(pinned)
    causes = others.map { |name| OTHER_ISSUES[name] }
    return causes if pinned.difference.nil? && others.size == pinned.list_of_names.size
    patched = yield
    return if patched.difference || names_of_other_issues(patched).size != patched.list_of_names.size
    if found = fault.call
      return unless found == ORPHAN_IN_BOTH
      causes << ORPHAN_IN_BOTH
    end
    (patched.list_of_names - others).each { |name| causes << "#{OTHER_ISSUES[name]}, named with patched C alone" }
    # A difference with no name can be one patched C puts down to #381 or
    # #399. #376 is only a counter, so it explains no other difference.
    list_left = patched.list_of_names - others - ["total_changes"]
    causes << "#382" if !(pinned.list_of_names - others).empty? || list_left.empty?
    causes
  end

  private def self.names_of_other_issues(answer : Answer) : Array(String)
    answer.list_of_names.select { |name| OTHER_ISSUES.has_key?(name) }
  end

  def self.answer(statements : Array(String)) : Answer
    result = ReplaceDifferential.run(statements)
    names = result.list_of_named.map(&.to_s)
    if result.difference.try(&.starts_with?("total_changes()"))
      result = ReplaceDifferential.run(statements, compares_total_changes: false)
      names = result.list_of_named.map(&.to_s) << "total_changes"
    end
    Answer.new(names.uniq, result.difference)
  end

  # What *program*, the build against patched C, answers for *statements*.
  def self.patched_answer(program : String, statements : Array(String)) : Answer
    output = IO::Memory.new
    status = Process.run(program, ["answer"], input: IO::Memory.new(statements.to_json), output: output, error: Process::Redirect::Inherit)
    raise "#{program} failed after #{statements.last?}" unless status.success?
    Answer.from_json(output.to_s)
  rescue error : JSON::ParseException
    raise "#{program} gave no answer: #{error.message}"
  end

  # The fault pinned C's integrity_check finds in the file, or nil.
  def self.fault_of_file(path : String) : String?
    integrity = checks_of(path)[:integrity]
    integrity unless integrity == "ok"
  end

  # Runs both sides without going on from C's file. The engine must leave a
  # sound file after every statement outside a transaction and at the end. At
  # the first difference, with foreign_keys ON, its statement or COMMIT must
  # leave no violation that neither C's file nor the engine's own had before.
  # Returns the first fault, or nil.
  def self.fault_of_engine(statements : Array(String)) : String?
    differs = orphan = false
    known = [] of String
    ReplaceDifferential.with_pair do |pair|
      statements.each do |sql|
        ReplaceDifferential.c_step(pair, sql) unless differs
        ReplaceDifferential.engine_step(pair, sql)
        next if pair.session.in_transaction?
        if fault = fault_of_file(pair.engine_path)
          return "after #{sql}: #{fault}"
        end
        next if differs || !pair.autocommit?
        found = checks_of(pair.engine_path)[:violations]
        if rows_of(pair.c_path) == rows_of(pair.engine_path)
          known = found
          next
        end
        differs = true
        added = found - known - checks_of(pair.c_path)[:violations]
        next if added.empty? || !pair.session.foreign_keys?
        orphan = refers_to_itself_with_set_null?(pair) && added.all?(&.matches?(/\A[tc]\|.*\|t\|\d+\z/))
        next if orphan
        return "after #{sql}: foreign key violations C's file does not have: #{added.join("; ")}"
      end
      if pair.session.in_transaction?
        if error = ReplaceDifferential.engine_step(pair, "REINDEX").first.outcome.error
          return "REINDEX at the end: #{error}"
        end
        ReplaceDifferential.engine_step(pair, "ROLLBACK") if ReplaceDifferential.engine_step(pair, "COMMIT").first.outcome.error
        if fault = fault_of_file(pair.engine_path)
          return "at the end: #{fault}"
        end
      end
      ORPHAN_IN_BOTH if orphan
    end
  end

  private def self.refers_to_itself_with_set_null?(pair : SQLiteWriteOracle::Pair) : Bool
    keys = pair.c_connection.query("SELECT 1 FROM pragma_foreign_key_list('t') WHERE \"table\" = 't' AND on_delete = 'SET NULL'")
    !keys.list_of_rows.empty?
  end

  def self.checks_of(path : String) : {integrity: String, violations: Array(String)}
    connection = SQLiteQueryOracle::Connection.new(path)
    integrity = connection.query("PRAGMA integrity_check")
    violations = connection.query("PRAGMA foreign_key_check")
    {integrity: integrity.error || integrity.list_of_rows.first.first.to_s, violations: violations.list_of_rows.map(&.map { |value| value.nil? ? "NULL" : value.to_s }.join("|"))}
  ensure
    connection.try(&.close)
  end

  private def self.rows_of(path : String) : Array(String)
    connection = SQLiteQueryOracle::Connection.new(path)
    SQLiteWriteOracle::Pair.dump(connection)
  ensure
    connection.try(&.close)
  end
end
