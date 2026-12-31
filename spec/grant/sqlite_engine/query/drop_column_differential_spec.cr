require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# ALTER TABLE ... DROP COLUMN edits the text of the stored CREATE TABLE
# (alter.c, dropColumnFunc). The rule: a column goes with the comma before it
# when it is the last one and with the comma behind it otherwise, and every
# other column keeps its text byte for byte. Compared with C SQLite 3.51.0:
# the stored text, the rows, the refusals, and C's integrity_check of the
# engine's file.
module DropColumnFixture
  alias Alteration = Grant::SQLiteEngine::Query::SchemaAlteration

  # Characters of one, two, three and four bytes.
  CHARACTERS = {"e", "é", "€", "😀"}
  # Where the first column or the table holds the character.
  PLACES = {:table_name, :column_name, :default, :check, :type_name, :block_comment, :line_comment}
  # Where a comma stands that separates no columns.
  COMMAS = {:none, :string, :parentheses, :comment, :block_comment_after_separator, :line_comment_after_separator}

  # A table of *width* columns and one row for it.
  record Definition, table : String, list_of_names : Array(String), sql : String do
    def list_of_setup_statements : Array(String)
      values = (0...list_of_names.size).join(", ") { |index| "'0#{index}'" }
      [sql, "INSERT INTO #{table} VALUES (#{values})"]
    end

    def drop(position : UInt8) : String
      "ALTER TABLE #{table} DROP COLUMN #{list_of_names[position]}"
    end
  end

  def self.definition(character : String, place : Symbol, comma : Symbol, width : UInt8, constrained : Bool) : Definition
    table = place == :table_name ? "t#{character}" : "t"
    list_of_names = Array.new(width.to_i) { |index| index == 0 && place == :column_name ? "c0#{character}" : "c#{index}" }
    before_last = Math.max(width.to_i - 2, 0)
    list_of_columns = list_of_names.map_with_index do |name, index|
      column = "#{name} #{index == 0 && place == :type_name ? "TEXT#{character}" : "TEXT"}"
      column += marked(name, character, place) if index == 0
      column += with_comma(name, comma) if index == before_last
      column
    end
    list = String.build do |io|
      list_of_columns.each_with_index do |column, index|
        io << ',' if index > 0
        io << after_separator(comma) if index > 0 && index == width - 1
        io << ' ' << column
      end
    end
    constraint = constrained ? ", CHECK (1 <> 2)" : ""
    Definition.new(table, list_of_names, "CREATE TABLE #{table}(#{list}#{constraint})")
  end

  private def self.marked(name : String, character : String, place : Symbol) : String
    case place
    when :default       then " DEFAULT '#{character}'"
    when :check         then " CHECK (#{name} <> '#{character}')"
    when :block_comment then " /* #{character} */"
    when :line_comment  then " -- #{character}\n"
    else                     ""
    end
  end

  private def self.with_comma(name : String, comma : Symbol) : String
    case comma
    when :string      then " CHECK (#{name} <> 'x, y')"
    when :parentheses then " CHECK (#{name} NOT IN ('x', 'y'))"
    when :comment     then " /* x, y */"
    else                   ""
    end
  end

  private def self.after_separator(comma : Symbol) : String
    case comma
    when :block_comment_after_separator then " /* x, y */"
    when :line_comment_after_separator  then " -- x, y\n"
    else                                     ""
    end
  end

  # Every definition of two to four columns with each of them, dropped alone.
  def self.each_case(character : String, & : Definition, UInt8 ->) : Nil
    PLACES.each do |place|
      COMMAS.each do |comma|
        (2_u8..4_u8).each do |width|
          {false, true}.each do |constrained|
            table = definition(character, place, comma, width, constrained)
            (0_u8...width).each { |position| yield table, position }
          end
        end
      end
    end
  end

  # C's stored text of *table* after the drop, or its error.
  def self.answer_of_c(table : Definition, position : UInt8) : {String?, String?}
    connection = SQLiteQueryOracle::Connection.new(":memory:")
    table.list_of_setup_statements.each { |sql| connection.exec(sql).try { |error| raise "C refused #{sql}: #{error}" } }
    if error = connection.exec(table.drop(position))
      return {nil, error}
    end
    {connection.query("SELECT sql FROM sqlite_schema").list_of_rows.first.first.as(String), nil}
  ensure
    connection.try(&.close)
  end

  # Runs *setup* and then *list_of_statements* on both sides, each on its own
  # file. Returns each difference; a refused statement leaves both files alike.
  def self.differences(setup : Array(String), list_of_statements : Array(String)) : Array(String)
    directory = File.tempname("drop-column")
    pair = SQLiteWriteOracle::Pair.new(directory)
    found = [] of String
    begin
      statements = ["PRAGMA synchronous = OFF"] + setup + list_of_statements +
                   ["SELECT sql FROM sqlite_schema ORDER BY name", "PRAGMA integrity_check"]
      statements.each do |sql|
        pair.step(sql).try { |difference| found << "#{sql}: #{difference}" }
      end
      pair.file_difference.try { |difference| found << "#{setup.first}: #{difference}" }
    ensure
      pair.close
      FileUtils.rm_rf(directory)
    end
    found
  end

  # What both sides answer to *sql* after *setup*: C's error and the engine's.
  # The engine's file has to keep its bytes when the engine refuses.
  def self.refusals(setup : Array(String), sql : String) : {String?, String?}
    directory = File.tempname("drop-column-refused")
    pair = SQLiteWriteOracle::Pair.new(directory)
    setup.each { |statement| pair.step(statement).should be_nil }
    before = File.read(pair.engine_path)
    errors = {pair.c_step(sql).outcome.error, pair.engine_step(sql).outcome.error}
    File.read(pair.engine_path).should eq(before) if errors[1]
    pair.engine_step("SELECT * FROM t").outcome.error.should be_nil
    errors
  ensure
    pair.try(&.close)
    directory.try { |path| FileUtils.rm_rf(path) }
  end
