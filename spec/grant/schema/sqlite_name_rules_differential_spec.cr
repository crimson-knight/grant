require "../../support/schema_fixture"
require "../../support/sqlite_engine/reference_library"

# Which names SQLite takes for one, and when a quoted word is a name, a text
# or a value: Grant renames a column of an index as C's own RENAME COLUMN does
# (#457, #476, #519). The index has Grant's default name, so Grant writes it
# anew. What counts is what the index does: the rows a UNIQUE one refuses, its
# order, and which words of its text are names. A dump and a load keep it so.
module SqliteNameRules
  TABLE = "inr_items"

  # The column before, after, and a third name beside them.
  record Names, old : String, new : String, other : String, other_column : Bool = false

  record Behavior, refused : Array(Bool), entries : Array(Array(String?)), words : Array(String)

  # Runs SQL on one side; nil when it is refused.
  alias Side = String -> Array(Array(String?))?

  def self.names : Array(Names)
    list = [Names.new("email", "mail", "EMAIL"), Names.new("null", "nil", "NULL"), Names.new("a\"b", "c\"d", "A\"B")]
    # Grant's engine still takes é and É,
    # or k and the sign for kelvin, for one name (#496).
    return list if GRANT_SQLITE_ENGINE == :grant
    list + [Names.new("desc", "asc", "DESC"), Names.new("é", "e", "É"), Names.new("é", "e", "É", true), Names.new("É", "é", "e"),
            Names.new("k", "kk", "\u212A"), Names.new("k", "kk", "\u212A", true), Names.new("\u212A", "k", "K")]
  end

  # What follows `ON inr_items` in each CREATE INDEX. Grant's engine takes TRUE
  # as an entry for a column's name.
  def self.tails(names : Names) : Array(String)
    forms = [names.old, names.new, names.other].flat_map do |name|
      quoted = [quote(name), "`#{name}`", "[#{name}]", "'#{name}'"]
      name.includes?('"') ? quoted : [name] + quoted
    end
    old = quote(names.old)
    forms.flat_map do |form|
      ["(#{form})", "(#{form} COLLATE NOCASE)", "(kind, #{form} DESC)", "((#{form}), kind)",
       "(#{old}) WHERE kind <> #{form}", "(#{old}) WHERE kind = #{form} OR kind IS NULL"]
    end + ["((NULL), #{old})"] + (GRANT_SQLITE_ENGINE == :grant ? [] of String : ["(#{old}, (true)) WHERE kind IS NOT TRUE"])
  end

  def self.quote(name : String) : String
    "\"#{name.gsub('"', "\"\"")}\""
  end

  def self.create_table(names : Names) : String
    other = ", #{quote(names.other)} TEXT" if names.other_column
    "CREATE TABLE #{TABLE}(id INTEGER PRIMARY KEY, #{quote(names.old)} TEXT COLLATE NOCASE, kind TEXT#{other})"
  end

  # What the one index of the table does on *side*, with the column named
  # *name*. The collation of an entry that is a value sorts nothing.
  def self.behavior(side : Side, name : String, names : Names) : Behavior
    side.call("DELETE FROM #{TABLE}")
    refused = [names.old, names.new, names.other, "a", "1"].flat_map do |kind|
      ["a", "A", "a", kind].map { |value| side.call("INSERT INTO #{TABLE}(#{quote(name)}, kind) VALUES (#{literal(value)}, #{literal(kind)})").nil? }
    end
    index = side.call("SELECT name, sql FROM sqlite_schema WHERE type = 'index' AND tbl_name = '#{TABLE}'").try(&.first?) || raise "no index"
    entries = side.call("SELECT name, \"desc\", iif(name IS NULL, NULL, upper(coll)) FROM pragma_index_xinfo(#{literal(index[0].to_s)}) WHERE key = 1 ORDER BY seqno") || raise "no entries"
    Behavior.new(refused, entries, words(index[1].to_s, side))
  end

  def self.literal(text : String) : String
    "'#{text.gsub("'", "''")}'"
  end

  # The words of a CREATE INDEX after its table, each as SQLite takes it: the
  # name of a column, a text, or itself. Parentheses change nothing here. A
  # text that is a whole entry, but for its COLLATE, is a column's name.
  private def self.words(sql : String, side : Side) : Array(String)
    columns = (side.call("SELECT name FROM pragma_table_info('#{TABLE}')") || raise "no columns").compact_map(&.first)
    tokens = Grant::SQLiteEngine::CreateStatement.tokenize(sql).map(&.text)
    where = tokens.index(&.compare("WHERE", case_insensitive: true).zero?) || tokens.size
    numbered = tokens.map_with_index { |token, position| {token, position} }
    numbered[(tokens.index!("(") + 1)..].reject { |token, _| token.in?("(", ")") }.map do |token, position|
      name = Grant::SQLiteEngine::CreateStatement.unquote(token)
      column = columns.find { |own| own.compare(name, case_insensitive: true, options: Unicode::CaseOptions::ASCII) == 0 }
      before = tokens[...position].reverse.find { |other| other != "(" }
      whole_entry = position < where && (before == "," || before == TABLE || before == quote(TABLE))
      next "column #{column}" if column && (whole_entry || !token.starts_with?('\''))
      token.starts_with?('"') || token.starts_with?('\'') ? "text #{name}" : token.upcase
    end
  end

  def self.grant_side : Side
    ->(sql : String) do
      SchemaFixture.adapter.open do |db|
        rows = [] of Array(String?)
        db.query_each(sql) { |row| rows << Array.new(row.column_count) { row.read.try(&.to_s) } }
        rows.as(Array(Array(String?))?)
      end
  rescue Grant::StatementInvalid | Grant::SQLite3::Exception
    nil
    end
  end

  alias Engine = Grant::SQLite3::Engine

  # Uses the driver's C binding so the reference library has one link owner.
  def self.reference_database : Engine::Database
    code, database = Engine::LibSQLite3Engine.new.open(":memory:")
    raise "SQLite reference open failed (#{code})" unless code == Engine::OK_CODE
    database
  end

  def self.reference_rows(connection : Engine::Database, sql : String) : Array(Array(String?))?
    code, statement = connection.prepare(sql)
    return unless code == Engine::OK_CODE
    begin
      rows = [] of Array(String?)
      while (step = statement.step) == Engine::ROW_CODE
        rows << Array(String?).new(statement.column_count) do |position|
          statement.column_text(position) unless statement.column_type(position) == Grant::SQLite3::Type::NULL
        end
      end
      rows if step == Engine::DONE_CODE
    ensure
      statement.finalize_statement
    end
  end

  def self.c_side(connection : Engine::Database) : Side
    ->(sql : String) { reference_rows(connection, sql) }
  end

  # What C's own rename leaves, or nil when it refuses it; and whether C made
  # the index at all.
  def self.in_c(names : Names, tail : String) : {Bool, Behavior?}
    connection = SqliteNameRules.reference_database
    side = c_side(connection)
    side.call(create_table(names))
    return {false, nil} unless side.call("CREATE UNIQUE INDEX inr_index ON #{TABLE}#{tail}")
    return {true, nil} unless side.call("ALTER TABLE #{TABLE} RENAME COLUMN #{quote(names.old)} TO #{quote(names.new)}")
    {true, behavior(side, names.new, names)}
  ensure
    connection.try { |database| raise "SQLite reference close failed" unless database.close == Grant::SQLite3::Engine::OK_CODE }
  end

  # The same through Grant, and after a dump and a load.
  def self.in_grant(names : Names, tail : String) : {Bool, Behavior?, Behavior?}
    statements = Grant::Schema::AdapterStatements.new(SchemaFixture.adapter)
    statements.drop_table(TABLE, if_exists: true)
    side = grant_side
    side.call(create_table(names))
    return {false, nil, nil} unless side.call("CREATE UNIQUE INDEX inr_index ON #{TABLE}#{tail}")
    SchemaFixture.adapter.reset_schema_caches!
    index_info = SchemaFixture.adapter.catalog_indexes(TABLE).first
    statements.rename_index(TABLE, "inr_index", Grant::Schema::Naming.index_name(TABLE, index_info.columns))
    begin
      statements.rename_column(TABLE, names.old, names.new)
    rescue Grant::StatementInvalid | Grant::Schema::InvalidDefinition
      return {true, nil, nil}
    end
    renamed = behavior(side, names.new, names)
    side.call("DELETE FROM #{TABLE}")
    others = SchemaFixture.adapter.catalog_tables.reject(TABLE)
    dumped = Grant::Schema::Dumper.new(SchemaFixture.adapter, others.map(&.as(String | Regex))).snapshot
    statements.drop_table(TABLE)
    Grant::Schema::Loader.new(SchemaFixture.adapter).load_snapshot(dumped)
    {true, renamed, behavior(side, names.new, names)}
  end
