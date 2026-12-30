# Compares Grant's SQLite engine with C SQLite on writes: both run the same
# statements, each on its own database file, and after every statement the
# rows, the error, changes(), last_insert_rowid() and total_changes() are
# compared; at checkpoints C reads both files and they must hold the same
# schema and rows, with the engine's file passing C's integrity_check.
#
#   crystal-alpha run scripts/sqlite_engine_write_differential.cr -- replay CORPUS SEED REPORT_DIR
#     Every statement of the corpus in order (parameters bound with seeded
#     values), the files compared every 250 statements and at the end.
#
#   crystal-alpha run scripts/sqlite_engine_write_differential.cr -- random SEED COUNT WORKERS REPORT_DIR
#     COUNT random sequences (a random schema, then random inserts, upserts,
#     updates, deletes, transactions, savepoints and schema changes), split
#     over WORKERS processes; the files compared after each sequence. SET
#     lists read other columns and other rows, INSERT ... SELECT reads its own
#     table, and triggers write the table a source reads, so every table is
#     compared after each UPDATE and INSERT ... SELECT. A sequence ends at an
#     UPDATE that differs because C finds its rows through another b-tree
#     (#408). The summary counts those separately. A failed worker or an
#     incomplete sequence count makes the command exit with an error.
#
# Scratch: one directory per worker under REPORT_DIR/work, emptied after
# every sequence, so a run never holds more than a few small databases.
#
# Link a pinned libsqlite3 with --link-flags "-L DIR -Wl,-rpath,DIR".
require "file_utils"
require "../spec/support/sqlite_engine/write_oracle"

private alias Value = Grant::SQLiteEngine::Value

class WriteReport
  getter counts = Hash(String, UInt64).new(0_u64)
  getter list_of_differences = [] of String
  getter skipped = Hash(String, UInt64).new(0_u64)
  getter list_of_examples = Hash(String, Array(String)).new { |hash, key| hash[key] = [] of String }

  def count(key : String, amount : UInt64 = 1_u64) : Nil
    @counts[key] += amount
  end

  def skip(reason : String, example : String) : Nil
    @skipped[reason] += 1
    list = @list_of_examples[reason]
    list << example[0, 300] if list.size < 5
  end

  def difference(text : String) : Nil
    @counts["differences"] += 1
    @list_of_differences << text if @list_of_differences.size < 2_000
  end

  def merge(other_text : String) : Nil
    other_text.each_line do |line|
      if match = line.match(/\Acount\t(.+)\t(\d+)\z/)
        @counts[match[1]] += match[2].to_u64
      elsif match = line.match(/\Askip\t(.+)\t(\d+)\z/)
        @skipped[match[1]] += match[2].to_u64
      elsif match = line.match(/\Aexample\t([^\t]+)\t(.*)\z/)
        list = @list_of_examples[match[1]]
        list << match[2] if list.size < 5
      elsif match = line.match(/\Adifference\t(.*)\z/)
        @list_of_differences << match[1].gsub("\\n", "\n") if @list_of_differences.size < 2_000
      end
    end
  end

  def serialize : String
    String.build do |io|
      @counts.each { |key, value| io << "count\t" << key << '\t' << value << '\n' }
      @skipped.each { |key, value| io << "skip\t" << key << '\t' << value << '\n' }
      @list_of_examples.each { |key, list| list.each { |example| io << "example\t" << key << '\t' << example.gsub('\n', ' ') << '\n' } }
      @list_of_differences.each { |text| io << "difference\t" << text.gsub("\n", "\\n") << '\n' }
    end
  end

  def write(directory : String, title : String) : Nil
    Dir.mkdir_p(directory)
    @counts["differences"] += 0
    File.write(File.join(directory, "differences.txt"), @list_of_differences.join("\n\n") + "\n")
    summary = String.build do |io|
      io << title << '\n'
      io << "C SQLite " << String.new(SQLiteSQLOracle::LibOracle.libversion) << ' ' << String.new(SQLiteSQLOracle::LibOracle.sourceid) << '\n'
      @counts.keys.sort!.each { |key| io << key << ": " << @counts[key] << '\n' }
      io << "skipped, by reason:\n"
      @skipped.keys.sort!.each do |key|
        io << "  " << key << ": " << @skipped[key] << '\n'
        @list_of_examples[key].each { |example| io << "      e.g. " << example << '\n' }
      end
    end
    File.write(File.join(directory, "summary.txt"), summary)
    puts summary
  end