end

describe Grant::SQLiteEngine::Query::SchemaAlteration do
  describe ".without_column" do
    it "removes the last column with the comma before it" do
      DropColumnFixture::Alteration.without_column("CREATE TABLE t(a TEXT DEFAULT 'é', b TEXT, c TEXT)", 2)
        .should eq("CREATE TABLE t(a TEXT DEFAULT 'é', b TEXT)")
    end

    context "at the boundary of the column list" do
      it "removes the first column with the comma behind it" do
        DropColumnFixture::Alteration.without_column("CREATE TABLE t(é TEXT, b TEXT)", 0).should eq("CREATE TABLE t(b TEXT)")
      end

      it "keeps a table constraint behind the last column" do
        DropColumnFixture::Alteration.without_column("CREATE TABLE t(a TEXT, é TEXT, CHECK (a <> '€'))", 1)
          .should eq("CREATE TABLE t(a TEXT, CHECK (a <> '€'))")
      end
    end

    context "just past the boundary of the column list" do
      it "leaves the text as it is" do
        sql = "CREATE TABLE t(a TEXT, é TEXT)"
        DropColumnFixture::Alteration.without_column(sql, 2).should eq(sql)
      end

      it "raises where C's comma, inside a comment, leaves no statement" do
        expect_raises(Grant::SQLiteEngine::SQL::ParseError, "incomplete input") do
          DropColumnFixture::Alteration.without_column("CREATE TABLE t(a TEXT, /* é, y */ b TEXT)", 1)
        end
      end
    end
  end
end