end

if CURRENT_ADAPTER == "sqlite"
  describe "The names in a SQLite index" do
    after_all { Grant::Schema::AdapterStatements.new(SchemaFixture.adapter).drop_table(SqliteNameRules::TABLE, if_exists: true) }

    SqliteNameRules.names.each do |names|
      description = "mean after rename_column #{names.old} to #{names.new}, a dump and a load what they mean to C#{", beside the column #{names.other}" if names.other_column}"
      if SQLiteEngineReferenceLibrary.linked?
        it description do
          differing = [] of String
          compared = 0_u32
          SqliteNameRules.tails(names).each do |tail|
            made, expected = SqliteNameRules.in_c(names, tail)
            grant_made, renamed, loaded = SqliteNameRules.in_grant(names, tail)
            # Grant's engine also takes what C refuses: an index and a rename
            # that leave a name without a column (#440, #448).
            next if expected.nil? && GRANT_SQLITE_ENGINE == :grant
            compared += 1 if expected
            differing << "#{tail}: made #{grant_made}, C #{made}" unless made == grant_made
            differing << "#{tail}: renamed\n  Grant #{renamed}\n  C     #{expected}" unless renamed == expected
            differing << "#{tail}: loaded\n  Grant #{loaded}\n  C     #{expected}" unless loaded == expected
          end
          differing.first(6).join("\n").should eq("")
          compared.should be > 20_u32
        end
      else
        pending SQLiteEngineReferenceLibrary.pending_reason(description)
      end
    end
  end