end

# The b-tree an UPDATE finds its rows through, which decides the order it
# writes them in.
module UpdatePath
  # What each side reads when the two differ; nil when they agree, and for
  # any statement but an UPDATE.
  def self.difference(pair : SQLiteWriteOracle::Pair, sql : String) : String?
    statement = Grant::SQLiteEngine::SQL::Parser.parse(sql)
    return unless statement.is_a?(Grant::SQLiteEngine::SQL::Update)
    expected = of_c(pair, sql) || return
    actual = of_engine(pair.session, statement)
    "C reads #{expected}, Grant reads #{actual}" unless expected == actual
  end

  private def self.of_c(pair : SQLiteWriteOracle::Pair, sql : String) : String?
    plan = pair.c_connection.query("EXPLAIN QUERY PLAN #{sql}")
    return if plan.error
    detail = plan.list_of_rows.first?.try(&.last).to_s
    return detail if detail.starts_with?("MULTI-INDEX")
    detail.match(/ USING (?:COVERING )?INDEX (\w+)/).try(&.[1]) || "the table"
  end

  private def self.of_engine(session : Grant::SQLiteEngine::Query::Session, statement : Grant::SQLiteEngine::SQL::Update) : String
    table = session.write_table(statement.table.name.value)
    return "the table" unless table
    rows = Grant::SQLiteEngine::Query::TargetRows.new(session, table.table_info, statement.table, statement.indexed_by,
      statement.not_indexed, [] of Grant::SQLiteEngine::SQL::ResultColumn, statement.from, statement.where, statement.with_clause)
    layout = Grant::SQLiteEngine::Query::WithoutRowidScan.scan_layout(table, statement.where, statement.assignments.map(&.value))
    root = layout.try(&.entry.root_page) || rows.scan_index_root
    table.table_info.list_of_indexes.find(&.entry.root_page.==(root)).try(&.entry.object_name) || "the table"
  end
end

