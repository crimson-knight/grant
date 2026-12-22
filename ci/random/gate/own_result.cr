require "../grant/spec/support/sqlite_engine/replace_workload"

# What the engine leaves in its own file, whatever C makes of the workload: a
# fault both have is still a fault.
#
# - With foreign_keys ON, no statement leaves a row without its parent that had
#   one before. Inside a transaction a deferred key counts at COMMIT.
# - At the end no two rows have one key, by a read of the table without indexes,
#   and integrity_check passes.
# - The number of rows agrees with changes() (`miscounted`).
#
# C reads the engine's file for all of it but the rows of an open transaction,
# which only the engine sees.
module OwnResult
  OWN_COPY = "#471's cause: the old copy of the row was counted as a child"
  # C leaves out the check of a new row after a SET NULL action.
  SKIPPED_CHECK = "#421"
  # A row is moved onto its own parent, which REPLACE deletes.
  OWN_PARENT    = "#422"
  VALID_REFUSED = "a valid statement is refused, which the last release accepts"
  # What holds for a refusal the last release does not make. Each is told from
  # VALID_REFUSED by the whole rows, not by the values without a parent alone.
  NEW_ROW    = "refused rightly: a new or changed row has no parent, and takes the place of an old one in the count"
  OLD_WRITES = "#382, section 8.8: UPDATE OR REPLACE writes a key column of a row that had no parent"
  BELOW_ZERO = "#491: a COMMIT of sound rows, whose new parent ends more waiting rows than were counted"
  # A refusal that is not new, by what the last release does from the same rows.
  REFUSED_BEFORE   = "a refusal the last release makes too"
  STOPPED_BEFORE   = "refused; the last release stops with an error of its own"
  STORED_BEFORE    = "refused; the last release stores a row without its parent"
  WRONG_IN_PATCHED = "refused rightly by the rows patched C leaves; C stops with the false UNIQUE error of #382"
  UNDECIDED        = "refused; C stops with another error"
  # The gate's own answer when the engine gives no number of rows.
  NOT_COUNTED = "the engine does not count its rows"
  WRONG_IN_C  = "C stores a row without its parent, and the engine refuses"
  # No step back, but not clean either: each form of it needs an issue.
  STORED_TOO = "stored by the last release too, no name yet"
  # The causes of a refusal that is right, or as it was in the last release.
  REFUSALS = {WRONG_IN_C, WRONG_IN_PATCHED, UNDECIDED, PARENT_TAKEN_BACK, REFUSED_BEFORE, STOPPED_BEFORE, STORED_BEFORE, NEW_ROW, OLD_WRITES, BELOW_ZERO}
  # RAISE(IGNORE) in a trigger on the child keeps the key's own action from
  # changing it, so the child names a parent that is gone.
  IGNORED   = "as C: RAISE(IGNORE) stops the key's action"
  TRIGGER   = "#488, as C: a trigger changes t while the statement writes it"
  C_REFUSES = "not known; C leaves no such row"
  NOT_KNOWN = "not known"

  # A fault after *statement*, with its cause when it is known, and what the last
  # release (`released.cr`) answers from the same state: REFUSED, another error,
  # or the rows it leaves without a parent. *released* is empty for other faults.
  record Fault, statement : String, text : String, cause : String, released : String = "", position : Int32 = -1 do
    # An orphan is expected only for a cause with its own issue, and only when
    # the last release leaves it too.
    def expected? : Bool
      case cause
      when WRONG_IN_C, WRONG_IN_PATCHED, UNDECIDED, PARENT_TAKEN_BACK, REFUSED_BEFORE, STOPPED_BEFORE, STORED_BEFORE, NEW_ROW, OLD_WRITES, BELOW_ZERO, OLD_ORPHAN, STORED_TOO then true
      when TRIGGER                                                                                                                                                            then released != REFUSED && !released.empty?
      else                                                                                                                                                                         (cause == IGNORED || cause.starts_with?(OWN_PARENT)) && stored_by_the_release?
      end
    end

    # Whether the last release leaves a row without its parent as well.
    def stored_by_the_release? : Bool
      released.includes?('|')
    end
  end

  # Every fault of a workload. After a row without its parent the workload runs
  # again without that statement, so one fault never hides the next.
  def self.faults(list_of_statements : Array(String)) : Array(Fault)
    list, list_of_faults = list_of_statements, [] of Fault
    while found = fault(list)
      list_of_faults << found
      break if found.position < 0
      rest = list[found.position] == "COMMIT" ? ["ROLLBACK"] : [] of String
      list = list[0...found.position] + rest + list[found.position + 1..]
    end
    list_of_faults + wrong_refusals(list)
  end

  # The differences from C that the engine makes on purpose (#382), each tied to
  # the form of the statement and to the rows it leaves. By position.
  OWN_PARENT_BY_TYPE = "#382: a row that is its own parent through the key's type or collation is accepted"
  KEY_IT_HAS_NOW     = "#382: the action runs for the key the row has now, after a trigger wrote it"
  STORED_IN_C        = "#382: the engine refuses a row without its parent that C stores"
  PARENT_TAKEN_BACK  = "#382: an UPDATE that takes back the parent its trigger gave an old orphan is refused"

  def self.intended_differences(list_of_statements : Array(String)) : Hash(Int32, String)
    found = {} of Int32 => String
    started = 0
    open = false
    list_of_statements.each_with_index do |sql, position|
      started = position unless open
      open = true if sql.starts_with?(/BEGIN|SAVEPOINT/)
      open = false if sql.starts_with?(/COMMIT|ROLLBACK\z/)
      next unless sql.starts_with?(/INSERT|REPLACE|UPDATE|DELETE|DROP TABLE/)
      # The statements before, without the differences already found.
      kept = without(list_of_statements[0..position], found)
      from = started - found.keys.count(&.< started)
      name = intended_difference(kept, from, kept.size - 1)
      found[position] = name if name
    end
    found
  end

  # *list_of_statements* without those at the positions of *found*.
  def self.without(list_of_statements : Array(String), found : Hash(Int32, String)) : Array(String)
    list_of_statements.each_with_index.reject { |(_, position)| found.has_key?(position) }.map(&.first).to_a
  end

  private def self.intended_difference(list : Array(String), first : Int32, last : Int32) : String?
    return (DROPS_ITSELF if false_error_of_a_drop?(list, last)) if list[last].starts_with?("DROP TABLE")
    by_c = again(list, first, last, by: Judge::C)
    by_engine = again(list, first, last, by: Judge::Engine)
    return if by_c == by_engine
    if by_c == REFUSED && by_engine.empty?
      left = again(list, first, last, by: Judge::C, defers: true)
      return OWN_PARENT_BY_TYPE if left.empty? && key_changes_type?(list) && list[last].starts_with?(/(INSERT|REPLACE|UPDATE)\b.*\bt\b/)
    end
    return STORED_IN_C if by_engine == REFUSED && by_c.includes?('|')
    if by_engine.empty? && (by_c == REFUSED || by_c.includes?('|')) && list[last].starts_with?("UPDATE") && writes_t_in_a_trigger?(list)
      # Without the triggers there is nothing to differ about.
      plain = [Judge::C, Judge::Engine].map { |judge| again(list, first, last, by: judge, changes: NO_TRIGGER) }
      return KEY_IT_HAS_NOW if plain.first == plain.last
    end
    return unless moves_a_key_first?(list, list[last])
    PARENT_TAKEN_BACK if by_engine == REFUSED && by_c.empty? && takes_a_parent_back?(list, first, last)
  end

  DROPS_ITSELF = "as the last release: a false \"malformed\" for DROP TABLE of a table that refers to itself"

  # Whether *last* drops a table that refers to itself, and the engine and the
  # last release stop with the same "malformed", change no row and leave a file
  # C's integrity_check finds sound.
  private def self.false_error_of_a_drop?(list : Array(String), last : Int32) : Bool
    table = list[last].split.last
    path = File.tempname("drop", ".db")
    answers = [] of String?
    sound = same = refers = false
    ReplaceDifferential.with_pair do |pair|
      list[0...last].each { |sql| ReplaceDifferential.engine_step(pair, sql) }
      return false unless pair.session.table(table)
      refers = !SQLiteQueryOracle.engine_query(pair.session, "SELECT 1 FROM pragma_foreign_key_list('#{table}') WHERE \"table\" = '#{table}'").list_of_rows.empty?
      write_rows(pair.session, path)
      rows = -> { ["t", "c", table].map { |name| SQLiteQueryOracle.engine_query(pair.session, "SELECT * FROM #{name} NOT INDEXED").list_of_rows } }
      before = rows.call
      answers << ReplaceDifferential.engine_step(pair, list[last]).first.outcome.error
      same = rows.call == before
      ReplaceDifferential.engine_step(pair, "ROLLBACK") if pair.session.in_transaction? && ReplaceDifferential.engine_step(pair, "COMMIT").first.outcome.error
      reader = SQLiteQueryOracle::Connection.new(pair.engine_path)
      sound = reader.query("PRAGMA integrity_check").list_of_rows.map(&.first.to_s) == ["ok"]
      reader.close
    end
    answers << answers_of([ENV["RELEASED"]], path, ["PRAGMA foreign_keys = ON", "BEGIN", list[last]]).last.first
    # The page numbers differ, for the rows are in another file.
    names = answers.map(&.try(&.[/malformed: .*(index \w+ has no entry for a row of \w+)/, 1]?))
    refers && same && sound && !names.first.nil? && names.uniq.size == 1
  ensure
    File.delete?(path) if path
  end

  # Whether an UPDATE whose BEFORE trigger updates t runs beside a row that had
  # no parent before it.
  private def self.takes_a_parent_back?(list : Array(String), first : Int32, last : Int32) : Bool
    return false unless list[last].starts_with?("UPDATE") && moves_a_key_first?(list, list[last])
    path = File.tempname("before", ".db")
    copy_before(list, first, last, path)
    connection = SQLiteQueryOracle::Connection.new(path)
    !violations_in(connection).empty?
  ensure
    connection.try(&.close)
    File.delete?(path) if path
  end

  # Whether d of t has another type or collation than the column of t it names.
  def self.key_changes_type?(list_of_statements : Array(String)) : Bool
    table = list_of_statements.find(&.starts_with?("CREATE TABLE t(")) || return false
    parent = table[%r( d [^,]*REFERENCES t\((\w+)\)), 1]? || return false
    type = ->(name : String) { table[/[(,] ?#{name} ((INTEGER|TEXT|REAL|BLOB|COLLATE \w+) ?)*/]?.to_s.split.reject { |word| word.ends_with?(name) } }
    type.call("d") != type.call(parent)
  end

  # Whether a BEFORE trigger for the statement's event updates t.
  def self.moves_a_key_first?(list_of_statements : Array(String), sql : String) : Bool
    event = sql.starts_with?("DELETE") ? "DELETE" : "(UPDATE|DELETE)"
    list_of_statements.any?(/\ACREATE TRIGGER \w+ BEFORE #{event} ON t\b.*BEGIN.*\bUPDATE (OR \w+ )?t\b/)
  end

  # The statements the engine refuses for a foreign key, judged by the rows.
  # C runs each from the same state with every key deferred: it then runs the
  # keys' actions and refuses nothing, and foreign_key_check tells whether a row
  # is left without its parent. (A RESTRICT key would wait too, so one that C
  # refuses at once is refused rightly.) None is: VALID_REFUSED. One is, and C stores it
  # when it runs the statement as it is: WRONG_IN_C. When C stops with another
  # error the statement is UNDECIDED. A COMMIT is judged by the rows before it.
  def self.wrong_refusals(list_of_statements : Array(String)) : Array(Fault)
    list_of_refused = [] of {Int32, Int32, Bool}
    ReplaceDifferential.with_pair do |pair|
      started = 0
      known = [] of String
      list_of_statements.each_with_index do |sql, position|
        unless pair.session.in_transaction?
          started = position
          known = violations(SQLiteQueryOracle.engine_query(pair.session, check)) if sql.starts_with?(/BEGIN|SAVEPOINT/)
        end
        error = ReplaceDifferential.engine_step(pair, sql).first.outcome.error
        next unless error.try(&.includes?("FOREIGN KEY"))
        ends = sql.starts_with?(/COMMIT|RELEASE/)
        sound = ends && new_ones(violations(SQLiteQueryOracle.engine_query(pair.session, check)), known).empty?
        list_of_refused << {started, position, sound} if ends || pair.session.foreign_keys?
      end
    end
    list_of_refused.compact_map do |started, position, sound|
      sql = list_of_statements[position]
      if sql.starts_with?(/COMMIT|RELEASE/)
        next unless sound
        by_c = again(list_of_statements, started, position, by: Judge::C).presence || "accepts it"
        next Fault.new(sql, "refused, but every row has the parent it had; C: #{by_c}", valid_refused(list_of_statements, started, position), position: position)
      end
      restricts = list_of_statements.any?(/\ACREATE TABLE .* ON (DELETE|UPDATE) RESTRICT/)
      next if restricts && again(list_of_statements, started, position, by: Judge::C) == REFUSED
      left = again(list_of_statements, started, position, by: Judge::C, defers: true)
      false_error = false
      by_patched = ""
      unless left.empty? || left.includes?('|')
        by_patched = again(list_of_statements, started, position, by: Judge::Patched, defers: true)
        false_error = by_patched.includes?('|')
        left = "" if by_patched.empty?
      end
      if left.empty?
        cause = takes_a_parent_back?(list_of_statements, started, position) ? PARENT_TAKEN_BACK : valid_refused(list_of_statements, started, position)
        next Fault.new(sql, "refused, but no other row would be without its parent", cause, position: position)
      end
      unless left.includes?('|')
        next Fault.new(sql, "refused; C stops with #{left}", UNDECIDED, position: position) unless false_error
        next Fault.new(sql, "refused; patched C leaves #{by_patched}", WRONG_IN_PATCHED, position: position)
      end
      answer = again(list_of_statements, started, position, by: Judge::C)
      Fault.new(sql, "refused; C leaves #{answer}", WRONG_IN_C, position: position) if answer.includes?('|')
    end
  end

  # A refused statement leaves no other row without its parent. It is a step back
  # only when the last release accepts it from the same rows.
  private def self.valid_refused(list_of_statements : Array(String), first : Int32, last : Int32) : String
    answer = again(list_of_statements, first, last, by: Judge::Release)
    return right_by_the_rows(list_of_statements, first, last) || VALID_REFUSED if answer.empty?
    return REFUSED_BEFORE if answer == REFUSED
    answer.includes?('|') && !answer.includes?("malformed") ? STORED_BEFORE : STOPPED_BEFORE
  end

  # Why a refusal is right, or named, that the last release does not make.
  private def self.right_by_the_rows(list : Array(String), first : Int32, last : Int32) : String?
    sql, by_value = list[last], check
    if sql.starts_with?(/COMMIT|RELEASE/)
      return BELOW_ZERO if commits_when_clean?(list, first, last)
      return changed_rows_of_transaction(list, first, last).empty? ? nil : NEW_ROW
    end
    self.check = check_by_row(list)
    changed = again(list, first, last, by: Judge::Release)
    return unless changed.includes?('|')
    return NEW_ROW unless sql.starts_with?("UPDATE")
    # The row's id says which row it was, so an UPDATE of id is read by hand.
    return if names_set(sql).includes?("id")
    old = [] of String
    path = File.tempname("old", ".db")
    copy_before(list, first, last, path)
    connection = SQLiteQueryOracle::Connection.new(path)
    old = violations_in(connection)
    same = ->(line : String, other : String) { line.split('|').first(3) == other.split('|').first(3) }
    return NEW_ROW unless changed.split("; ").all? { |line| old.any? { |other| same.call(line, other) } }
    OLD_WRITES if sql.starts_with?("UPDATE OR REPLACE t SET") && list.any?(/\ACREATE TABLE t\(.* d [^,]*REFERENCES t\(\w+\) ON DELETE SET NULL/) &&
                  old.any? { |line| again(list[0...last] + [plain_update(sql, line.split('|')[1])], first, last, by: Judge::Release) == REFUSED }
  ensure
    self.check = by_value if by_value
    connection.try(&.close)
    File.delete?(path) if path
  end

  # The columns *sql* sets.
  def self.names_set(sql : String) : Array(String)
    sql[%r( SET (.*?)( WHERE .*)?\z), 1].split(", ").map(&.split(" = ").first)
  end

  # The UPDATE of the same columns without OR REPLACE, of one row, to values no
  # other row has. The row keeps its own key to its parent.
  def self.plain_update(sql : String, id : String) : String
    sets = names_set(sql).map_with_index { |name, offset| "#{name} = #{name == "d" ? "d" : 9001 + offset}" }
    "UPDATE t SET #{sets.join(", ")} WHERE id = #{id}"
  end

  # A query for the whole rows without a parent: table and column, the first
  # column (id), the value, then every column.
  def self.check_by_row(list_of_statements : Array(String)) : String
    parts = list_of_statements.flat_map do |sql|
      next [] of String unless table = sql[/\ACREATE TABLE (\w+)\(/, 1]?
      columns = {"t" => ["id", "a", "b", "d"], "c" => ["x", "y"]}[table]? || next [] of String
      columns = columns.select { |name| sql.matches?(/[(,] ?#{name}\b/) }
      sql.scan(/(?:\(|, )(\w+)[^,()]* REFERENCES (\w+)\((\w+)\)/).map do |key|
        "SELECT '#{table}.#{key[1]}', quote(#{columns.first}), quote(#{key[1]}), #{columns.join(" || ',' || ") { |name| "quote(#{name})" }} FROM #{table} NOT INDEXED WHERE #{key[1]} IS NOT NULL AND NOT EXISTS (SELECT 1 FROM #{key[2]} AS p NOT INDEXED WHERE +p.#{key[3]} = +#{table}.#{key[1]})"
      end
    end
    parts.empty? ? CHECK : parts.join(" UNION ALL ")
  end

  # The rows without a parent in the engine's transaction just before *last* that
  # were not there, whole, before it began.
  private def self.changed_rows_of_transaction(list : Array(String), first : Int32, last : Int32) : Array(String)
    ReplaceDifferential.with_pair do |pair|
      read = -> { violations(SQLiteQueryOracle.engine_query(pair.session, check_by_row(list))) }
      list[0...first].each { |sql| ReplaceDifferential.engine_step(pair, sql) }
      before = read.call
      list[first...last].each { |sql| ReplaceDifferential.engine_step(pair, sql) }
      new_ones(read.call, before)
    end
  end

  # The three conditions of #491's refused COMMIT: every row is sound (the
  # caller's), C refuses it from the same rows, and with the old rows without a
  # parent cleaned first the engine accepts it.
  private def self.commits_when_clean?(list : Array(String), first : Int32, last : Int32) : Bool
    return false unless changed_rows_of_transaction(list, first, last).empty?
    return false unless again(list, first, last, by: Judge::C) == REFUSED
    path = File.tempname("clean", ".db")
    copy_before(list, first, first, path)
    connection = SQLiteQueryOracle::Connection.new(path)
    return false if violations_in(connection).empty?
    clean(connection)
    connection.close
    session = SQLiteWriteOracle::Pair.open_session(path)
    settings = list[0...first].select { |sql| sql.starts_with?("PRAGMA") && !sql.starts_with?("PRAGMA defer") }
    answer = (settings + list[first..last]).map { |sql| SQLiteQueryOracle.engine_query(session, sql).error }.last
    SQLiteQueryOracle.engine_query(session, "ROLLBACK") if session.in_transaction?
    session.database.close
    answer.nil?
  ensure
    connection.try(&.close)
    File.delete?(path) if path
  end

  # *always* judges the rows even while foreign_keys is OFF, which proves that the
  # check finds a row without its parent whatever the engine refuses.
  def self.fault(list_of_statements : Array(String), always : Bool = false) : Fault?
    deferred = deferred_tables(list_of_statements)
    ReplaceDifferential.with_pair do |pair|
      reader = nil.as(SQLiteQueryOracle::Connection?)
      begin
        known = committed = [] of String
        started = 0
        rows = 0_i64.as(Int64?)
        list_of_statements.each_with_index do |sql, position|
          started = position unless pair.session.in_transaction?
          error = ReplaceDifferential.engine_step(pair, sql).first.outcome.error
          open = pair.session.in_transaction?
          next if sql.starts_with?("PRAGMA") && !open
          reader ||= SQLiteQueryOracle::Connection.new(pair.engine_path)
          found = open ? visible(pair.session, deferred) : violations_in(reader)
          # Rows that wait show up when defer_foreign_keys goes OFF or a savepoint
          # comes back: no statement wrote them, and the COMMIT judges them. One
          # that is refused leaves the transaction open and stores nothing.
          # A table that gets another name takes its rows along.
          if open && sql.starts_with?(/PRAGMA|ROLLBACK TO|COMMIT|RELEASE|ALTER TABLE/)
            known = found
            rows = number(pair, "SELECT count(*) FROM t") if pair.session.table("t")
            next
          end
          # What ends a transaction answers for every row since it began.
          known = committed if !open && sql.starts_with?(/COMMIT|RELEASE|ROLLBACK/)
          if (always || pair.session.foreign_keys?) && !(added = new_ones(found, known)).empty?
            text = "rows without a parent: #{added.join("; ")}"
            why = if hidden_by_an_old_orphan?(list_of_statements, started, position, found)
                    OLD_ORPHAN
                  elsif committed.empty? && own_value?(list_of_statements, started, position, added.join("; "))
                    OWN_VALUE
                  else
                    cause(list_of_statements, started, position, deleted_a_row?(pair, list_of_statements, sql, rows))
                  end
            released = again(list_of_statements, started, position, by: Judge::Release)
            why = STORED_TOO if why.starts_with?(NOT_KNOWN) && released == again(list_of_statements, started, position, by: Judge::Engine) && released.includes?('|')
            return Fault.new(sql, text, why, released, position)
          end
          known = found
          committed = found unless open
          next unless pair.session.table("t")
          before, rows = rows, number(pair, "SELECT count(*) FROM t")
          changes = number(pair, "SELECT changes()")
          return Fault.new(sql, "no answer to count(*) of t or changes()", NOT_COUNTED) unless before && rows && changes
          if error.nil? && (text = miscounted(list_of_statements, sql, before, rows, changes))
            return Fault.new(sql, text, NOT_KNOWN)
          end
        end
        # Undone, the rows are those from before the transaction, old ones included.
        ReplaceDifferential.engine_step(pair, "ROLLBACK") if pair.session.in_transaction?
        reader.try { |connection| orphan_at_the_end(connection, committed) || fault_of_file(connection, list_of_statements) }
      ensure
        reader.try(&.close)
      end
    end
  end

  # A row C finds without its parent when the workload is over, beside *known*.
  def self.orphan_at_the_end(connection : SQLiteQueryOracle::Connection, known : Array(String)) : Fault?
    added = new_ones(violations_in(connection), known)
    Fault.new("the last statement", "rows without a parent: #{added.join("; ")}", NOT_KNOWN) unless added.empty?
  end

  # What lists the rows without a parent. foreign_key_check names them by rowid,
  # and a statement may move a row that had no parent before; a workload with
  # such rows is judged by `check_by_value`.
  CHECK = "PRAGMA foreign_key_check"
  class_property check : String = CHECK

  # Judges the block's workload by value, or by foreign_key_check where the
  # values do not tell: a key that changes the type of its column compares by
  # affinity, and a table that is made again has other names for a while.
  def self.judging(list_of_statements : Array(String), & : -> T) : T forall T
    by_value = !key_changes_type?(list_of_statements) && list_of_statements.none?(&.matches?(/\A(ALTER|DROP) TABLE/))
    self.check = by_value ? check_by_value(list_of_statements) : CHECK
    yield
  ensure
    self.check = CHECK
  end

  # A query for the child values of the rows without a parent, read from the
  # rows alone: table, value, parent table. Both tables are scanned, for C and
  # the last release can damage an index (#382), which then hides a row.
  def self.check_by_value(list_of_statements : Array(String)) : String
    parts = list_of_statements.flat_map do |sql|
      next [] of String unless table = sql[/\ACREATE TABLE (\w+)\(/, 1]?
      sql.scan(/(?:\(|, )(\w+)[^,()]* REFERENCES (\w+)\((\w+)\)/).map do |key|
        "SELECT '#{table}', +#{key[1]}, '#{key[2]}' FROM #{table} NOT INDEXED WHERE #{key[1]} IS NOT NULL AND NOT EXISTS (SELECT 1 FROM #{key[2]} AS p NOT INDEXED WHERE +p.#{key[3]} = +#{table}.#{key[1]})"
      end
    end
    parts.empty? ? CHECK : parts.join(" UNION ALL ")
  end

  private def self.violations(result : SQLiteQueryOracle::Outcome) : Array(String)
    # The value check names every table, and the first ones are created alone.
    return [] of String if check != CHECK && result.error.try(&.starts_with?("no such table"))
    result.error.try { |error| raise "#{check} failed: #{error}" }
    result.list_of_rows.map(&.map { |value| value.nil? ? "NULL" : value.to_s }.join("|"))
  end

  # C's foreign_key_check looks at the tables the connection knows, and reads the
  # schema again only for one with a foreign key. A connection opened before the
  # tables were created would answer "none" for ever, so read the schema first.
  def self.violations_in(connection : SQLiteQueryOracle::Connection) : Array(String)
    connection.query("SELECT count(*) FROM sqlite_schema")
    violations(connection.query(check))
  end

  # The lines *found* has more often than *known*.
  private def self.new_ones(found : Array(String), known : Array(String)) : Array(String)
    counts = known.tally
    found.tally.select { |line, count| count > (counts[line]? || 0) }.keys
  end

  # The number *sql* asks the engine for, or nil when it gives none.
  def self.number(pair : SQLiteWriteOracle::Pair, sql : String) : Int64?
    SQLiteQueryOracle.engine_query(pair.session, sql).list_of_rows.first?.try(&.first?).to_s[/-?\d+/]?.try(&.to_i64)
  end

  # changes() counts the rows an INSERT or UPDATE wrote, not those a REPLACE,
  # a trigger or a foreign key action wrote or deleted. A trigger can write any
  # number of rows, so a workload with one is left out. Without one, only a
  # REPLACE and its cascades make rows fewer than changes() says.
  private def self.miscounted(list_of_statements : Array(String), sql : String, before : Int64, after : Int64, changes : Int64) : String?
    return if list_of_statements.any?(&.starts_with?("CREATE TRIGGER"))
    replaces = sql.includes?("REPLACE") || list_of_statements.any?(&.matches?(/\ACREATE TABLE.*ON CONFLICT REPLACE/))
    wrong = if sql.matches?(/\AUPDATE (OR \w+ )?t /)
              after > before || (!replaces && after != before)
            elsif sql.matches?(/\A(INSERT|REPLACE) (OR \w+ )?INTO t\(/)
              after - before > changes || (!replaces && !sql.includes?("DO UPDATE") && after - before != changes)
            end
    "#{before} rows before, #{after} after, changes() #{changes}" if wrong
  end

  private def self.fault_of_file(connection : SQLiteQueryOracle::Connection, list_of_statements : Array(String)) : Fault?
    unique_keys(connection).each do |(name, terms, condition)|
      filter = (terms.map { |term| "(#{term}) IS NOT NULL" } << condition).reject(&.empty?).join(" AND ")
      groups = connection.query("SELECT count(*) FROM t NOT INDEXED WHERE #{filter} GROUP BY #{terms.join(", ") { |term| "+(#{term})" }} HAVING count(*) > 1")
      if text = groups.error || ("rows with one key" unless groups.list_of_rows.empty?)
        return Fault.new("the last statement", "#{name}: #{text}", NOT_KNOWN)
      end
    end
    check = connection.query("PRAGMA integrity_check")
    text = check.error || check.list_of_rows.map(&.first.to_s).join("; ")
    Fault.new("the last statement", text, NOT_KNOWN) unless text == "ok"
  end

  # The unique keys of t: name, terms and the WHERE of a partial index. Every
  # column of these workloads has the collation BINARY.
  private def self.unique_keys(connection : SQLiteQueryOracle::Connection) : Array({String, Array(String), String})
    keys = [] of {String, Array(String), String}
    keys << {"rowid", ["rowid"], ""} unless connection.query("SELECT rowid FROM t").error
    connection.query("SELECT l.name, group_concat(i.name) FROM pragma_index_list('t') l, pragma_index_info(l.name) i WHERE l.origin <> 'c' GROUP BY 1").list_of_rows.each do |row|
      keys << {row[0].to_s, row[1].to_s.split(','), ""}
    end
    connection.query("SELECT name, sql FROM sqlite_schema WHERE type = 'index' AND sql LIKE 'CREATE UNIQUE INDEX%'").list_of_rows.each do |row|
      parts = row[1].to_s.match(/ON t\((.*?)\)(?: WHERE (.*))?\z/) || raise "not read: #{row[1]}"
      terms = terms_of(parts[1])
      keys << {row[0].to_s, terms, parts[2]? || ""}
    end
    keys
  end

  # The terms of an index's list, cut at the commas outside parentheses.
  private def self.terms_of(list : String) : Array(String)
    terms = [""]
    depth = 0
    list.each_char do |character|
      depth += {'(' => 1, ')' => -1}[character]? || 0
      character == ',' && depth == 0 ? (terms << "") : (terms[-1] += character)
    end
    terms.map(&.strip.rchop(" DESC"))
  end

  # The statement runs once more on a copy of the engine's file as it was before
  # it (before its transaction, when the fault shows at a COMMIT), with one thing
  # changed at a time:
  #
  # - C refuses it for the foreign key: the fault is the engine's alone.
  # - An index over the child column and the keys lets C read the children
  #   without the row's own old copy. Refused then: that copy was counted.
  # - SET DEFAULT on t's key does what SET NULL does, for d has no default, but
  #   C and the engine leave out a new row's check only for SET NULL
  #   (isSetNullAction). The engine refuses it then: that skip, which is #421.
  # - NO ACTION on t's key. The engine refuses it then, and the statement is an
  #   UPDATE whose REPLACE deletes a row: it deleted the row's parent, #422.
  private def self.cause(list_of_statements : Array(String), first : Int32, last : Int32, deleted : Bool) : String
    return C_REFUSES if again(list_of_statements, first, last, by: Judge::C) == REFUSED
    return OWN_COPY if again(list_of_statements, first, last, by: Judge::C, changes: own_copy_index(list_of_statements)) == REFUSED
    form = replace_form(list_of_statements, list_of_statements[last])
    return "#{SKIPPED_CHECK}, #{form || "no REPLACE"}" if again(list_of_statements, first, last, by: Judge::Engine, changes: NO_SET_NULL) == REFUSED
    if made_by_a_trigger?(list_of_statements, first, last)
      return IGNORED if list_of_statements.any?(/\ACREATE TRIGGER .*RAISE\(IGNORE\)/)
      return TRIGGER if changes_t_in_a_trigger?(list_of_statements)
    end
    if form && deleted && list_of_statements[last].starts_with?("UPDATE") && again(list_of_statements, first, last, by: Judge::Engine, changes: NO_ACTION) == REFUSED
      return "#{OWN_PARENT}, #{form}"
    end
    NOT_KNOWN
  end

  # #491: C and the engine count rows without a parent instead of looking for
  # them. An old one that gains a parent, is changed or is deleted takes one off
  # the count and hides a new one. Named only when all three hold:
  #
  # 1. There was an old one just before the transaction (before the statement
  #    outside one).
  # 2. As many old ones went as new ones came, among the keys that share a count.
  # 3. From the same rows with the old ones cleaned, the engine stores none.
  OLD_ORPHAN = "#491: an old row without a parent evened out the count"

  def self.hidden_by_an_old_orphan?(list : Array(String), first : Int32, last : Int32, found : Array(String)) : Bool
    path = File.tempname("old", ".db")
    copy_before(list, first, first, path)
    connection = SQLiteQueryOracle::Connection.new(path)
    old = violations_in(connection)
    waits_all = list[first..last].any?("PRAGMA defer_foreign_keys = ON")
    return false unless evened_out?(old, found, waits_all ? nil : deferred_tables(list))
    clean(connection)
    return false unless violations_in(connection).empty? && connection.query("PRAGMA foreign_key_check").list_of_rows.empty?
    connection.close
    session = SQLiteWriteOracle::Pair.open_session(path)
    list[0...first].each { |sql| SQLiteQueryOracle.engine_query(session, sql) if sql.starts_with?("PRAGMA") && !sql.starts_with?("PRAGMA defer") }
    list[first..last].each { |sql| SQLiteQueryOracle.engine_query(session, sql) }
    left = [] of String
    if session.in_transaction?
      left = visible(session, deferred_tables(list))
      # Nothing may be left when it is committed either.
      SQLiteQueryOracle.engine_query(session, "COMMIT")
      SQLiteQueryOracle.engine_query(session, "ROLLBACK") if session.in_transaction?
    end
    session.database.close
    connection = SQLiteQueryOracle::Connection.new(path)
    left.empty? && violations_in(connection).empty?
  ensure
    connection.try(&.close)
    File.delete?(path) if path
  end

  # Whether at least as many rows without a parent went from *old* as came in
  # *found*. The immediate keys share one count and the deferred ones another; with
  # defer_foreign_keys ON (nil) all share one.
  def self.evened_out?(old : Array(String), found : Array(String), deferred : Array(String)?) : Bool
    return false if old.empty?
    came, went = missing(found, old), missing(old, found)
    [true, false].all? do |waits|
      of_this_count = ->(line : String) { (deferred.nil? || deferred.includes?(line.split('|').first)) == waits }
      came.count(&of_this_count) <= went.count(&of_this_count)
    end
  end

  # The lines *some* has more often than *others*, each as often as that.
  private def self.missing(some : Array(String), others : Array(String)) : Array(String)
    counts = others.tally
    some.tally.flat_map { |line, count| Array.new(Math.max(0, count - (counts[line]? || 0)), line) }
  end

  # Gives every row without a parent NULL for its key, until there is none. No
  # trigger may see it.
  private def self.clean(connection : SQLiteQueryOracle::Connection) : Nil
    connection.query("PRAGMA foreign_keys = OFF")
    triggers = connection.query("SELECT name, sql FROM sqlite_schema WHERE type = 'trigger'").list_of_rows
    triggers.each { |row| connection.query("DROP TRIGGER #{row[0]}") }
    keys = connection.query("SELECT m.name, f.\"from\", f.\"table\", coalesce(f.\"to\", 'id') FROM sqlite_schema m, pragma_foreign_key_list(m.name) f WHERE m.type = 'table'").list_of_rows
    10.times do
      break if connection.query("PRAGMA foreign_key_check").list_of_rows.empty?
      keys.each do |key|
        table, column = key[0], key[1]
        connection.query("UPDATE #{table} SET #{column} = NULL WHERE #{column} IS NOT NULL AND NOT EXISTS (SELECT 1 FROM #{key[2]} AS p NOT INDEXED WHERE p.#{key[3]} = #{table}.#{column})").error.try { |error| raise "clean #{table}: #{error}" }
      end
    end
    triggers.each { |row| connection.query(row[1].to_s) }
  end

  def self.deferred_tables(list_of_statements : Array(String)) : Array(String)
    list_of_statements.compact_map { |sql| sql[/\ACREATE TABLE (\w+)\(.*DEFERRABLE INITIALLY DEFERRED/, 1]? }
  end

  # The rows without a parent in an open transaction that no key waits for.
  private def self.visible(session : Grant::SQLiteEngine::Query::Session, deferred : Array(String)) : Array(String)
    violations(SQLiteQueryOracle.engine_query(session, check)).reject { |line| session.defer_foreign_keys? || deferred.includes?(line.split('|').first) }
  end

  # A row that is its own parent only before its values are converted to the
  # column's types: C, the last release and the engine store the same.
  OWN_VALUE = "a new row is its own parent before its values are converted; C and the last release store it too"

  private def self.own_value?(list : Array(String), first : Int32, last : Int32, stored : String) : Bool
    return false unless key_changes_type?(list) && !stored.empty? && list[last].matches?(/\A(INSERT|REPLACE|UPDATE)\b.*\bt\b/)
    [Judge::C, Judge::Release].all? { |judge| again(list, first, last, by: judge) == stored }
  end

  # C stores the same row without its parent, and none without the triggers.
  private def self.made_by_a_trigger?(list_of_statements : Array(String), first : Int32, last : Int32) : Bool
    return false unless list_of_statements.any?(&.starts_with?("CREATE TRIGGER"))
    again(list_of_statements, first, last, by: Judge::C) == again(list_of_statements, first, last, by: Judge::Engine) &&
      again(list_of_statements, first, last, by: Judge::C, changes: NO_TRIGGER).in?("", REFUSED)
  end

  # Whether a trigger updates t, which the statement may be writing.
  def self.changes_t_in_a_trigger?(list_of_statements : Array(String)) : Bool
    list_of_statements.any? { |sql| sql.starts_with?("CREATE TRIGGER") && sql.split("BEGIN", 2).last.matches?(/\bUPDATE (OR \w+ )?t\b/) }
  end

  # Whether a trigger writes or deletes rows of t.
  def self.writes_t_in_a_trigger?(list_of_statements : Array(String)) : Bool
    list_of_statements.any? { |sql| sql.starts_with?("CREATE TRIGGER") && sql.split("BEGIN", 2).last.matches?(/\b(UPDATE (OR \w+ )?|INTO |DELETE FROM )t\b/) }
  end

  def self.changed_key(text : String) : Array(String)
    ["PRAGMA writable_schema = ON", "UPDATE sqlite_schema SET sql = #{text} WHERE name = 't'", "PRAGMA writable_schema = RESET"]
  end

  NO_TRIGGER  = ["DROP TRIGGER IF EXISTS r0", "DROP TRIGGER IF EXISTS r1"]
  NO_SET_NULL = changed_key("replace(sql, 'SET NULL', 'SET DEFAULT')")
  NO_ACTION   = changed_key("replace(replace(sql, 'ON DELETE SET NULL', ''), 'ON DELETE SET DEFAULT', '')")

  # Where the REPLACE of #421 and #422 stands, or nil when *sql* makes none.
  def self.replace_form(list_of_statements : Array(String), sql : String) : String?
    table = list_of_statements.find(&.starts_with?("CREATE TABLE t(")) || return
    return unless table.matches?(/ d REFERENCES t\(\w+\) ON DELETE SET (NULL|DEFAULT)/)
    clause = table.matches?(/(UNIQUE|PRIMARY KEY(\([^)]*\))?) ON CONFLICT REPLACE/)
    return "REPLACE in the statement" if replaces?(sql, clause) && sql.includes?("REPLACE")
    return "REPLACE by a column's clause" if replaces?(sql, clause)
    triggers = list_of_statements.select(&.starts_with?("CREATE TRIGGER"))
    "REPLACE in a trigger" if triggers.any? { |trigger| trigger.split("BEGIN", 2).last.split(';').any? { |write| replaces?(write.strip, clause) } }
  end

  private def self.replaces?(write : String, clause : Bool) : Bool
    write.matches?(/\A(REPLACE INTO|INSERT OR REPLACE INTO|UPDATE OR REPLACE) t\b/) || (clause && write.matches?(/\A(INSERT INTO|UPDATE) t\b/))
  end

  # Whether *sql* left fewer rows than it wrote. A trigger can hide that, so with
  # one the statement's form alone decides.
  private def self.deleted_a_row?(pair : SQLiteWriteOracle::Pair, list_of_statements : Array(String), sql : String, before : Int64?) : Bool
    return true if list_of_statements.any?(&.starts_with?("CREATE TRIGGER"))
    return false unless pair.session.table("t")
    after, changes = number(pair, "SELECT count(*) FROM t"), number(pair, "SELECT changes()")
    return false unless before && after && changes
    sql.starts_with?("UPDATE") ? after < before : after - before < changes
  end

  def self.own_copy_index(list_of_statements : Array(String)) : Array(String)
    columns = list_of_statements.any?(/\ACREATE TABLE t\(.*, b\b/) ? "d, a, b, id" : "d, a, id"
    ["DROP INDEX IF EXISTS plain_d", "DROP INDEX IF EXISTS partial_e", "CREATE INDEX own_copy ON t(#{columns})"]
  end

  REFUSED = "refused for a foreign key"

  # Who runs a statement again: pinned C, C with the recheck rule of #382 (which
  # has no false UNIQUE error), the tested engine, or the last release.
  enum Judge
    C
    Patched
    Engine
    Release
  end

  # What became of the statement: REFUSED, another error, or the violations that
  # were not there before it.
  # With *defers* every key waits, so nothing is refused for one.
  def self.again(list_of_statements : Array(String), first : Int32, last : Int32, by judge : Judge, changes : Array(String) = [] of String, defers : Bool = false) : String
    path = File.tempname("again", ".db")
    copied = copy_before(list_of_statements, first, last, path)
    # COMMIT and ROLLBACK turn defer_foreign_keys off, so only the open
    # transaction's own setting counts.
    pragmas = list_of_statements[0...copied.from].select(&.starts_with?("PRAGMA"))
    settings = pragmas.reject(&.starts_with?("PRAGMA defer"))
    waits = copied.begins ? list_of_statements[first...copied.from].select(&.starts_with?("PRAGMA defer")).last(1) : [] of String
    connection = SQLiteQueryOracle::Connection.new(path)
    known = violations_in(connection)
    changes.each { |sql| connection.query(sql).error.try { |error| raise "#{sql}: #{error}" } }
    steps = settings + (copied.begins || defers ? ["BEGIN"] : [] of String) + waits + list_of_statements[copied.from..last]
    steps.insert(-2, "PRAGMA defer_foreign_keys = ON") if defers
    open = copied.open || defers
    steps << "ROLLBACK" if open
    case judge
    in .c?
      answers = steps.map { |sql| {connection.query(sql).error, open ? violations_in(connection) : nil} }
    in .engine?
      connection.close
      session = SQLiteWriteOracle::Pair.open_session(path)
      answers = steps.map { |sql| {SQLiteQueryOracle.engine_query(session, sql).error, open ? violations(SQLiteQueryOracle.engine_query(session, check)) : nil} }
      session.database.close
      connection = SQLiteQueryOracle::Connection.new(path)
    in .release?, .patched?
      connection.close
      answers = answers_of(judge.release? ? [ENV["RELEASED"]] : [ENV["PATCHED"], "run"], path, steps)
      connection = SQLiteQueryOracle::Connection.new(path)
    end
    error, found = answers[open ? -2 : -1]
    return error.includes?("FOREIGN KEY") ? REFUSED : error if error
    return "not known: its foreign_key_check fails" if open && found.nil?
    new_ones((open ? found : nil) || violations_in(connection), known).join("; ")
  ensure
    connection.try(&.close)
    File.delete?(path) if path
  end

  # Runs *steps* on the file at *path* with *command*: the last release
  # (`released.cr`), or `gate run` built against patched C.
  private def self.answers_of(command : Array(String), path : String, steps : Array(String)) : Array({String?, Array(String)?})
    output = IO::Memory.new
    status = Process.run(command.first, command[1..] + [path, check], input: IO::Memory.new(steps.to_json), output: output, error: Process::Redirect::Inherit)
    raise "#{command.first} failed after #{steps.last}" unless status.success?
    Array({String?, Array(String)?}).from_json(output.to_s)
  end

  # What C, the one this program is linked to, answers for *steps* on *path*.
  def self.answers_of_c(path : String, steps : Array(String), with check : String) : Array({String?, Array(String)?})
    self.check = check
    connection = SQLiteQueryOracle::Connection.new(path)
    steps.map { |sql| {connection.query(sql).error, violations_in(connection).as(Array(String)?)} }
  ensure
    connection.try(&.close)
  end

  # A copy of the engine's file from before statement *from*. *begins*: that
  # statement ran in a transaction, which is committed in the file and has to
  # begin again. *open*: the last statement leaves a transaction open.
  record Copied, from : Int32, begins : Bool, open : Bool

  # Copies the engine's file as it was before *last*, its transaction committed.
  # When that COMMIT is refused the rows are read out of the open transaction, so
  # *last* alone runs again in any case. When *last* ends the transaction, the
  # copy is from before *first*, where the transaction began.
  private def self.copy_before(list_of_statements : Array(String), first : Int32, last : Int32, path : String) : Copied
    ends = list_of_statements[last].starts_with?(/COMMIT|RELEASE/)
    unless ends
      begins = false
      ReplaceDifferential.with_pair do |pair|
        list_of_statements[0...last].each { |sql| ReplaceDifferential.engine_step(pair, sql) }
        begins = pair.session.in_transaction?
        if !begins || ReplaceDifferential.engine_step(pair, "COMMIT").first.outcome.error.nil?
          File.copy(pair.engine_path, path)
        else
          write_rows(pair.session, path)
        end
      end
      return Copied.new(last, begins, begins)
    end
    ReplaceDifferential.with_pair do |pair|
      list_of_statements[0...first].each { |sql| ReplaceDifferential.engine_step(pair, sql) }
      raise "a transaction is open before #{list_of_statements[first]}" if pair.session.in_transaction?
      File.copy(pair.engine_path, path)
    end
    Copied.new(first, false, false)
  end

  # Writes the schema and the rows *session* sees, those without a parent
  # included, to a new file at *path*, with C and foreign_keys OFF.
  private def self.write_rows(session : Grant::SQLiteEngine::Query::Session, path : String) : Nil
    read = ->(sql : String) { SQLiteQueryOracle.engine_query(session, sql).tap { |result| result.error.try { |error| raise "#{sql}: #{error}" } }.list_of_rows }
    schema = read.call("SELECT type, name, sql FROM sqlite_schema WHERE sql IS NOT NULL")
    connection = SQLiteQueryOracle::Connection.new(path)
    write = ->(sql : String) { connection.query(sql).tap { |result| result.error.try { |error| raise "#{sql}: #{error}" } }.list_of_rows }
    tables, others = schema.partition { |row| row[0] == "table" }
    tables.each do |row|
      write.call(row[2].to_s)
      columns = write.call("SELECT name FROM pragma_table_info('#{row[1]}')").map(&.first.to_s)
      columns.unshift("rowid") unless row[2].to_s.ends_with?("WITHOUT ROWID")
      read.call("SELECT #{columns.join(", ") { |column| "quote(#{column})" }} FROM #{row[1]}").each do |values|
        write.call("INSERT INTO #{row[1]}(#{columns.join(", ")}) VALUES (#{values.join(", ")})")
      end
    end
    others.each { |row| write.call(row[2].to_s) }
  ensure
    connection.try(&.close)
  end
end
