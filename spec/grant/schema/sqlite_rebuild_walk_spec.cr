require "log/spec"
require "../../spec_helper"
require "../../support/sqlite_engine/reference_connection"

# Issues #475 and #526: a change that rebuilds a SQLite table keeps every
# constraint, index, trigger and value it does not concern. The walk writes the
# name of the column `Names#removed` in every way, at every place, before every
# change, in the main and in an attached database. What has to be there
# afterward comes from C's own DROP COLUMN and from the table C had before the
# change, never from Grant. Rows and the INSERTs the table refuses count as well as texts.
module SqliteRebuildWalk
  # Where the name stands.
  enum Place : UInt8
    Unique
    PrimaryKey
    ForeignKey
    # A FOREIGN KEY to the table itself, and the UNIQUE it refers to.
    OwnParentKey
    Check
    ColumnCheck
    IndexEntry
    IndexExpression
    IndexWhere
    Trigger
  end

  # How the name is written there, or what else holds its letters.
  enum Writing : UInt8
    Bare
    OtherCase
    DoubleQuotes
    Backquotes
    Brackets
    Qualified
    QualifiedWithSchema
    WholeText
    WholeTextWithCollation
    InsideText
    InsideDoubleQuotes
    LineComment
    BlockComment
    LongerWord
    FunctionName
  end

  enum Change : UInt8
    RemoveColumn
    ChangeColumn
    AddForeignKey
    AddCheck
  end

  RULE_KEEPS     = "what does not name the column, or not the column that goes, stays as it is written"
  RULE_GOES      = "a table constraint or index that names the column goes with it, and the log has one line about each"
  RULE_STOPS     = "a primary key, another column's CHECK or a trigger that names the column stops the change with an error that says so, and nothing changes"
  RULE_VALUES    = "every other column keeps its values"
  RULE_BEHAVIOR  = "the table stores and refuses the same rows as C's"
  RULE_NEW_WORKS = "the constraint that the change adds refuses a row"

  # The column that goes, the same letters in the other case, and whether that is a column too.
  record Names, removed : String, other_case : String, two_columns : Bool = false

  NAMES = [Names.new("email", "EMAIL"), Names.new("length", "LENGTH"), Names.new("É", "é", two_columns: true)]

  # Every row of the table but its id, and what the probes write into every column.
  SEEDS  = %w[b1 b2]
  PROBES = %w[b3 b1 bad b4]

  # A database: gives the rows of a statement, or nil when it refuses it.
  alias Side = String -> Array(Array(String?))?

  # What is there after a change.
  record Picture, rows : Array(Array(String?)), objects : Array(Array(String?)), probes : Array(String)

  # Numbers of the walk: what the change did, by what C says about the place.
  class Counts
    property impossible = 0_u16
    property kept = 0_u16
    property undroppable = 0_u16
    property went = 0_u16
    property stopped = 0_u16

    def to_tuple : {UInt16, UInt16, UInt16, UInt16, UInt16}
      {impossible, kept, undroppable, went, stopped}
    end
  end

  # One combination, and its texts.
  record Cell, place : Place, writing : Writing, names : Names, change : Change, schema : String do
    def to_s(io : IO) : Nil
      io << change << ", " << place << ", " << writing << ", " << names.removed << ", " << schema
    end

    def fragment : String
      name = names.removed
      case writing
      in .bare?                      then name
      in .other_case?                then names.other_case
      in .double_quotes?             then %("#{name}")
      in .backquotes?                then "`#{name}`"
      in .brackets?                  then "[#{name}]"
      in .qualified?                 then "walk.#{name}"
      in .qualified_with_schema?     then "#{schema}.walk.#{name}"
      in .whole_text?                then "'#{name}'"
      in .whole_text_with_collation? then "'#{name}' COLLATE NOCASE"
      in .inside_text?               then "'no #{name} here'"
      in .inside_double_quotes?      then %("no #{name} here")
      in .line_comment?              then "note -- #{name}, (it's\n"
      in .block_comment?             then "note /* #{name}, (it's */"
      in .longer_word?               then "#{name}_confirmed"
      in .function_name?             then "#{name}(note)"
      end
    end

    def condition : String
      "other <> 'bad' AND coalesce(#{fragment}, 1) IS NOT NULL"
    end

    # The constraints in the CREATE TABLE, none when the place is elsewhere.
    def table_constraints : Array(String)
      case place
      when .unique?         then ["CONSTRAINT rule UNIQUE (kind, #{fragment})"]
      when .primary_key?    then ["CONSTRAINT rule PRIMARY KEY (kind, #{fragment})"]
      when .foreign_key?    then ["CONSTRAINT rule FOREIGN KEY (kind, #{fragment}) REFERENCES walk_parents (a, b)"]
      when .own_parent_key? then ["CONSTRAINT rule UNIQUE (kind, #{fragment})", "CONSTRAINT rule FOREIGN KEY (other, note) REFERENCES walk (kind, #{fragment})"]
      when .check?          then ["CONSTRAINT rule CHECK (#{condition})"]
      else                       [] of String
      end
    end

    # The statement that makes the index or trigger, or nil when the place is in the table.
    def object : String?
      case place
      when .index_entry?      then "CREATE UNIQUE INDEX #{schema}.rule ON walk(kind, #{fragment})"
      when .index_expression? then "CREATE UNIQUE INDEX #{schema}.rule ON walk(kind, coalesce(#{fragment}, 1))"
      when .index_where?      then "CREATE UNIQUE INDEX #{schema}.rule ON walk(kind) WHERE coalesce(#{fragment}, 1) IS NOT NULL"
      when .trigger?
        "CREATE TRIGGER #{schema}.rule AFTER INSERT ON walk BEGIN INSERT INTO walk_log SELECT coalesce(#{fragment}, 1) FROM walk WHERE id = new.id; END"
      end
    end

    def text_columns : Array(String)
      list = [names.removed, "other", "note", "kind", "#{names.removed}_confirmed", "mark"]
      names.two_columns ? list << names.other_case : list
    end

    # Creates the table with two rows on *side*, *bare* without the rule. False when *side* refuses the texts.
    def create(side : Side, bare : Bool = false) : Bool
      side.call("PRAGMA foreign_keys = OFF")
      side.call("DROP TABLE IF EXISTS main.walk")
      side.call("DROP TABLE IF EXISTS side.walk")
      side.call("DELETE FROM #{schema}.walk_log")
      items = ["id INTEGER#{" PRIMARY KEY" unless place.primary_key?}"]
      items.concat text_columns.map { |name| "#{name} TEXT#{" CHECK (#{condition})" if name == "mark" && place.column_check?}" }
      items << "ref_id INTEGER"
      items.concat table_constraints unless bare
      return false unless side.call("CREATE TABLE #{schema}.walk(#{items.join(", ")})")
      SEEDS.each_with_index(1) { |value, id| side.call(insert(id.to_u8, value, text_columns)) || raise "#{self}: no row" }
      return false unless bare || object.nil? || side.call(object.to_s)
      side.call("PRAGMA foreign_keys = ON")
      true
    end

    # A row with *value* in every column. é and É hold two values.
    def insert(id : UInt8, value : String, columns : Array(String), ref_id : UInt8? = nil) : String
      values = columns.map { |name| name == names.other_case ? "'#{value}s'" : "'#{value}'" }
      "INSERT INTO #{schema}.walk(id, ref_id, #{columns.join(", ")}) VALUES (#{id}, #{ref_id || "NULL"}, #{values.join(", ")})"
    end

    # What *side* has now, with *columns*, and what it does with each row to come.
    def picture(side : Side, columns : Array(String)) : Picture
      rows = side.call("SELECT id, ref_id, #{columns.join(", ")} FROM #{schema}.walk ORDER BY id") || raise "#{self}: no rows"
      objects = side.call("SELECT type, name FROM #{schema}.sqlite_schema WHERE sql IS NOT NULL AND name NOT LIKE 'walk_%' ORDER BY type, name") || raise "#{self}: no catalog"
      Picture.new(rows, objects, PROBES.map { |value| probe(side, insert(9_u8, value, columns)) })
    end

    # What the row of *sql* leads to: the texts a trigger wrote, or a refusal.
    def probe(side : Side, sql : String) : String
      side.call("SAVEPOINT probe")
      result = side.call(sql) ? "stored #{side.call("SELECT * FROM #{schema}.walk_log")}" : "refused"
      side.call("ROLLBACK TO probe")
      side.call("RELEASE probe")
      result
    end

    def text(side : Side) : String
      (side.call("SELECT group_concat(sql, ';') FROM #{schema}.sqlite_schema WHERE name IN ('walk', 'rule')") || raise "#{self}: no text").first.first.to_s
    end

    # The texts of the rule as the database keeps them. A CHECK loses `walk.`, which the rebuilt table does not have yet.
    def kept_texts : Array(String)
      return [object.to_s.sub("#{schema}.rule", "rule")] if object
      texts = place.column_check? ? ["CHECK (#{condition})"] : table_constraints
      texts.map(&.gsub("#{schema}.walk.", "").gsub(" walk.", " ").gsub("(walk.", "("))
    end

    # True when *message* is the refusal of a change that this place stops, down to the table and the names in it.
    def refusal?(message : String) : Bool
      table = schema == "main" ? "walk" : "side.walk"
      case place
      when .primary_key?  then message == "Cannot remove '#{names.removed}': it is part of the primary key of '#{table}'"
      when .column_check? then message == "Cannot remove '#{names.removed}': the definition of the column 'mark' of '#{table}' uses it"
      when .trigger?
        message.starts_with?("Cannot change 'walk': the trigger 'rule' would no longer work (no such column: ") &&
          message.includes?(%(Run DROP TRIGGER "#{schema}"."rule" before this change))
      else false
      end
    end

    # True when C's DROP COLUMN takes the column *name* out of a new table on *side*.
    def drops?(side : Side, name : String) : Bool
      create(side)
      !side.call("ALTER TABLE #{schema}.walk DROP COLUMN #{name}").nil?
    end

    def apply(statements : Grant::Schema::AdapterStatements) : Nil
      table = schema == "main" ? "walk" : "#{schema}.walk"
      case change
      in .remove_column?   then statements.remove_column(table, names.removed)
      in .change_column?   then statements.change_column(table, "note", :string, limit: 50)
      in .add_foreign_key? then statements.add_foreign_key(table, "walk_refs", column: "ref_id")
      in .add_check?       then statements.add_check_constraint(table, "ref_id <> 7", name: "added")
      end
    end
  end

  # The tables beside the one that changes, in both databases.
  def self.prepare(side : Side) : Nil
    side.call("ATTACH ':memory:' AS side") || raise "no attached database"
    ["main", "side"].each do |schema|
      side.call("CREATE TABLE #{schema}.walk_parents(a TEXT, b TEXT, PRIMARY KEY (a, b))")
      side.call("CREATE TABLE #{schema}.walk_refs(id INTEGER PRIMARY KEY)")
      side.call("CREATE TABLE #{schema}.walk_log(value TEXT)")
      (SEEDS + PROBES.first(3)).uniq.each { |value| side.call("INSERT INTO #{schema}.walk_parents VALUES ('#{value}', '#{value}'), ('#{value}', '#{value}s')") }
    end
  end

  # The rows that Grant's adapter reads for *sql*, or nil when the database refuses it.
  def self.rows(connection : DB::Connection, sql : String) : Array(Array(String?))?
    rows = [] of Array(String?)
    connection.query_each(sql) { |row| rows << Array(String?).new(row.column_count) { row.read.try(&.to_s) } }
    rows
  rescue Grant::SQLite3::Exception | Grant::StatementInvalid
    nil
  end

  def self.on_grant(& : Side, Grant::Schema::AdapterStatements ->) : Nil
    adapter = Grant::Adapter::Sqlite.new(name: "sqlite_rebuild_rules", url: "sqlite3::memory:")
    adapter.with_connection do |connection|
      side = ->(sql : String) { rows(connection, sql) }
      prepare(side)
      yield side, Grant::Schema::AdapterStatements.new(adapter)
    end
  ensure
    adapter.try(&.disconnect!)
  end

  # Walks every cell of *change* and gives the numbers. A cell that breaks a rule adds a line to *failures*.
  def self.walk(change : Change, failures : Array(String)) : Counts
    counts = Counts.new
    connection = SQLiteEngineReferenceConnection.new
    reference = ->connection.rows(String)
    prepare(reference)
    on_grant do |actual, statements|
      ["main", "side"].each do |schema|
        NAMES.each do |names|
          # Grant's engine takes é and É for one name (#496).
          next if names.two_columns && GRANT_SQLITE_ENGINE == :grant
          Place.each do |place|
            Writing.each { |writing| check(Cell.new(place, writing, names, change, schema), reference, actual, statements, counts, failures) }
          end
        end
      end
    end
    counts
  ensure
    connection.try(&.close)
  end

  def self.check(cell : Cell, reference : Side, actual : Side, statements : Grant::Schema::AdapterStatements, counts : Counts, failures : Array(String)) : Nil
    unless cell.create(reference)
      counts.impossible += 1
      return
    end
    unless cell.create(actual)
      failures << "#{cell}: Grant cannot make the table that C makes"
      return
    end
    columns = cell.text_columns
    text_before = cell.text(actual)
    removes = cell.change.remove_column?
    row = cell.insert(9_u8, "b3", columns - [cell.names.removed])
    before = cell.probe(reference, row)
    dropped = removes && cell.drops?(reference, cell.names.removed)
    # C 3.55.0 refuses to drop a column that a trigger names. 3.51.0 drops it, and the trigger then fails or reads a text.
    dropped = false if dropped && cell.place.trigger? && cell.probe(reference, row) != before
    # C drops no column of a table whose index has a text in double quotes as an
    # entry: it writes the text in single quotes first and then reads a name. So
    # its refusal is about the column only when another column can go.
    undroppable = removes && !dropped && !cell.drops?(reference, "ref_id")
    stays = !removes || dropped || undroppable
    cell.create(reference) unless dropped
    stops = !stays && (cell.place.primary_key? || cell.place.column_check? || cell.place.trigger?)
    raised = nil.as(Exception?)
    warned = [] of String
    Log.capture("grant", :warn) do |logs|
      cell.apply(statements)
    rescue error : Grant::ErrorBase
      raised = error
    ensure
      logs.@entries.each { |entry| warned << entry.message }
    end
    if stops
      counts.stopped += 1
      refused = raised.is_a?(Grant::Schema::InvalidDefinition) && cell.refusal?(raised.message.to_s)
      unless refused && cell.text(actual) == text_before && warned.empty?
        failures << "#{cell}: #{RULE_STOPS}: #{raised.inspect}"
        return
      end
    elsif error = raised
      failures << "#{cell}: raised #{error.message}"
      return
    else
      columns -= [cell.names.removed] if removes
      if stays
        undroppable ? (counts.undroppable += 1) : (counts.kept += 1)
        failures << "#{cell}: #{RULE_KEEPS}: #{cell.text(actual)}" unless cell.kept_texts.all? { |text| cell.text(actual).includes?(text) } && warned.empty?
      else
        counts.went += 1
        cell.create(reference, bare: true)
        reference.call("ALTER TABLE #{cell.schema}.walk DROP COLUMN #{cell.names.removed}") || raise "#{cell}: C keeps the column"
        lines = cell.place.own_parent_key? ? 2 : 1
        kept = cell.text(actual).includes?("rule")
        failures << "#{cell}: #{RULE_GOES}: #{warned}, #{cell.text(actual)}" if kept || warned.size != lines || !warned.all?(&.includes?("'rule'"))
      end
    end
    expected = cell.picture(reference, columns)
    found = cell.picture(actual, columns)
    failures << "#{cell}: #{RULE_VALUES}\n  Grant #{found.rows}\n  C     #{expected.rows}" unless found.rows == expected.rows
    failures << "#{cell}: #{RULE_BEHAVIOR}\n  Grant #{found.objects} #{found.probes}\n  C     #{expected.objects} #{expected.probes}" unless found.objects == expected.objects && found.probes == expected.probes
    return unless cell.change.add_foreign_key? || cell.change.add_check?
    failures << "#{cell}: #{RULE_NEW_WORKS}" unless cell.probe(actual, cell.insert(9_u8, "b3", columns, ref_id: 7_u8)) == "refused"
  end

  # For each change, the combinations that C cannot create, kept, kept where C drops no column at all, gone and stopped.
  REMOVED  = GRANT_SQLITE_ENGINE == :grant ? {118_u16, 214_u16, 4_u16, 180_u16, 84_u16} : {182_u16, 336_u16, 6_u16, 256_u16, 120_u16}
  ALL_KEPT = GRANT_SQLITE_ENGINE == :grant ? {118_u16, 482_u16, 0_u16, 0_u16, 0_u16} : {182_u16, 718_u16, 0_u16, 0_u16, 0_u16}
  EXPECTED = {Change::RemoveColumn => REMOVED, Change::ChangeColumn => ALL_KEPT, Change::AddForeignKey => ALL_KEPT, Change::AddCheck => ALL_KEPT}
end

if CURRENT_ADAPTER == "sqlite"
  describe "A rebuild of a SQLite table" do
    SqliteRebuildWalk::Change.each do |change|
      description = "keeps what C keeps after #{change.to_s.underscore}, for every place and writing of a column's name"
      if SQLiteEngineReferenceLibrary.linked?
        it description do
          failures = [] of String
          counts = SqliteRebuildWalk.walk(change, failures)
          fail "#{failures.size} of the combinations differ:\n#{failures.first(12).join("\n")}" unless failures.empty?
          counts.to_tuple.should eq(SqliteRebuildWalk::EXPECTED[change])
        end
      else
        pending SQLiteEngineReferenceLibrary.pending_reason(description)
      end
    end
  end
end