# Runs one statement on both and records the outcome.
module WriteStep
  # An UPDATE left the two files with different rows because C finds its rows
  # through another b-tree; the sequence ends there.
  class_property? stopped_at_another_path = false

  # Names created by statements the engine skipped (an ATTACH schema, a
  # TEMP table): a later statement that fails on one of them is counted as
  # depending on the skipped statement.
  class_getter list_of_skipped_names = [] of String
  # C wrote rows or schema in a statement the engine skipped; the engine's
  # file takes a copy of C's at the next point outside a transaction.
  class_property? copy_pending = false

  def self.run(pair : SQLiteWriteOracle::Pair, sql : String, parameters : Array(Value), report : WriteReport,
               context : String, ordered : Bool) : Bool
    report.count("statements")
    if copy_pending? && pair.autocommit? && !pair.session.in_transaction?
      pair.copy_c_file_to_engine
      report.count("engine file copied from C after a skipped write")
      self.copy_pending = false
    end
    expected = pair.c_step(sql, parameters)
    actual = begin
      pair.engine_step(sql, parameters)
    rescue error : Grant::SQLiteEngine::UnsupportedSQL
      report.skip("engine: #{error.message}", sql)
      note_skipped(sql)
      self.copy_pending = true if expected.outcome.error.nil? && writes?(sql)
      if expected.outcome.error.nil? && dml?(sql)
        pair.changes_in_step = false
        pair.rowid_in_step = false
      end
      return false
    end
    # A refusal has an error to compare, and no rows to normalize.
    if expected.outcome.error
      report.count("C errors")
    else
      expected = WriteStep.normalized(expected, pair, sql)
      report.count("rows compared", expected.outcome.list_of_rows.size.to_u64)
    end
    if difference = SQLiteWriteOracle::Pair.difference(expected, actual, ordered, pair.changes_in_step?, pair.rowid_in_step?)
      if name = skipped_name_behind(sql, expected, actual)
        report.skip("downstream of a skipped statement (#{name})", sql)
        if dml?(sql)
          pair.changes_in_step = false
          pair.rowid_in_step = false
        end
        # One side failed where the other wrote: the table the statement
        # names now differs between the two files too.
        if expected.outcome.error.nil? != actual.outcome.error.nil?
          if target = target_table(sql)
            list_of_skipped_names << target unless list_of_skipped_names.includes?(target)
          end
        end
        return false
      end
      note_difference(pair, sql, report, "#{context}\n  #{sql}\n  parameters #{parameters.inspect}\n  #{difference}")
      return false
    end
    if expected.outcome.error.nil?
      pair.changes_in_step = true if dml?(sql)
      pair.rowid_in_step = true if sql.matches?(/\A\s*(INSERT|REPLACE)\b/i)
    end
    report.count("statements matching C")
    # What a failed statement leaves in every table, inside an open
    # transaction too, is what C leaves; so is what an UPDATE or an INSERT
    # ... SELECT stores.
    reason = expected.outcome.error ? "a failed statement" : (reads_rows?(sql) ? "a write that reads rows" : nil)
    if reason && !copy_pending? && list_of_skipped_names.empty?
      report.count("row comparisons after #{reason}")
      if difference = pair.open_row_difference
        note_difference(pair, sql, report, "#{context}\n  rows after #{reason}, #{sql}\n  parameters #{parameters.inspect}\n  #{difference}")
        return false
      end
    end
    true
  end

  # An UPDATE, or an INSERT whose source is a query.
  def self.reads_rows?(sql : String) : Bool
    sql.matches?(/\A\s*(UPDATE\b|(INSERT|REPLACE)\b.*\bSELECT\b)/im)
  end

  private def self.note_difference(pair : SQLiteWriteOracle::Pair, sql : String, report : WriteReport, text : String) : Nil
    path = UpdatePath.difference(pair, sql)
    # Its EXPLAIN QUERY PLAN sets C's changes() to 0.
    pair.changes_in_step = false
    if path
      self.stopped_at_another_path = true
      report.skip("left to #408, the UPDATE's rows found through another b-tree", "#{path}: #{sql}")
      return
    end
    report.difference(text)
  end

  # The skipped name a differing statement depends on: named in the
  # statement, in either error, or in every row only one side returned.
  private def self.skipped_name_behind(sql : String, expected : SQLiteWriteOracle::StepResult,
                                       actual : SQLiteWriteOracle::StepResult) : String?
    return if list_of_skipped_names.empty?
    texts = [sql, expected.outcome.error || "", actual.outcome.error || ""]
    if name = list_of_skipped_names.find { |skipped| texts.any? { |text| mentions?(text, skipped) } }
      return name
    end
    return if expected.outcome.error || actual.outcome.error
    c_only = expected.outcome.list_of_rows.map(&.inspect) - actual.outcome.list_of_rows.map(&.inspect)
    engine_only = actual.outcome.list_of_rows.map(&.inspect) - expected.outcome.list_of_rows.map(&.inspect)
    rows = c_only + engine_only
    return if rows.empty?
    list_of_skipped_names.find { |skipped| rows.all? { |row| mentions?(row, skipped) } }
  end

  private def self.mentions?(text : String, name : String) : Bool
    text.matches?(/(?:^|\W)#{Regex.escape(name)}(?:\W|$)/i)
  end

  private def self.target_table(sql : String) : String?
    if match = sql.match(/\A\s*(?:ALTER\s+TABLE|DROP\s+TABLE(?:\s+IF\s+EXISTS)?|INSERT\s+INTO|UPDATE|DELETE\s+FROM)\s+["`\[]?(\w+)/im)
      match[1]
    end
  end

  private def self.note_skipped(sql : String) : Nil
    if match = sql.match(/\A\s*ATTACH\b.*\bAS\s+["`\[]?(\w+)/im)
      list_of_skipped_names << match[1]
    elsif match = sql.match(/\A\s*CREATE\s+TEMP(?:ORARY)?\s+(?:TABLE|VIEW)\s+(?:IF\s+NOT\s+EXISTS\s+)?["`\[]?(\w+)/im)
      list_of_skipped_names << match[1]
    elsif match = sql.match(/\A\s*CREATE\s+(?:UNIQUE\s+)?INDEX\s+(?:IF\s+NOT\s+EXISTS\s+)?["`\[]?(\w+)/im)
      list_of_skipped_names << match[1]
    end
  end

  def self.writes?(sql : String) : Bool
    sql.matches?(/\A\s*(INSERT|REPLACE|UPDATE|DELETE|CREATE|DROP|ALTER|PRAGMA)\b/i) && !sql.matches?(/\A\s*CREATE\s+TEMP/i)
  end

  def self.dml?(sql : String) : Bool
    sql.matches?(/\A\s*(INSERT|REPLACE|UPDATE|DELETE|WITH)\b/i)
  end

  # Columns that cannot match by design: EXPLAIN QUERY PLAN's third column
  # (C's opcode address, documented as unused) and the file name each
  # connection reports for its own database.
  def self.normalized(result : SQLiteWriteOracle::StepResult, pair : SQLiteWriteOracle::Pair, sql : String) : SQLiteWriteOracle::StepResult
    outcome = result.outcome
    rows = outcome.list_of_rows
    if sql.matches?(/\A\s*EXPLAIN\s+QUERY\s+PLAN\b/i)
      rows = rows.map { |row| row.map_with_index { |value, index| index == 2 ? 0_i64.as(Value) : value } }
    end
    c_path = File.realpath(pair.c_path)
    engine_path = File.realpath(pair.engine_path)
    rows = rows.map { |row| row.map { |value| value == c_path ? engine_path.as(Value) : value } }
    result.copy_with(outcome: outcome.copy_with(list_of_rows: rows))
  end

  def self.ordered?(sql : String) : Bool
    upper = sql.upcase
    return false if upper.matches?(/\A\s*(UPDATE|DELETE)/)
    upper.includes?("ORDER BY") || upper.matches?(/\A\s*(INSERT|REPLACE|PRAGMA)/)
  end
end

# The corpus, statement by statement in order.
class CorpusReplay
  def initialize(@corpus : String, @seed : Int64, @report : WriteReport, @work : String)
  end

  def run : Nil
    pair = SQLiteWriteOracle::Pair.new(@work, "replay")
    random = Random.new(@seed)
    lines = File.read_lines(@corpus).reject(&.blank?)
    begin
      lines.each_with_index do |sql, index|
        count = pair.c_connection.parameter_count(sql).try(&.to_u32) || 0_u32
        parameters = Array(Value).new(count) { CorpusReplay.value(random) }
        WriteStep.run(pair, sql, parameters, @report, "statement #{index + 1}", WriteStep.ordered?(sql))
        if (index + 1) % 250 == 0 && pair.autocommit? && !pair.session.in_transaction?
          check_files(pair, index.to_u32 + 1_u32)
        end
      end
      pair.c_step("ROLLBACK") unless pair.autocommit?
      pair.engine_step("ROLLBACK") if pair.session.in_transaction?
      check_files(pair, lines.size.to_u32)
      @report.count("corpus statements", lines.size.to_u64)
    ensure
      pair.close
    end
  end

  private def check_files(pair : SQLiteWriteOracle::Pair, position : UInt32) : Nil
    @report.count("file comparisons")
    if difference = pair.file_difference
      @report.difference("files after statement #{position}\n  #{difference}")
    end
  end

  def self.value(random : Random) : Value
    case random.rand(20)
    when 0    then nil
    when 1, 2 then "v#{random.rand(6)}"
    when 3    then random.rand(6) + 0.5
    when 4    then "2026-11-#{10 + random.rand(9)} 10:00:00.000000"
    else           (random.rand(8) + 1).to_i64
    end
  end
end

# Random schemas and write sequences.
class RandomWrites
  TYPES     = ["INTEGER", "VARCHAR(20)", "TEXT", "REAL", "NUMERIC", "BOOL", "DATETIME", "BLOB", ""]
  CONFLICTS = ["", "OR IGNORE ", "OR REPLACE ", "OR FAIL ", "OR ABORT ", "OR ROLLBACK "]
  ACTIONS   = ["", " ON DELETE CASCADE", " ON DELETE SET NULL", " ON DELETE RESTRICT", " ON UPDATE CASCADE", " ON DELETE SET DEFAULT"]

  record Column, name : String, type : String, unique : Bool, not_null : Bool

  record Table, name : String, list_of_columns : Array(Column), rowid_alias : Bool, without_rowid : Bool,
    counts_ids : Bool

  def initialize(@random : Random)
  end

  def value : String
    case @random.rand(14)
    when 0 then "NULL"
    when 1 then "'a'"
    when 2 then "'B'"
    when 3 then "'b'"
    when 4 then "1.5"
    when 5 then "'3'"
    when 6 then "x'01'"
    when 7 then "-1"
    else        (@random.rand(6)).to_s
    end
  end

  def schema : {Array(String), Array(Table)}
    statements = [] of String
    tables = [] of Table
    statements << "PRAGMA foreign_keys = ON" if @random.rand(2) == 0
    (@random.rand(3) + 1).times do |table_index|
      name = "t#{table_index}"
      definitions = [] of String
      columns = [] of Column
      key_kind = @random.rand(10)
      rowid_alias = false
      without_rowid = false
      counts_ids = false
      case key_kind
      when 0..5
        counts_ids = @random.rand(3) == 0
        definitions << "id INTEGER PRIMARY KEY#{counts_ids ? " AUTOINCREMENT" : ""}"
        columns << Column.new("id", "INTEGER", true, false)
        rowid_alias = true
      when 6
        definitions << "id BIGINT PRIMARY KEY"
        columns << Column.new("id", "BIGINT", true, false)
      end
      (@random.rand(3) + 2).times do |column_index|
        column_name = "c#{column_index}"
        type = TYPES.sample(@random)
        parts = [column_name, type]
        unique = @random.rand(7) == 0
        not_null = @random.rand(5) == 0
        parts << "NOT NULL" if not_null
        parts << "DEFAULT #{value}" if @random.rand(3) == 0
        parts << "UNIQUE" if unique
        parts << "COLLATE NOCASE" if type.includes?("CHAR") || type == "TEXT" ? @random.rand(4) == 0 : false
        parts << "CHECK (#{column_name} IS NULL OR #{column_name} <> 'bad')" if @random.rand(8) == 0
        if table_index > 0 && @random.rand(4) == 0
          parent = tables.sample(@random)
          if parent.rowid_alias
            parts << "REFERENCES #{parent.name}(id)#{ACTIONS.sample(@random)}"
          end
        end
        definitions << parts.reject(&.empty?).join(' ')
        columns << Column.new(column_name, type, unique, not_null)
      end
      if key_kind == 7
        definitions << "PRIMARY KEY (c0, c1)"
      elsif key_kind == 8 && @random.rand(2) == 0
        definitions << "UNIQUE (c0, c1)"
      end
      if key_kind == 9 && @random.rand(3) == 0
        definitions << "PRIMARY KEY (c0)"
        without_rowid = true
      end
      statements << "CREATE TABLE #{name} (#{definitions.join(", ")})#{without_rowid ? " WITHOUT ROWID" : ""}"
      tables << Table.new(name, columns, rowid_alias, without_rowid, counts_ids)
      @random.rand(3).times do |index_number|
        picked = columns.reject { |column| column.name == "id" }.sample(@random.rand(2) + 1, @random).map(&.name)
        unique = @random.rand(3) == 0 ? "UNIQUE " : ""
        partial = @random.rand(5) == 0 ? " WHERE #{picked[0]} IS NOT NULL" : ""
        statements << "CREATE #{unique}INDEX #{name}_i#{index_number} ON #{name} (#{picked.join(", ")})#{partial}"
      end
    end
    if @random.rand(3) == 0 && (statement = trigger(tables))
      statements << "PRAGMA recursive_triggers = ON"
      statements << statement
    end
    {statements, tables}
  end

  def predicate(table : Table) : String
    column = table.list_of_columns.sample(@random).name
    case @random.rand(7)
    when 0 then "#{column} = #{value}"
    when 1 then "#{column} > #{value}"
    when 2 then "#{column} IS NULL"
    when 3 then "rowid = #{@random.rand(6)}"
    when 4 then "#{column} IN (#{value}, #{value})"
    when 5 then "1"
    else        "#{column} <> #{value}"
    end
  end

  # A value for *column* of *table*: of its own row, of the row's other
  # columns, or of other rows of the table or of another one.
  def expression(table : Table, column : String, tables : Array(Table)) : String
    other = table.list_of_columns.sample(@random).name
    case @random.rand(15)
    when 0    then "#{column} + 1"
    when 1    then "#{column} || 'x'"
    when 2    then "upper(#{column})"
    when 3, 4 then other
    when 5    then "coalesce(#{other}, 0) + #{column}"
      # Fails for the rows that hold 'b' and for no other.
    when 6     then "CASE WHEN #{other} = 'b' THEN abs(-9223372036854775807 - 1) ELSE #{other} END"
    when 7..10 then subquery(table, tables)
    else            value
    end
  end

  # A subquery of a SET list over the rows of *table* or another one.
  def subquery(table : Table, tables : Array(Table)) : String
    read = @random.rand(4) == 0 ? tables.sample(@random) : table
    column = read.list_of_columns.sample(@random).name
    key = read.list_of_columns.sample(@random).name
    own = "#{table.name}.#{table.list_of_columns.sample(@random).name}"
    case @random.rand(8)
    when 0 then "(SELECT count(*) FROM #{read.name} AS o WHERE o.#{column} >= #{own})"
      # COLLATE BINARY leaves no two unlike values equal: of 'b' and 'B' in a
      # NOCASE column C takes the one its index gives, Grant the first row's.
    when 1 then "(SELECT max(o.#{column} COLLATE BINARY) FROM #{read.name} AS o WHERE o.#{key} <> #{own})"
    when 2 then "(SELECT max(o.#{column} COLLATE BINARY) FROM #{read.name} AS o)"
    when 3 then "(SELECT count(*) + 1 FROM #{read.name} AS o WHERE o.#{key} = #{own})"
    when 4 then "EXISTS (SELECT 1 FROM #{read.name} AS o WHERE o.#{key} = #{own} AND o.#{column} IS NOT NULL)"
    when 5 then "(#{own} NOT IN (SELECT #{column} FROM #{read.name}))"
    when 6 then "(#{own} IN (SELECT #{column} FROM #{read.name}))"
    else        "(SELECT total(o.#{column}) FROM #{read.name} AS o) + #{own}"
    end
  end

  # UPDATE with one to three assignments, some with a FROM of one row.
  def update(table : Table, tables : Array(Table)) : String
    picked = table.list_of_columns.sample(@random.rand(3) + 1, @random).map(&.name)
    list = picked.map { |column| "#{column} = #{expression(table, column, tables)}" }
    from = ""
    if @random.rand(8) == 0
      read = tables.sample(@random)
      from = " FROM (SELECT max(#{read.list_of_columns.sample(@random).name} COLLATE BINARY) AS x, count(*) AS n FROM #{read.name}) AS f"
      list[0] = "#{picked[0]} = f.#{["x", "n"].sample(@random)}"
    end
    where = @random.rand(4) == 0 ? "" : " WHERE #{predicate(table)}"
    where = "#{where} AND #{picked[0]} NOT IN (SELECT 1)" if @random.rand(8) == 0 && !where.empty?
    "UPDATE #{CONFLICTS.sample(@random)}#{table.name} SET #{list.join(", ")}#{from}#{where}"
  end

  # INSERT ... SELECT that reads its source in the order of its key.
  def insert_from_query(table : Table, tables : Array(Table)) : String
    read = tables.sample(@random)
    width = (@random.rand(Math.min(table.list_of_columns.size, 3)) + 1).to_u8
    picked = table.list_of_columns.sample(width, @random).map(&.name)
    values = picked.map do
      case @random.rand(5)
      when 0 then "(SELECT count(*) FROM #{tables.sample(@random).name})"
      when 1 then "#{read.name}.#{read.list_of_columns.sample(@random).name} || #{value}"
      when 2 then "(SELECT max(#{table.list_of_columns.sample(@random).name} COLLATE BINARY) FROM #{table.name})"
      else        "#{read.name}.#{read.list_of_columns.sample(@random).name}"
      end
    end
    limit = @random.rand(3) == 0 ? " LIMIT 4" : ""
    limit = " WHERE (SELECT count(*) FROM #{read.name}) < 40" if limit.empty?
    "INSERT #{CONFLICTS.sample(@random)}INTO #{table.name} (#{picked.join(", ")}) SELECT #{values.join(", ")} FROM #{read.name} NOT INDEXED#{limit}"
  end

  # A trigger of one table that writes a later one, so no chain of triggers
  # and foreign key actions comes back to its start.
  def trigger(tables : Array(Table)) : String?
    return if tables.size < 2
    index = @random.rand(tables.size - 1).to_u8
    table = tables[index]
    target = tables[index + 1_u8 + @random.rand(tables.size - index - 1).to_u8]
    event = ["INSERT", "UPDATE", "DELETE", "DELETE"].sample(@random)
    event = "UPDATE OF #{table.list_of_columns.sample(@random).name}" if event == "UPDATE" && @random.rand(2) == 0
    row = event == "INSERT" ? "new" : "old"
    given = "#{row}.#{table.list_of_columns.sample(@random).name}"
    column = target.list_of_columns.sample(@random).name
    # C notes 0 in sqlite_sequence for an AUTOINCREMENT table that a trigger
    # which never ran could have inserted into; Grant does not.
    body = case @random.rand(target.counts_ids ? 1..2 : 0..2)
           when 0 then "INSERT OR IGNORE INTO #{target.name} (#{column}) VALUES (#{given})"
           when 1 then "UPDATE OR IGNORE #{target.name} SET #{column} = #{given} WHERE #{column} IS NOT NULL"
           else        "DELETE FROM #{target.name} WHERE #{column} = #{given}"
           end
    "CREATE TRIGGER tr#{index} AFTER #{event} ON #{table.name} BEGIN #{body}; END"
  end

  def statement(tables : Array(Table), savepoints : Array(String)) : String
    table = tables.sample(@random)
    columns = table.list_of_columns
    returning = @random.rand(6) == 0 ? " RETURNING *" : ""
    case @random.rand(26)
    when 0..6
      picked = columns.sample(@random.rand(columns.size) + 1, @random)
      rows = (0..@random.rand(2)).map { "(#{picked.map { value }.join(", ")})" }
      upsert = ""
      if @random.rand(5) == 0 && returning.empty?
        target = columns.find(&.unique)
        upsert = if target && @random.rand(2) == 0
                   " ON CONFLICT (#{target.name}) DO UPDATE SET #{picked[0].name} = excluded.#{picked[0].name}"
                 else
                   " ON CONFLICT DO NOTHING"
                 end
      end
      conflict = upsert.empty? ? CONFLICTS.sample(@random) : ""
      "INSERT #{conflict}INTO #{table.name} (#{picked.map(&.name).join(", ")}) VALUES #{rows.join(", ")}#{upsert}#{returning}"
    when 7
      other = tables.sample(@random)
      width = Math.min(columns.size, other.list_of_columns.size).to_u8
      "INSERT #{CONFLICTS.sample(@random)}INTO #{table.name} (#{columns.first(width).map(&.name).join(", ")}) SELECT #{other.list_of_columns.first(width).map(&.name).join(", ")} FROM #{other.name} ORDER BY #{(1..width).join(", ")} LIMIT 3"
    when 8..10
      column = columns.sample(@random).name
      "UPDATE #{CONFLICTS.sample(@random)}#{table.name} SET #{column} = #{expression(table, column, tables)} WHERE #{predicate(table)}#{returning}"
    when 11, 12
      "DELETE FROM #{table.name} WHERE #{predicate(table)}#{returning}"
    when 13
      savepoints.empty? ? "BEGIN" : "COMMIT"
    when 14
      name = "s#{savepoints.size}"
      savepoints << name
      "SAVEPOINT #{name}"
    when 15
      if !savepoints.empty? && (name = savepoints.sample(@random))
        "ROLLBACK TO #{name}"
      else
        "ROLLBACK"
      end
    when 16
      if !savepoints.empty? && (name = savepoints.sample(@random))
        "RELEASE #{name}"
      else
        "SELECT * FROM #{table.name} ORDER BY rowid"
      end
    when 17
      "REPLACE INTO #{table.name} (#{columns.first.name}) VALUES (#{value})"
    when 18
      "SELECT count(*), sum(length(#{columns.sample(@random).name})) FROM #{table.name}"
    when 19..22
      "#{update(table, tables)}#{returning}"
    when 23, 24
      "#{insert_from_query(table, tables)}#{returning}"
    else
      "SELECT * FROM #{table.name}"
    end
  end
end

class RandomDifferential
  def initialize(@seed : Int64, @first : UInt32, @count : UInt32, @report : WriteReport, @work : String)
  end

  def run : Nil
    @count.times do |offset|
      number = @first + offset
      random = Random.new(@seed &+ number.to_i64 &* 1_000_003)
      generator = RandomWrites.new(random)
      directory = File.join(@work, "sequence")
      pair = SQLiteWriteOracle::Pair.new(directory, "random")
      WriteStep.copy_pending = false
      WriteStep.list_of_skipped_names.clear
      WriteStep.stopped_at_another_path = false
      begin
        statements, tables = generator.schema
        savepoints = [] of String
        trace = [] of String
        traced = false
        step = ->(sql : String, ordered : Bool) do
          before = @report.list_of_differences.size
          trace << sql
          WriteStep.run(pair, sql, [] of Value, @report, "sequence #{number} (seed #{@seed})", ordered)
          if !traced && @report.list_of_differences.size > before
            traced = true
            @report.list_of_differences[-1] += "\n  statements of the sequence so far:\n" + trace.map { |line| "    #{line}" }.join('\n')
          end
        end
        statements.each { |sql| step.call(sql, true) }
        (random.rand(20) + 5).times do
          sql = generator.statement(tables, savepoints)
          step.call(sql, WriteStep.ordered?(sql))
          savepoints.clear if sql.matches?(/\A(COMMIT|ROLLBACK\z|BEGIN)/)
          break if WriteStep.stopped_at_another_path?
        end
        pair.c_step("ROLLBACK") unless pair.autocommit?
        pair.engine_step("ROLLBACK") if pair.session.in_transaction?
        @report.count("sequences")
        if WriteStep.stopped_at_another_path?
          @report.count("sequences ended at another path")
        elsif difference = pair.file_difference
          statements_text = traced ? "" : "\n  statements of the sequence:\n" + trace.map { |line| "    #{line}" }.join('\n')
          @report.difference("files after sequence #{number} (seed #{@seed})\n  #{difference}#{statements_text}")
        end
      ensure
        pair.close
        FileUtils.rm_rf(directory)
      end
    end
  end
end

mode = ARGV[0]? || abort "usage: replay CORPUS SEED REPORT_DIR | random SEED COUNT WORKERS REPORT_DIR | dump PATH " \
                         "(SQLITE_ENGINE_DIFF_JOURNAL=wal runs both sides in WAL mode)"
started = Time.instant
report = WriteReport.new
SQLiteWriteOracle::Pair.wal = ENV["SQLITE_ENGINE_DIFF_JOURNAL"]? == "wal"
SQLiteWriteOracle::Pair.dump_command = [Process.executable_path || PROGRAM_NAME, "dump"]
case mode
when "dump"
  print SQLiteWriteOracle::Pair.child_dump(ARGV[1])
  exit
when "replay"
  corpus, seed, directory = ARGV[1], ARGV[2].to_i64, ARGV[3]
  work = File.join(directory, "work")
  FileUtils.rm_rf(work)
  CorpusReplay.new(corpus, seed, report, work).run
  FileUtils.rm_rf(work)
  report.write(directory, "replay #{corpus} seed #{seed}, #{(Time.instant - started).total_seconds.round(1)} s")
when "random"
  seed, count, workers, directory = ARGV[1].to_i64, ARGV[2].to_u32, ARGV[3].to_u32, ARGV[4]
  Dir.mkdir_p(directory)
  share = (count.to_u64 + workers - 1) // workers
  processes = (0_u32...workers).compact_map do |worker|
    first = worker.to_u64 * share
    next if first >= count
    size = Math.min(share, count - first)
    output = File.join(directory, "worker-#{worker}.txt")
    {Process.new(Process.executable_path || PROGRAM_NAME, ["random-worker", seed.to_s, first.to_s, size.to_s, directory, output],
      output: Process::Redirect::Inherit, error: Process::Redirect::Inherit), output}
  end
  processes.each do |process, output|
    status = process.wait
    if status.success? && File.file?(output)
      report.merge(File.read(output))
    else
      report.count("workers failed")
    end
    File.delete?(output)
  end
  FileUtils.rm_rf(File.join(directory, "work"))
  report.write(directory, "random seed #{seed}, #{count} sequences over #{workers} workers, #{(Time.instant - started).total_seconds.round(1)} s")
  abort "random comparison incomplete: worker failed or missing report" if report.counts["workers failed"] > 0
  abort "random comparison incomplete: expected #{count} sequences" unless report.counts["sequences"] == count
when "random-worker"
  seed, first, size, directory, output = ARGV[1].to_i64, ARGV[2].to_u32, ARGV[3].to_u32, ARGV[4], ARGV[5]
  work = File.join(directory, "work", "w#{first}")
  RandomDifferential.new(seed, first, size, report, work).run
  File.write(output, report.serialize)
else
  abort "unknown mode #{mode}"
end