end

if CURRENT_ADAPTER == "sqlite"
  describe "SQLite resolves quoted text before RENAME COLUMN" do
    after_each do
      SchemaFixture.exec "DROP VIEW IF EXISTS dq_view"
      SchemaFixture.exec "DROP TABLE IF EXISTS dq_source"
      SchemaFixture.exec "DROP TABLE IF EXISTS dq_log"
      SchemaFixture.adapter.reset_schema_caches!
    end

    ["index_dq_source_on_email", "dq_own"].each do |index_name|
      it "keeps excluded rows outside #{index_name} and refuses included duplicates" do
        SchemaFixture.exec "CREATE TABLE dq_source(email TEXT, kind TEXT)"
        SchemaFixture.exec %(CREATE UNIQUE INDEX #{index_name} ON dq_source(email) WHERE kind <> "mail")
        SchemaFixture.adapter.reset_schema_caches!
        Grant::Schema::AdapterStatements.new(SchemaFixture.adapter).rename_column(:dq_source, :email, :mail)
        SchemaFixture.exec "INSERT INTO dq_source VALUES ('a','mail'), ('a','mail'), ('b','other')"
        expect_raises(Grant::StatementInvalid, "UNIQUE constraint failed: dq_source.mail") do
          SchemaFixture.exec "INSERT INTO dq_source VALUES ('b','other')"
        end
        SchemaFixture.adapter.open(&.scalar("SELECT count(*) FROM dq_source")).should eq(3)
      end
    end

    {
      "single quoted unique key"  => %(CREATE TABLE dq_source(email TEXT, kind TEXT, UNIQUE('email' COLLATE NOCASE))),
      "single quoted primary key" => %(CREATE TABLE dq_source(email TEXT, kind TEXT, PRIMARY KEY('email'))),
      "quoted default"            => %(CREATE TABLE dq_source(email TEXT, kind TEXT, label TEXT DEFAULT "mail")),
      "chained collation"         => %(CREATE INDEX dq_chain ON dq_source('email' COLLATE BINARY COLLATE NOCASE)),
      "concatenation"             => %(CREATE INDEX dq_concat ON dq_source((email || 'email') DESC)),
      "default partial index"     => %(CREATE INDEX index_dq_source_on_email ON dq_source(email) WHERE kind <> "mail"),
      "single collation"          => %(CREATE INDEX dq_single ON dq_source('email' COLLATE NOCASE)),
      "stored generated column"   => %(CREATE TABLE dq_source(email TEXT, kind TEXT, label TEXT AS (email || "mail") STORED)),
      "trigger insert list"       => %(CREATE TRIGGER dq_trigger AFTER INSERT ON dq_log BEGIN INSERT INTO dq_source(email, kind) VALUES (NEW.mail, "mail"); END),
      "partial index"             => %(CREATE INDEX dq_own ON dq_source(email DESC) WHERE kind <> "mail"),
      "expression index"          => %(CREATE INDEX dq_expr ON dq_source(lower(email || "mail") COLLATE NOCASE)),
      "plain index"               => %(CREATE INDEX dq_plain ON dq_source("email" COLLATE NOCASE ASC)),
      "column check"              => %(CREATE TABLE dq_source(email TEXT, kind TEXT CHECK(kind <> "mail"))),
      "table check"               => %(CREATE TABLE dq_source(email TEXT, kind TEXT, CHECK("kind" <> "mail" AND email <> 'email'))),
      "generated column"          => %(CREATE TABLE dq_source(email TEXT, kind TEXT, label TEXT AS (email || "mail"))),
      "view"                      => %(CREATE VIEW dq_view AS SELECT s.email, "mail" AS "email", "it's" AS label FROM dq_source AS s WHERE "kind" <> "mail"),
      "trigger"                   => %(CREATE TRIGGER dq_trigger AFTER UPDATE OF email ON dq_source WHEN NEW.kind <> "mail" BEGIN INSERT INTO dq_log VALUES (NEW.email, "mail"); END),
      "trigger on a second table" => %(CREATE TRIGGER dq_trigger AFTER INSERT ON dq_log BEGIN UPDATE dq_source SET email = NEW.mail WHERE kind <> "mail"; END),
      "other table"               => %(CREATE INDEX dq_other ON dq_log("mail") WHERE kind <> "elsewhere"),
    }.each do |kind, definition|
      description = "matches C in the #{kind}, including neighboring identifiers"
      if SQLiteEngineReferenceLibrary.linked?
        it description do
          connection = SqliteNameRules.reference_database
          reference = SqliteNameRules.c_side(connection)
          actual = SqliteNameRules.grant_side
          setup = ["CREATE TABLE dq_log(mail TEXT, kind TEXT)"]
          setup << "CREATE TABLE dq_source(email TEXT, kind TEXT)" unless definition.starts_with?("CREATE TABLE")
          setup << definition
          setup << "ALTER TABLE dq_source RENAME COLUMN email TO mail"
          setup.each do |sql|
            reference.call(sql).should_not be_nil, sql
            SchemaFixture.exec sql
          end
          catalog = "SELECT name, sql FROM sqlite_schema WHERE name LIKE 'dq_%' ORDER BY name"
          expected = reference.call(catalog) || raise "C did not return its catalog"
          expected.empty?.should be_false
          actual.call(catalog).should eq(expected)
          operations = ["INSERT INTO dq_source(mail,kind) VALUES ('x','y')", "UPDATE dq_source SET mail='z'"]
          operations << "INSERT INTO dq_log VALUES ('u','v')" if definition.includes?("ON dq_log BEGIN")
          operations << "SELECT * FROM dq_view" if kind == "view"
          operations << "SELECT * FROM dq_source ORDER BY rowid"
          operations << "SELECT * FROM dq_log ORDER BY rowid"
          operations.each do |sql|
            rows = reference.call(sql) || raise "C refused #{sql}"
            actual.call(sql).should eq(rows), sql
          end
        ensure
          connection.try { |database| raise "SQLite reference close failed" unless database.close == Grant::SQLite3::Engine::OK_CODE }
        end
      else
        pending SQLiteEngineReferenceLibrary.pending_reason(description)
      end
    end
  end
end
