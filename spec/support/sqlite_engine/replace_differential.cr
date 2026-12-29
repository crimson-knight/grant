require "./reference_library"
require "./write_oracle"

# Runs the statements of a REPLACE workload on C SQLite and on Grant's
# engine and compares, after every statement: the error and its result code,
# the rows it returns, changes(), total_changes() and last_insert_rowid();
# the rows of every table as each connection sees them; and, outside a
# transaction, both files as C reads them, with C's integrity_check and
# foreign_key_check.
#
# The engine's file must pass integrity_check, unless C wrote rows it cannot
# pass with first; foreign_key_check is compared. C SQLite 3.55.0 itself
# leaves a file its integrity_check refuses after some REPLACEs whose
# triggers write the table (`Named`).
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

  # The differences from C that are known by name; any other one fails.
  enum Named : UInt8
    # C damaged an index of its own file. The engine's file is sound and holds
    # the same rows, or C met the damage itself ("database disk image is
    # malformed") and undid the statement.
    CDamagedAnIndex
    # C stored two rows with one key, because its recheck left out a key the SET
    # list does not name, or took the other row for the UPDATE's own; the engine
    # refused it (#382).
    CStoredADuplicate
    # C's recheck took another row's key for the UPDATE's own, and then skipped
    # the row, which a cascade had deleted; the engine refused the key (#382).
    CSkippedARowItShouldRefuse
    # The engine refused a row whose missing parent C overlooks after ON
    # DELETE SET NULL work (#399), or because it counts the row an UPDATE
    # changes as a child that found its parent again, which hides one that lost
    # its own (#382); C's own foreign_key_check reports it.
    CKeptAnOrphan
    # The other side of that count: C refused a statement or a COMMIT for a
    # foreign key though no row is left without its parent (#471, #382), or
    # none but an old row that keeps its missing key (#382, 9.3).
    CRefusedAValidKey
    # A trigger moved a key of t, C's action ran for the key before it, and its
    # triggers met a UNIQUE key or left a child without its parent (#382, 8.4).
    # The engine's action runs for the key the row has now, so the engine takes
    # the statement or refuses it at another point; both keep every row of a
    # statement they refuse. For a key with ON CONFLICT FAIL, C reports the
    # foreign key too, and only last_insert_rowid() differs.
    CRefusedInAnActionForTheOldKey
    # A FAIL outside a transaction left a deferred violation, which C undoes
    # and the engine commits (#381).
    EngineCommittedADeferredViolation
  end

  # What a workload saw: its first difference with no name, or nil; how many
  # statements failed in C; how many left both files refused by C's
  # integrity_check; and the named differences, in order.
  record Result, difference : String?, error_count : UInt32, unsound_count : UInt32, list_of_named : Array(Named)

  # Registers one example that runs *list_of_statements* on both sides, which
  # agree with no named difference. The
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
      result = run(list_of_statements, list_of_c_statements, compares_total_changes)
      result.difference.should be_nil
      result.list_of_named.should be_empty
    end
  end

  # `check`, with the last statement accepted on both sides.
  def self.check_accepted(description : String, list_of_statements : Array(String)) : Nil
    check_last_error(description, nil, list_of_statements)
  end

  # `check`, with the last statement refused for a foreign key on both sides.
  def self.check_refused(description : String, list_of_statements : Array(String)) : Nil
    check_last_error(description, "FOREIGN KEY constraint failed", list_of_statements)
  end

  private def self.check_last_error(description : String, error : String?, list_of_statements : Array(String)) : Nil
    check(description, list_of_statements)
    return unless SQLiteEngineReferenceLibrary.linked?
    it "#{description}: #{error || "no error"}" do
      last_errors(list_of_statements).should eq({error, error})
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

  # Registers one example that runs *list_of_statements* on both sides and
  # expects the named difference *named* and no other.
  def self.check_named(description : String, named : Named, list_of_statements : Array(String)) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      result = run(list_of_statements)
      result.difference.should be_nil
      result.list_of_named.should eq([named])
    end
  end

  # Runs the statements up to the first difference with no name. After a
  # named one, outside a transaction, the engine goes on from a copy of C's
  # file; when that is not possible, or C's file is damaged, the workload ends.
  def self.run(list_of_statements : Array(String), list_of_c_statements : Array(String) = [] of String,
               compares_total_changes : Bool = true) : Result
    with_pair do |pair|
      unless list_of_c_statements.empty?
        list_of_c_statements.each { |sql| pair.c_step(sql) }
        pair.copy_c_file_to_engine
      end
      errors = 0_u32
      unsound = 0_u32
      list_of_named = [] of Named
      list_of_statements.each_with_index do |sql, position|
        in_transaction = !pair.autocommit?
        rows_of_engine_before = list_of_live_rows(pair, of_engine: true)
        rows_one_by_one = in_split(sql) { |list| rows_after_one_by_one(pair, list) }
        expected, expected_code = c_step(pair, sql)
        actual, actual_code = engine_step(pair, sql)
        actual = actual.copy_with(total_changes: expected.total_changes) unless compares_total_changes
        errors += 1 if expected.outcome.error
        lost = vanished_rows(pair, sql, actual, rows_of_engine_before, in_transaction)
        lost = nil if lost && fail_kept_the_same_in_c?(pair, expected.outcome.error, actual.outcome.error)
        lost ||= rows_one_by_one if rows_one_by_one.is_a?(String)
        if rows_one_by_one.is_a?(Array(String)) && actual.outcome.error.nil? && (rows = list_of_live_rows(pair, of_engine: true)) != rows_one_by_one
          lost ||= "the rows of a statement differ from those of its rows one by one: #{(rows_one_by_one - rows).join("; ")} / #{(rows - rows_one_by_one).join("; ")}"
        end
        if lost
          script = list_of_statements[0..position].map { |line| "  #{line};" }.join('\n')
          return Result.new("#{lost}\nafter the last statement of:\n#{script}", errors, unsound, list_of_named)
        end
        found = SQLiteWriteOracle::Pair.difference(expected, actual, ordered: true, compare_changes: pair.changes_in_step?, compare_rowid: pair.rowid_in_step?)
        found ||= "result code: C #{expected_code}, engine #{actual_code}" if expected_code != actual_code
        found ||= live_difference(pair)
        named = nil.as(Named?)
        if found
          named = named_difference(pair, sql, expected.outcome.error, actual.outcome.error, in_transaction)
          named ||= name_in_the_first_row(list_of_statements[0...position], sql, list_of_c_statements)
          named ||= name_row_by_row(list_of_statements[0...position], sql, list_of_c_statements)
          named ||= name_for_the_old_key(pair, list_of_statements[0..position], expected.outcome.error, actual.outcome.error, list_of_c_statements)
        end
        if named
          list_of_named << named
          return Result.new(nil, errors, unsound, list_of_named) if in_transaction || named.c_stored_a_duplicate? || !pair.autocommit? || !c_is_sound?(pair)
          continue_from_c(pair)
          next
        end
        # A transaction in which C damaged a file of its own ends here, so
        # that C can read both files.
        if found.nil? && !pair.autocommit? && !c_is_sound?(pair)
          found = commit_difference(pair)
          ends = pair.autocommit?
        end
        if found.nil? && pair.autocommit? && !pair.session.in_transaction?
          expected_checks, expected_rows = c_reads(pair.c_path)
          actual_checks, actual_rows = c_reads(pair.engine_path)
          found = list_difference(expected_rows, actual_rows)
          c_is_sound = expected_checks.first == SOUND
          if found.nil? && !c_is_sound && actual_checks.first == SOUND
            return Result.new(nil, errors, unsound, list_of_named << Named::CDamagedAnIndex)
          end
          unsound += 1 unless c_is_sound
          found ||= list_difference(expected_checks, actual_checks)
          found ||= "both files fail integrity_check: #{actual_checks.first}" if actual_checks.first != SOUND && list_of_c_statements.empty?
        end
        return Result.new(nil, errors, unsound, list_of_named) if found.nil? && ends
        next unless found
        script = list_of_statements[0..position].map { |line| "  #{line};" }.join('\n')
        return Result.new("#{found}\nafter the last statement of:\n#{script}", errors, unsound, list_of_named)
      end
      Result.new(nil, errors, unsound, list_of_named)
    end
  end

  # The rows of t an INSERT took away though it changed nothing, whatever C does
  # and without an error to show for it; nil when there are none. Not looked at,
  # because rows can go for a reason: BEFORE INSERT triggers, triggers of the
  # UPDATE a clause makes, a ROLLBACK that ends the transaction, and RAISE(FAIL)
  # in a program, which keeps what was done in every REPLACE.
  private def self.vanished_rows(pair : SQLiteWriteOracle::Pair, sql : String, actual : StepResult, rows_before : Array(String), in_transaction : Bool) : String?
    return if actual.changes != 0 && actual.outcome.error.nil?
    return unless sql.starts_with?("INSERT") || sql.starts_with?("REPLACE")
    return if actual.outcome.error && ((in_transaction && !pair.session.in_transaction?) || sql.includes?("), ("))
    return unless actual.outcome.error.nil? || actual.outcome.error.try(&.starts_with?("UNIQUE constraint failed: "))
    events = sql.includes?(" DO UPDATE ") ? {"BEFORE INSERT ON t", "UPDATE ON t"} : {"BEFORE INSERT ON t"}
    return if events.any? { |event| schema_says?(pair, " #{event} ") }
    rows = list_of_live_rows(pair, of_engine: true)
    list_of_ids = rows.map(&.partition('|').first)
    # A row whose id another row holds was replaced, not lost.
    vanished = (rows_before - rows).reject(&.partition('|').first.in?(list_of_ids))
    "rows vanished in an INSERT that changed nothing: #{vanished.join("; ")}" unless vanished.empty?
  end

  # Whether rows are gone because a key's FAIL stopped a program the REPLACE ran,
  # which keeps the changes made so far: both sides report the same error and
  # hold the same rows.
  private def self.fail_kept_the_same_in_c?(pair : SQLiteWriteOracle::Pair, c_error : String?, engine_error : String?) : Bool
    return false if engine_error.nil? || c_error != engine_error
    schema_says?(pair, " ON CONFLICT FAIL") && live_difference(pair).nil?
  end

  private def self.schema_says?(pair : SQLiteWriteOracle::Pair, text : String) : Bool
    !pair.c_connection.query("SELECT 1 FROM sqlite_schema WHERE sql LIKE '%#{text}%'").list_of_rows.empty?
  end

  # Yields the INSERTs of one row that *sql*, an INSERT of several VALUES rows,
  # stands for; nil for any other statement.
  private def self.in_split(sql : String, & : Array(String) -> T) : T? forall T
    return unless match = sql.match(/\A((?:INSERT|REPLACE) .*? VALUES )(\(.*?\)(?:, \(.*?\))+)(.*)\z/)
    yield match[2].split("), (").map { |row| "#{match[1]}(#{row.lchop('(').rchop(')')})#{match[3]}" }
  end

  # Accounts for each row of an INSERT of several on its own: the engine runs
  # them one by one and undoes them. Returns the rows of t they leave, the
  # fault of a row that took others away though it was not stored, or nil when
  # one fails, for then the whole statement does not end as they do, or when a
  # ROLLBACK could end the open transaction.
  private def self.rows_after_one_by_one(pair : SQLiteWriteOracle::Pair, list_of_statements : Array(String)) : Array(String) | String | Nil
    return if pair.session.in_transaction? && schema_says?(pair, "ROLLBACK")
    session = pair.session
    last_rowid = session.last_insert_rowid
    engine_step(pair, "SAVEPOINT one_by_one")
    list_of_statements.each do |sql|
      before = list_of_live_rows(pair, of_engine: true)
      actual = engine_step(pair, sql).first
      return unless session.in_transaction?
      fault = vanished_rows(pair, sql, actual, before, in_transaction: true)
      return if actual.outcome.error
      return fault if fault
    end
    list_of_live_rows(pair, of_engine: true)
  ensure
    if session && last_rowid
      engine_step(pair, "ROLLBACK TO one_by_one")
      engine_step(pair, "RELEASE one_by_one")
      session.last_insert_rowid = last_rowid
    end
  end

  # The error of the last statement on C and on the engine.
  def self.last_errors(list_of_statements : Array(String)) : {String?, String?}
    with_pair do |pair|
      errors = {nil.as(String?), nil.as(String?)}
      list_of_statements.each { |sql| errors = {c_step(pair, sql).first.outcome.error, engine_step(pair, sql).first.outcome.error} }
      errors
    end
  end

  # The name of the difference *sql* made, or nil when it has none. Each
  # name asks for the errors of its shape and for what C finds in the files.
  private def self.named_difference(pair : SQLiteWriteOracle::Pair, sql : String, c_error : String?, engine_error : String?,
                                    in_transaction : Bool) : Named?
    unique = "UNIQUE constraint failed: "
    if c_error.nil? && engine_error == "FOREIGN KEY constraint failed"
      Named::CKeptAnOrphan if !pair.c_connection.query("PRAGMA foreign_key_check").list_of_rows.empty? && engine_commits_a_sound_file?(pair)
    elsif c_error == "database disk image is malformed"
      Named::CDamagedAnIndex if c_is_sound?(pair) && engine_commits_a_sound_file?(pair)
    elsif c_error == "FOREIGN KEY constraint failed" && engine_error.try(&.starts_with?(unique))
      return unless live_difference(pair).nil? && (named = name_before_foreign_keys(pair, sql, engine_error))
      named if engine_commits_a_sound_file?(pair)
    elsif c_error.nil? && engine_error.try(&.starts_with?(unique))
      return Named::CSkippedARowItShouldRefuse if c_skipped_the_updated_row?(pair, sql) && engine_commits_a_sound_file?(pair)
      Named::CStoredADuplicate if c_stored_the_refused_key?(pair, sql, engine_error) && engine_commits_a_sound_file?(pair)
    elsif c_error == "FOREIGN KEY constraint failed" && engine_error.nil?
      list_of_old_orphans = sql == "COMMIT" ? [] of String : live_foreign_key_violations(pair)
      return unless c_leaves_no_orphan_either?(pair, sql, list_of_old_orphans) && engine_commits_a_sound_file?(pair)
      Named::CRefusedAValidKey if foreign_key_violations(pair.engine_path).in?([] of String, list_of_old_orphans)
    elsif c_error != engine_error && c_error.try(&.starts_with?(unique)) && (engine_error == "FOREIGN KEY constraint failed" || engine_error.try(&.starts_with?(unique)))
      Named::CRefusedInAnActionForTheOldKey if a_trigger_moves_a_key?(pair) && live_difference(pair).nil? && engine_commits_a_sound_file?(pair)
    elsif c_error == "FOREIGN KEY constraint failed" && engine_error == c_error
      return unless a_trigger_moves_a_key?(pair) && live_difference(pair).nil? && engine_commits_a_sound_file?(pair)
      Named::CRefusedInAnActionForTheOldKey if c_error_when_put_off(pair, sql).try(&.starts_with?(unique))
    elsif !in_transaction && c_error == "FOREIGN KEY constraint failed" && engine_error && engine_error != c_error
      return if foreign_key_violations(pair.engine_path).empty? || !foreign_key_violations(pair.c_path).empty?
      Named::EngineCommittedADeferredViolation
    end
  end

  # Whether *sql*, which C refused for a foreign key, leaves C with the engine's
  # rows and no orphan of an immediate key, beside *list_of_old_orphans*, once
  # the check is put off. For a COMMIT, C's rows are there already. After a
  # trigger that moves a key of t, C's action takes the children of the key
  # before it (#382, 8.4), so only the rows of t have to agree. When C leaves a
  # row out of an index (#382, 2 B), it misses the parent it stored; the caller
  # then asks for the orphans of the engine's file, which holds the same rows.
  private def self.c_leaves_no_orphan_either?(pair : SQLiteWriteOracle::Pair, sql : String, list_of_old_orphans : Array(String)) : Bool
    connection = pair.c_connection
    connection.query("SAVEPOINT put_off")
    connection.query("PRAGMA defer_foreign_keys = ON")
    return false if sql != "COMMIT" && connection.query(sql).error
    same_rows = a_trigger_moves_a_key?(pair) ? list_of_live_rows(pair) == list_of_live_rows(pair, of_engine: true) : live_difference(pair).nil?
    return false unless same_rows
    !an_immediate_key_misses_a_parent?(pair, sql) || live_foreign_key_violations(pair) == list_of_old_orphans || !c_is_sound?(pair)
  ensure
    pair.c_connection.query("ROLLBACK TO put_off")
    pair.c_connection.query("RELEASE put_off")
  end

  # C's error for *sql* once the check of the foreign keys is put off, or nil.
  private def self.c_error_when_put_off(pair : SQLiteWriteOracle::Pair, sql : String) : String?
    pair.c_connection.query("SAVEPOINT put_off")
    pair.c_connection.query("PRAGMA defer_foreign_keys = ON")
    pair.c_connection.query(sql).error
  ensure
    pair.c_connection.query("ROLLBACK TO put_off")
    pair.c_connection.query("RELEASE put_off")
  end

  private def self.live_foreign_key_violations(pair : SQLiteWriteOracle::Pair) : Array(String)
    pair.c_connection.query("PRAGMA foreign_key_check").list_of_rows.map { |row| "foreign_key_check: #{SQLiteQueryOracle.row_token(row)}" }
  end

  private def self.a_trigger_moves_a_key?(pair : SQLiteWriteOracle::Pair) : Bool
    schema_says?(pair, " BEFORE DELETE ON t % UPDATE t SET ") || schema_says?(pair, " BEFORE UPDATE ON t % UPDATE t SET ")
  end

  # Whether C finds a row without a parent that *sql* had to refuse: at a COMMIT
  # any, before it one of a key that is not deferred.
  private def self.an_immediate_key_misses_a_parent?(pair : SQLiteWriteOracle::Pair, sql : String) : Bool
    pair.c_connection.query("PRAGMA foreign_key_check").list_of_rows.any? do |(child, _, parent, _)|
      next true if sql == "COMMIT"
      table = pair.session.write_table(child.to_s) || next true
      table.list_of_foreign_keys.any? { |rule| rule.parent_table == parent && !rule.deferred? }
    end
  end

  # The name of the difference an UPDATE of several rows makes in the first
  # row that makes one: the UPDATE is run again for the rows up to each id.
  # nil when that difference has no name.
  private def self.name_in_the_first_row(list_before : Array(String), sql : String, list_of_c_statements : Array(String)) : Named?
    return unless sql.starts_with?("UPDATE") && !sql.matches?(/ (WHERE|AND) id (=|<=) /)
    (1..40).each do |id|
      narrowed = "#{sql}#{sql.includes?(" WHERE ") ? " AND" : " WHERE"} id <= #{id}"
      result = run(list_before + [narrowed], list_of_c_statements, compares_total_changes: false)
      return if result.difference
      named = result.list_of_named.last?
      return named if named && run(list_before, list_of_c_statements, compares_total_changes: false).list_of_named.size < result.list_of_named.size
    end
  end

  # The same for a row that `id` alone does not name, or whose key a trigger
  # moved: the UPDATE is run again as one UPDATE for each row it found, by the
  # whole key the row had when the statement began. An UPDATE that already names
  # one key has no answer here, also when C's file holds that key twice.
  private def self.name_row_by_row(list_before : Array(String), sql : String, list_of_c_statements : Array(String)) : Named?
    return unless match = sql.match(/\A(UPDATE .*?)(?: WHERE (.*))?\z/)
    list_of_updates = keys_in_t(list_before, match[2]? || "1", list_of_c_statements).map { |key| "#{match[1]} WHERE #{key}" }
    return if list_of_updates.includes?(sql)
    named_before = run(list_before, list_of_c_statements, compares_total_changes: false).list_of_named.size
    list_of_updates.each_index do |index|
      result = run(list_before + list_of_updates[0..index], list_of_c_statements, compares_total_changes: false)
      return if result.difference
      return result.list_of_named.last if result.list_of_named.size > named_before
    end
  end

  # The name of a refusal in C that needs a trigger that moves a key of t: without
  # the trigger's UPDATE, the same statements end alike on both sides. The
  # engine's file is sound, and has no orphan when the engine took the statement.
  # The trigger's body holds another statement too.
  private def self.name_for_the_old_key(pair : SQLiteWriteOracle::Pair, list_of_statements : Array(String), c_error : String?,
                                        engine_error : String?, list_of_c_statements : Array(String)) : Named?
    return unless c_error && (c_error == "FOREIGN KEY constraint failed" || c_error.starts_with?("UNIQUE constraint failed: "))
    return unless a_trigger_moves_a_key?(pair)
    return if engine_error && live_difference(pair)
    return unless engine_commits_a_sound_file?(pair)
    return if engine_error.nil? && !foreign_key_violations(pair.engine_path).empty?
    list_without_moves = list_of_statements.map do |sql|
      sql.matches?(/\ACREATE TRIGGER .* BEFORE (DELETE|UPDATE) ON t /) ? sql.gsub(/ UPDATE t SET [^;]*;/, "") : sql
    end
    Named::CRefusedInAnActionForTheOldKey if run(list_without_moves, list_of_c_statements, compares_total_changes: false).difference.nil?
  end

  # A WHERE clause for the key of each row of t that *where* finds in C after
  # *list_before*, in the order of the keys.
  private def self.keys_in_t(list_before : Array(String), where : String, list_of_c_statements : Array(String)) : Array(String)
    with_pair do |pair|
      (list_of_c_statements + list_before).each { |sql| pair.c_step(sql) }
      list_of_names = pair.c_connection.query("SELECT name FROM pragma_table_info('t') WHERE pk > 0 ORDER BY pk").list_of_rows.map(&.first.to_s)
      next [] of String if list_of_names.empty?
      key = list_of_names.map { |name| "'#{name} = ' || quote(#{name})" }.join(" || ' AND ' || ")
      pair.c_connection.query("SELECT #{key} FROM t WHERE #{where} ORDER BY #{list_of_names.join(", ")}").list_of_rows.map(&.first.to_s)
    end
  end

  private def self.without_rowid?(pair : SQLiteWriteOracle::Pair) : Bool
    pair.session.write_table("t").try(&.without_rowid?) || false
  end

  # Whether C, whose file is sound, changed no row in the UPDATE of one row
  # that just ended (for `id <= N`: whether row N is gone).
  private def self.c_skipped_the_updated_row?(pair : SQLiteWriteOracle::Pair, sql : String) : Bool
    return false unless row = sql.match(/^UPDATE .* id (=|<=) (\d+)( AND \w+ = \S+)?$/)
    changes = pair.c_connection.query("SELECT changes()").list_of_rows
    gone = !sql.includes?(" SET id") && pair.c_connection.query("SELECT id FROM t NOT INDEXED WHERE id = #{row[2]}").list_of_rows.empty?
    (gone || (row[1] == "=" && changes == [[0_i64] of Value])) && c_is_sound?(pair)
  end

  private def self.names_key_of?(error : String, rule : Grant::SQLiteEngine::Query::IndexRule) : Bool
    key = error.lchop("UNIQUE constraint failed: ")
    rule.unique? && (rule.columns_text == key || "index '#{rule.layout.entry.object_name}'" == key)
  end

  # What C does in *sql* before its foreign keys refuse the statement: with
  # every foreign key deferred, the statement ends and its rows can be read.
  private def self.name_before_foreign_keys(pair : SQLiteWriteOracle::Pair, sql : String, engine_error : String?) : Named?
    connection = pair.c_connection
    connection.query("SAVEPOINT probe")
    connection.query("PRAGMA defer_foreign_keys = ON")
    return if connection.query(sql).error
    return Named::CSkippedARowItShouldRefuse if c_skipped_the_updated_row?(pair, sql)
    Named::CStoredADuplicate if c_stored_the_refused_key?(pair, sql, engine_error)
  ensure
    if connection
      connection.query("ROLLBACK TO probe")
      connection.query("RELEASE probe")
      connection.query("PRAGMA defer_foreign_keys = OFF")
    end
  end

  # Whether C holds two rows with the key *engine_error* names, for a cause
  # #382 lists: a REPLACE delete that ran a trigger or foreign key work, and
  # then a recheck that leaves the key out or takes the other row for the
  # UPDATE's own. The workload ends here, so the REINDEX, which fails on the
  # first duplicate, changes nothing it reads.
  private def self.c_stored_the_refused_key?(pair : SQLiteWriteOracle::Pair, sql : String, engine_error : String?) : Bool
    return false unless c_takes_the_other_row_for_its_own?(pair, sql) || (engine_error && c_leaves_out?(pair, sql, engine_error))
    recheck_runs?(pair) && pair.c_connection.query("REINDEX").error == engine_error
  end

  # Whether C's recheck can take another row for the UPDATE's own: for a WITHOUT
  # ROWID key of several columns it stops at the first that differs.
  private def self.c_takes_the_other_row_for_its_own?(pair : SQLiteWriteOracle::Pair, sql : String) : Bool
    sql.starts_with?("UPDATE") && without_rowid?(pair) && (pair.session.write_table("t").try(&.layout.list_of_primary_key_positions.size.> 1) || false)
  end

  # Whether C's recheck leaves out the key *error* names: the UPDATE's SET list
  # does not name it.
  private def self.c_leaves_out?(pair : SQLiteWriteOracle::Pair, sql : String, error : String) : Bool
    table = pair.session.write_table("t") || return false
    rule = table.list_of_indexes.find { |candidate| names_key_of?(error, candidate) }
    set_list = sql.match(/^UPDATE .*? SET (.*?)( WHERE |$)/).try(&.[1])
    return false unless rule && set_list
    rule.layout.list_of_key_positions.none? do |position|
      position < 0 || set_list.matches?(/\b#{table.list_of_columns[position].column_name} = /)
    end
  end

  # regTrigCnt: whether deleting a row of t can run a trigger or foreign key
  # work.
  private def self.recheck_runs?(pair : SQLiteWriteOracle::Pair) : Bool
    triggers = "SELECT 1 FROM sqlite_schema WHERE type = 'trigger' AND sql LIKE '% DELETE ON t %'"
    pair.session.foreign_keys? || (pair.session.recursive_triggers? && !pair.c_connection.query(triggers).list_of_rows.empty?)
  end

  private def self.c_is_sound?(pair : SQLiteWriteOracle::Pair) : Bool
    pair.c_connection.query("PRAGMA integrity_check").list_of_rows == [["ok"] of Value]
  end

  # Whether C finds no fault in the engine's file, after a COMMIT when the
  # engine is in a transaction. A deferred violation refuses that COMMIT, and
  # then REINDEX looks for the duplicates.
  private def self.engine_commits_a_sound_file?(pair : SQLiteWriteOracle::Pair) : Bool
    if pair.session.in_transaction? && (error = engine_step(pair, "COMMIT").first.outcome.error)
      return error == "FOREIGN KEY constraint failed" && engine_step(pair, "REINDEX").first.outcome.error.nil?
    end
    c_reads(pair.engine_path).first.first == SOUND
  end

  private def self.commit_difference(pair : SQLiteWriteOracle::Pair) : String?
    expected = c_step(pair, "COMMIT").first.outcome.error
    actual = engine_step(pair, "COMMIT").first.outcome.error
    "COMMIT: C #{expected.inspect}, engine #{actual.inspect}" if expected != actual
  end

  private def self.foreign_key_violations(path : String) : Array(String)
    c_reads(path).first.select(&.starts_with?("foreign_key_check"))
  end

  # copy_c_file_to_engine opens a new session, which keeps foreign_keys.
  private def self.continue_from_c(pair : SQLiteWriteOracle::Pair) : Nil
    recursive = pair.session.recursive_triggers?
    pair.copy_c_file_to_engine
    engine_step(pair, "PRAGMA recursive_triggers = #{recursive ? "ON" : "OFF"}")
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

  # The rows of t as C's connection, or the engine's, sees them. Before the
  # workload creates t, the message of the refused query stands for them.
  private def self.list_of_live_rows(pair : SQLiteWriteOracle::Pair, of_engine : Bool = false) : Array(String)
    sql = "SELECT * FROM t NOT INDEXED"
    outcome = of_engine ? engine_step(pair, sql).first.outcome : pair.c_connection.query(sql)
    message = outcome.error
    return [message] if message
    outcome.list_of_rows.map { |row| SQLiteQueryOracle.row_token(row) }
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