describe "ALTER TABLE ... DROP COLUMN against C SQLite 3.51.0" do
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason("the comparison")
    next
  end

  # The walk in memory: the stored text or the refusal of every definition.
  DropColumnFixture::CHARACTERS.each do |character|
    it "stores C's text for every definition with a character of #{character.bytesize} bytes" do
      cases = 0_u32
      refused = 0_u32
      found = [] of String
      DropColumnFixture.each_case(character) do |table, position|
        cases += 1
        text, error = DropColumnFixture.answer_of_c(table, position)
        begin
          stored = DropColumnFixture::Alteration.without_column(table.sql, position.to_i)
          found << "#{table.drop(position)} of #{table.sql}: C #{text || error}, engine #{stored}" unless stored == text
        rescue refusal : Grant::SQLiteEngine::SQL::ParseError
          refused += 1
          wanted = "error in table #{table.table} after drop column: #{refusal.message}"
          found << "#{table.drop(position)} of #{table.sql}: C #{text || error}, engine #{wanted}" unless wanted == error
        end
      end
      found.first(5).should be_empty
      cases.should eq(756)
      # The last of two, three and four columns, seven places, two kinds of
      # comment behind the separator, with and without a table constraint.
      refused.should eq(84)
    end

    it "keeps C's rows and a sound file for a character of #{character.bytesize} bytes" do
      found = [] of String
      DropColumnFixture::PLACES.each do |place|
        DropColumnFixture::COMMAS.each do |comma|
          (1_u8..4_u8).each do |width|
            table = DropColumnFixture.definition(character, place, comma, width, false)
            statements = [table.drop(width - 1), "SELECT *, typeof(#{table.list_of_names.first}) FROM #{table.table}",
                          "INSERT INTO #{table.table}(#{table.list_of_names.first}) VALUES ('007')", "SELECT * FROM #{table.table}"]
            found.concat(DropColumnFixture.differences(table.list_of_setup_statements, statements))
          end
        end
      end
      found.first(5).should be_empty
    end
  end

  it "keeps the declared type and the leading zero of the column before it" do
    setup = ["CREATE TABLE person(id INTEGER, name TEXT DEFAULT 'José', zip TEXT, note TEXT)",
             "INSERT INTO person VALUES (1, 'a', '01234', 'n')"]
    statements = ["ALTER TABLE person DROP COLUMN note", "SELECT zip, typeof(zip) FROM person", "PRAGMA table_info(person)"]
    DropColumnFixture.differences(setup, statements).should be_empty
  end

  it "keeps each part a column can end with" do
    list_of_endings = ["zip VARCHAR", "zip INTEGER", "zip BLOB", "zip REAL", "zip", "zip TEXT NOT NULL", "zip TEXT COLLATE NOCASE", "zip INT DEFAULT 1200",
                       "zip TEXT DEFAULT true", "zip TEXT DEFAULT CURRENT_TIMESTAMP", "zip TEXT REFERENCES parent", "zip TEXT UNIQUE", "zip DECIMAL(10,2)", "zip é"]
    list_of_endings.each do |column|
      setup = ["CREATE TABLE t(name TEXT DEFAULT 'é€😀', #{column}, note TEXT)", "INSERT INTO t VALUES ('a', '0123', 'n')"]
      DropColumnFixture.differences(setup, ["ALTER TABLE t DROP COLUMN note", "SELECT *, typeof(zip) FROM t", "PRAGMA table_info(t)"]).should be_empty
    end
  end

  it "keeps a longer text than the character count of the definition" do
    setup = ["CREATE TABLE t(a TEXT DEFAULT '#{"😀" * 200}', b TEXT, c TEXT, d TEXT)", "INSERT INTO t(b, c, d) VALUES ('01', '02', '03')"]
    statements = ["ALTER TABLE t DROP COLUMN d", "SELECT * FROM t", "ALTER TABLE t DROP COLUMN c", "SELECT * FROM t"]
    DropColumnFixture.differences(setup, statements).should be_empty
  end

  it "keeps the text through ADD COLUMN, RENAME COLUMN and RENAME TO" do
    setup = ["CREATE TABLE t(é TEXT DEFAULT '€, x', /* 😀, y */ b TEXT, c TEXT)", "INSERT INTO t VALUES ('01', '02', '03')"]
    statements = ["ALTER TABLE t ADD COLUMN d TEXT DEFAULT 'ü, z'", "ALTER TABLE t RENAME COLUMN b TO ß", "ALTER TABLE t RENAME TO tö",
                  "ALTER TABLE tö DROP COLUMN d", "ALTER TABLE tö DROP COLUMN c", "SELECT * FROM tö"]
    DropColumnFixture.differences(setup, statements).should be_empty
  end

  it "keeps every column of a table without rows" do
    (1_u8..20_u8).each do |count|
      setup = ["CREATE TABLE t(id INTEGER, name TEXT DEFAULT '#{"é" * count}', zip TEXT, note TEXT)"]
      DropColumnFixture.differences(setup, ["ALTER TABLE t DROP COLUMN note", "PRAGMA table_info(t)"]).should be_empty
    end
  end

  it "refuses with C's message and leaves the file as it was" do
    {
      "a TEXT, /* x, y */ é TEXT"                   => "error in table t after drop column: incomplete input",
      "a TEXT, -- x, y\n é TEXT"                    => "error in table t after drop column: incomplete input",
      "a TEXT, /* x, y */ é TEXT, CHECK (a <> 'b')" => "error in table t after drop column: incomplete input",
      "a TEXT, -- x, y\n é TEXT\n"                  => "error in table t after drop column: incomplete input",
      "é TEXT"                                      => %(cannot drop column "é": no other columns exist),
      "a TEXT, é TEXT PRIMARY KEY"                  => %(cannot drop PRIMARY KEY column: "é"),
      "a TEXT, é TEXT UNIQUE"                       => %(cannot drop UNIQUE column: "é"),
      "a TEXT, b TEXT"                              => %(no such column: "é"),
    }.each do |columns, message|
      DropColumnFixture.refusals(["CREATE TABLE t(#{columns})", "INSERT INTO t(a) VALUES ('01')"].first(columns.starts_with?("a ") ? 2 : 1),
        "ALTER TABLE t DROP COLUMN é").should eq({message, message})
    end
  end

  it "drops a last column that holds commas of its own" do
    {"a TEXT DEFAULT 'é', b DECIMAL(10,2)", "a TEXT DEFAULT 'é', b TEXT DEFAULT 'x, y'", "a TEXT DEFAULT 'é', b TEXT DEFAULT (max(1, 2, 3))"}.each do |columns|
      setup = ["CREATE TABLE t(#{columns})", "INSERT INTO t VALUES ('01', '02')"]
      DropColumnFixture.differences(setup, ["ALTER TABLE t DROP COLUMN b", "SELECT * FROM t"]).should be_empty
    end
  end

  it "drops a column whose comment holds a comma in another place" do
    {"a TEXT /* é, y */, b TEXT", "/* é, y */ a TEXT, b TEXT", "a TEXT, b /* é, y */ TEXT", "a TEXT, b TEXT /* é, y */", "a TEXT, /* é */ b TEXT"}.each do |columns|
      setup = ["CREATE TABLE t(#{columns})", "INSERT INTO t VALUES ('01', '02')"]
      DropColumnFixture.differences(setup, ["ALTER TABLE t DROP COLUMN b", "SELECT * FROM t"]).should be_empty
    end
  end

  # C cuts at the comma inside the comment, and the first table constraint ends
  # up inside what is left of that comment: a CHECK or FOREIGN KEY is lost with
  # no error, and a PRIMARY KEY or UNIQUE leaves its index without an owner.
  it "keeps the table constraint that C loses in a comment" do
    {
      "CHECK (a <> 'é')"                     => {nil, "INSERT INTO t VALUES ('é')", "CHECK constraint failed: a <> 'é'"},
      "FOREIGN KEY (a) REFERENCES parent(é)" => {nil, "INSERT INTO t VALUES ('é')", "FOREIGN KEY constraint failed"},
      "PRIMARY KEY (a)"                      => {"sqlite_autoindex_t_1", "INSERT INTO t VALUES ('01')", "UNIQUE constraint failed: t.a"},
      "UNIQUE (a)"                           => {"sqlite_autoindex_t_1", "INSERT INTO t VALUES ('01')", "UNIQUE constraint failed: t.a"},
    }.each do |constraint, (orphan, breaking_insert, refusal)|
      directory = File.tempname("drop-column-constraint")
      pair = SQLiteWriteOracle::Pair.new(directory)
      begin
        ["PRAGMA foreign_keys = ON", "CREATE TABLE parent(é TEXT PRIMARY KEY)", "INSERT INTO parent VALUES ('01')",
         "CREATE TABLE t(a TEXT, -- x, y\n b TEXT, #{constraint},\n CHECK (a <> 'z'))", "INSERT INTO t VALUES ('01', '02')"].each { |sql| pair.step(sql).should be_nil }
        error_of_c = pair.c_step("ALTER TABLE t DROP COLUMN b").outcome.error
        if orphan
          error_of_c.should eq("error in index #{orphan} after drop column: orphan index")
        else
          error_of_c.should be_nil
          pair.c_connection.query("SELECT sql FROM sqlite_schema WHERE name = 't'").list_of_rows.should eq([["CREATE TABLE t(a TEXT, -- x, #{constraint},\n CHECK (a <> 'z'))"]])
          pair.c_step(breaking_insert).outcome.error.should be_nil
        end
        pair.engine_step("ALTER TABLE t DROP COLUMN b").outcome.error.should be_nil
        pair.engine_step("SELECT sql FROM sqlite_schema WHERE name = 't'").outcome.list_of_rows.should eq([["CREATE TABLE t(a TEXT, #{constraint},\n CHECK (a <> 'z'))"]])
        pair.engine_step(breaking_insert).outcome.error.should eq(refusal)
        SQLiteWriteOracle::Pair.checked_dump(pair.engine_path).first.should eq("ok")
      ensure
        pair.close
        FileUtils.rm_rf(directory)
      end
    end
  end
end
