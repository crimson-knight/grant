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
  OWN_COPY  = "#471's cause: the old copy of the row was counted as a child"
  SET_NULL  = "#421 or #422"
  C_REFUSES = "not known; C leaves no such row"
  NOT_KNOWN = "not known"

  # A fault after *statement*, with its cause when it is known.
  record Fault, statement : String, text : String, cause : String

  def self.fault(list_of_statements : Array(String)) : Fault?
    deferred = list_of_statements.compact_map { |sql| sql[/\ACREATE TABLE (\w+)\(.*DEFERRABLE INITIALLY DEFERRED/, 1]? }
    ReplaceDifferential.with_pair do |pair|
      reader = nil.as(SQLiteQueryOracle::Connection?)
      begin
        known = [] of String
        started = 0
        rows = 0_i64
        list_of_statements.each_with_index do |sql, position|
          started = position unless pair.session.in_transaction?
          error = ReplaceDifferential.engine_step(pair, sql).first.outcome.error
          open = pair.session.in_transaction?
          next if sql.starts_with?("PRAGMA")
          reader ||= SQLiteQueryOracle::Connection.new(pair.engine_path)
          found = open ? violations(SQLiteQueryOracle.engine_query(pair.session, CHECK)) : violations(reader.query(CHECK))
          found.reject! { |line| pair.session.defer_foreign_keys? || deferred.includes?(line.split('|').first) } if open
          if pair.session.foreign_keys? && !(added = new_ones(found, known)).empty?
            return Fault.new(sql, "rows without a parent: #{added.join("; ")}", cause(list_of_statements, started, position))
          end
          known = found
          next unless pair.session.table("t")
          before, rows = rows, number(pair, "SELECT count(*) FROM t")
          if error.nil? && (text = miscounted(list_of_statements, sql, before, rows, number(pair, "SELECT changes()")))
            return Fault.new(sql, text, NOT_KNOWN)
          end
        end
        ReplaceDifferential.engine_step(pair, "ROLLBACK") if pair.session.in_transaction?
        reader.try { |connection| fault_of_file(connection, list_of_statements) }
      ensure
        reader.try(&.close)
      end
    end
  end

  CHECK = "PRAGMA foreign_key_check"

  private def self.violations(result : SQLiteQueryOracle::Outcome) : Array(String)
    result.list_of_rows.map(&.map { |value| value.nil? ? "NULL" : value.to_s }.join("|"))
  end

  # The lines *found* has more often than *known*.
  private def self.new_ones(found : Array(String), known : Array(String)) : Array(String)
    counts = known.tally
    found.tally.select { |line, count| count > (counts[line]? || 0) }.keys
  end

  private def self.number(pair : SQLiteWriteOracle::Pair, sql : String) : Int64
    SQLiteQueryOracle.engine_query(pair.session, sql).list_of_rows.first.first.to_s[/-?\d+/].to_i64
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

  # C goes on from the engine's file as it was before the statement, or before
  # its transaction. It stores the row without a parent as well, and refuses it
  # as soon as an index over the child column and the keys lets it read the
  # children without the row's own old copy: then that copy was counted.
  private def self.cause(list_of_statements : Array(String), first : Int32, last : Int32) : String
    return C_REFUSES if violations_of_c(list_of_statements, first, last, [] of String).empty?
    return OWN_COPY if violations_of_c(list_of_statements, first, last, OWN_COPY_INDEX).empty?
    set_null = list_of_statements.any?(&.matches?(/CREATE TABLE t\(.* d REFERENCES t\(\w+\) ON DELETE SET NULL/))
    replaces = list_of_statements.any?(&.includes?("REPLACE"))
    set_null && replaces ? SET_NULL : NOT_KNOWN
  end

  OWN_COPY_INDEX = ["DROP INDEX IF EXISTS plain_d", "DROP INDEX IF EXISTS partial_e", "CREATE INDEX own_copy ON t(d, a, b, id)"]

  private def self.violations_of_c(list_of_statements : Array(String), first : Int32, last : Int32, list_of_indexes : Array(String)) : Array(String)
    path = File.tempname("own_copy", ".db")
    ReplaceDifferential.with_pair do |pair|
      list_of_statements[0...first].each { |sql| ReplaceDifferential.engine_step(pair, sql) }
      File.copy(pair.engine_path, path)
    end
    connection = SQLiteQueryOracle::Connection.new(path)
    settings = list_of_statements[0...first].select(&.starts_with?("PRAGMA"))
    (settings + list_of_indexes + list_of_statements[first..last]).each { |sql| connection.query(sql) }
    violations(connection.query(CHECK))
  ensure
    connection.try(&.close)
    File.delete?(path) if path
  end
end
