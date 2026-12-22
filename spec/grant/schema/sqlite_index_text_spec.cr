require "../../support/schema_fixture"

# What Grant writes again on SQLite, a renamed index or a dump, comes from the
# CREATE text the database keeps, so no part of an index or a column is lost
# (#457, #476, #477). The examples run on the engine the suite runs on.
module SqliteIndexText
  TABLE   = "ixt_users"
  RENAMED = "ixt_people"

  # What follows the opening parenthesis of a CREATE INDEX that ends in the
  # column city.
  INDEXES = {
    %{email COLLATE NOCASE, city)},
    %{"email"COLLATE NOCASE, city)},
    %{[email]COLLATE NOCASE, city)},
    %{(email)COLLATE NOCASE, city)},
    %{email COLLATE"NOCASE", city)},
    %{email/* why */COLLATE/**/nocase -- not BINARY\n, city)},
    %{"email" COLLATE RTRIM DESC, city)},
    %{email DESC, city)},
    %{email COLLATE NOCASE, name DESC, city)},
    %{"order", city)},
    %{"order" COLLATE NOCASE, city)},
    %{"a,b" COLLATE NOCASE, city)},
    %{"odd name", city)},
    %{"odd name" COLLATE NOCASE DESC, city)},
    %{"p)q", email COLLATE NOCASE, city)},
    %{"it's ""it""" COLLATE NOCASE, city)},
    %{nc, city)},
    %{nc COLLATE BINARY, city)},
    %{name DESC, city DESC)},
    %{lower(name) DESC, city)},
    %{(name || ' COLLATE x)') -- why\n, city)},
    %{email COLLATE NOCASE, city)WHERE name <> 'x WHERE y'},
  }

  def self.adapter : Grant::Adapter::Base
    SchemaFixture.adapter
  end

  def self.statements : Grant::Schema::AdapterStatements
    Grant::Schema::AdapterStatements.new(adapter)
  end

  def self.reset : Nil
    [TABLE, RENAMED].each { |table| statements.drop_table(table, if_exists: true) }
  end

  def self.create : Nil
    reset
    SchemaFixture.exec <<-SQL
      CREATE TABLE #{TABLE}(id INTEGER PRIMARY KEY, email TEXT, name TEXT, "order" TEXT, "a,b" TEXT,
        "odd name" TEXT, "p)q" TEXT, "it's ""it""" TEXT, nc TEXT COLLATE NOCASE, city TEXT)
      SQL
    adapter.reset_schema_caches!
  end

  # Creates an index and returns its name: Grant's default one for its
  # columns, or *name*.
  def self.create_index(tail : String, name : String? = nil) : String
    SchemaFixture.exec "CREATE UNIQUE INDEX ixt_first ON #{TABLE}(#{tail}"
    adapter.reset_schema_caches!
    info = adapter.catalog_indexes(TABLE).first
    name ||= Grant::Schema::Naming.index_name(TABLE, info.columns)
    statements.rename_index(TABLE, "ixt_first", name)
    name
  end

  # Makes an index with Grant's default name on a table with the column *name*,
  # renames that column and checks that the index is the same on the new name.
  # Grant writes such an index again itself; one with another name is SQLite's
  # to change. Returns its condition.
  def self.renamed_condition(name : String, columns : Array(String), order : Hash(Symbol, Symbol), where : String?) : String?
    reset
    SchemaFixture.exec %(CREATE TABLE #{TABLE}(id INTEGER PRIMARY KEY, city TEXT, "#{name}" TEXT))
    default_name = Grant::Schema::Naming.index_name(TABLE, columns.map(&.partition(' ').first))
    statements.add_index(TABLE, columns, name: default_name, order: order, where: where)
    before = indexes(TABLE).first
    keys = before[3].map { |column| {column[0] == name ? "fresh" : column[0], column[1], column[2]} }
    statements.rename_column(TABLE, name, "fresh")
    indexes(TABLE).should eq([{Grant::Schema::Naming.index_name(TABLE, keys.compact_map(&.first)), before[1], before[2], keys}])
    stored = adapter.open(&.scalar("SELECT sql FROM sqlite_master WHERE type = 'index' AND tbl_name = '#{TABLE}'")).to_s
    Grant::Schema::SqliteStoredSql.index_parts(stored).where
  end

  # Every index of *table*: name, unique, partial, and the rows of
  # pragma_index_xinfo.
  def self.indexes(table : String) : Array({String, Int64, Int64, Array({String?, Int64, String?})})
    adapter.open do |db|
      db.query_all("SELECT name, \"unique\", partial FROM pragma_index_list('#{table}') ORDER BY name", as: {String, Int64, Int64}).map do |name, unique, partial|
        rows = db.query_all("SELECT name, \"desc\", upper(coll) FROM pragma_index_xinfo('#{name.gsub("'", "''")}') WHERE key = 1 ORDER BY seqno", as: {String?, Int64, String?})
        {name, unique, partial, rows}
      end
    end
  end

  # What an index is apart from its name.
  def self.shapes(table : String) : Array({Int64, Int64, Array({String?, Int64, String?})})
    indexes(table).map { |_, unique, partial, rows| {unique, partial, rows} }
  end

  def self.snapshot : Grant::Schema::SchemaSnapshot
    others = adapter.catalog_tables.reject { |name| name == TABLE }
    Grant::Schema::Dumper.new(adapter, others.map(&.as(String | Regex))).snapshot
  end

  def self.reload : Nil
    dumped = snapshot
    reset
    Grant::Schema::Loader.new(adapter).load_snapshot(dumped)
  end

  def self.refuses_other_case?(column : String, table : String = TABLE) : Bool
    SchemaFixture.exec "INSERT INTO #{table}(#{column}, city) VALUES ('Bob@x', 'N')"
    SchemaFixture.exec "INSERT INTO #{table}(#{column}, city) VALUES ('BOB@x', 'N')"
    false
  rescue error : Grant::StatementInvalid
    error.message.to_s.should contain("UNIQUE constraint failed")
    true
  end
end

if CURRENT_ADAPTER == "sqlite"
  describe "The text of a SQLite index" do
    before_each { SqliteIndexText.create }
    after_all { SqliteIndexText.reset }

    SqliteIndexText::INDEXES.each do |tail|
      it "stays whole through rename_index, rename_table, rename_column, a dump and a load: #{tail.inspect}" do
        SchemaFixture.exec "CREATE UNIQUE INDEX ixt_first ON #{SqliteIndexText::TABLE}(#{tail}"
        first = SqliteIndexText.shapes(SqliteIndexText::TABLE)
        SchemaFixture.exec "DROP INDEX ixt_first"
        statements = SqliteIndexText.statements

        name = SqliteIndexText.create_index(tail)
        SqliteIndexText.indexes(SqliteIndexText::TABLE).map(&.first).should eq([name])
        SqliteIndexText.shapes(SqliteIndexText::TABLE).should eq(first)

        statements.rename_table(SqliteIndexText::TABLE, SqliteIndexText::RENAMED)
        SqliteIndexText.indexes(SqliteIndexText::RENAMED).map(&.first).should eq([name.sub(SqliteIndexText::TABLE, SqliteIndexText::RENAMED)])
        SqliteIndexText.shapes(SqliteIndexText::RENAMED).should eq(first)
        statements.rename_table(SqliteIndexText::RENAMED, SqliteIndexText::TABLE)

        statements.rename_column(SqliteIndexText::TABLE, :city, :town)
        SqliteIndexText.indexes(SqliteIndexText::TABLE).map(&.first).should eq([name.sub(/city\z/, "town")])
        statements.rename_column(SqliteIndexText::TABLE, :town, :city)
        SqliteIndexText.shapes(SqliteIndexText::TABLE).should eq(first)

        SqliteIndexText.reload
        SqliteIndexText.indexes(SqliteIndexText::TABLE).map(&.first).should eq([name])
        SqliteIndexText.shapes(SqliteIndexText::TABLE).should eq(first)
        SqliteIndexText.adapter.open(&.scalar("PRAGMA integrity_check")).should eq("ok")
      end
    end

    it "keeps a UNIQUE index from taking values that differ only in case after a rename and after a load" do
      SqliteIndexText.create_index(%{"order" COLLATE NOCASE, city)}, "ixt_ci")
      SqliteIndexText.refuses_other_case?(%("order")).should be_true
      SqliteIndexText.reload
      SqliteIndexText.refuses_other_case?(%("order")).should be_true
    end

    it "is dumped as a name, a column with its collation, or an expression, with its order" do
      SqliteIndexText.create_index(%{email COLLATE NOCASE DESC, "odd name", lower(name) DESC, city)}, "ixt_ci")
      SqliteIndexText.snapshot.to_crystal.should contain(
        %q(t.index ["\"email\" COLLATE NOCASE", "\"odd name\"", "lower(name)", "city"], name: "ixt_ci", unique: true, order: {"\"email\" COLLATE NOCASE" => "DESC", "lower(name)" => "DESC"}))
    end

    it "stays when the new name is taken, outside and inside a transaction" do
      SqliteIndexText.create_index("email DESC, city)", "ixt_kept")
      SchemaFixture.exec "CREATE INDEX ixt_taken ON #{SqliteIndexText::TABLE}(name)"
      before = SqliteIndexText.indexes(SqliteIndexText::TABLE)
      statements = SqliteIndexText.statements
      expect_raises(Grant::StatementInvalid, "index ixt_taken already exists") { statements.rename_index(SqliteIndexText::TABLE, "ixt_kept", "ixt_taken") }
      SqliteIndexText.indexes(SqliteIndexText::TABLE).should eq(before)
      statements.transaction do |inner|
        expect_raises(Grant::StatementInvalid, "index ixt_taken already exists") { inner.rename_index(SqliteIndexText::TABLE, "ixt_kept", "ixt_taken") }
        inner.rename_index(SqliteIndexText::TABLE, "ixt_kept", "ixt_after")
      end
      SqliteIndexText.indexes(SqliteIndexText::TABLE).map(&.first).should eq(["ixt_after", "ixt_taken"])
    end

    it "keeps its name when the table or column cannot be renamed" do
      SqliteIndexText.create_index("email, city)")
      before = SqliteIndexText.indexes(SqliteIndexText::TABLE)
      SchemaFixture.exec "CREATE TABLE #{SqliteIndexText::RENAMED}(x)"
      statements = SqliteIndexText.statements
      expect_raises(Grant::StatementInvalid) { statements.rename_table(SqliteIndexText::TABLE, SqliteIndexText::RENAMED) }
      SqliteIndexText.indexes(SqliteIndexText::TABLE).should eq(before)
      expect_raises(Grant::StatementInvalid) { statements.rename_column(SqliteIndexText::TABLE, :city, :name) }
      SqliteIndexText.indexes(SqliteIndexText::TABLE).should eq(before)
    end

    it "keeps a text in its condition that equals the renamed column or table" do
      statements = SqliteIndexText.statements
      statements.add_index(SqliteIndexText::TABLE, :email, unique: true, where: "city = 'email' OR city = '#{SqliteIndexText::TABLE}'")
      statements.rename_column(SqliteIndexText::TABLE, :email, :mail)
      statements.rename_table(SqliteIndexText::TABLE, SqliteIndexText::RENAMED)
      SqliteIndexText.indexes(SqliteIndexText::RENAMED).map(&.first).should eq(["index_#{SqliteIndexText::RENAMED}_on_mail"])
      ["email", SqliteIndexText::TABLE].each do |city|
        SchemaFixture.exec "INSERT INTO #{SqliteIndexText::RENAMED}(mail, city) VALUES ('#{city}@x', '#{city}')"
        expect_raises(Grant::StatementInvalid, "UNIQUE constraint failed") do
          SchemaFixture.exec "INSERT INTO #{SqliteIndexText::RENAMED}(mail, city) VALUES ('#{city}@x', '#{city}')"
        end
      end
    end

    it "takes a new name with its schema" do
      SqliteIndexText.create_index("email, city)", "ixt_name")
      statements = SqliteIndexText.statements
      statements.rename_index(SqliteIndexText::TABLE, "ixt_name", "main.ixt_other")
      SqliteIndexText.indexes(SqliteIndexText::TABLE).map(&.first).should eq(["ixt_other"])
      statements.remove_index(SqliteIndexText::TABLE, name: "main.ixt_other")
      SqliteIndexText.indexes(SqliteIndexText::TABLE).should be_empty
    end

    it "is no reason to put a batch of the app's own in a savepoint" do
      statements = SqliteIndexText.statements
      insert = "INSERT INTO #{SqliteIndexText::TABLE}(city) VALUES ('x')"
      statements.execute_batch([insert, "VACUUM"])
      statements.execute_batch(["BEGIN IMMEDIATE", insert, "COMMIT"])
      SqliteIndexText.adapter.open(&.scalar("SELECT count(*) FROM #{SqliteIndexText::TABLE}")).should eq(2)
    end

    it "renames a column named like a word its index uses" do
      statements = SqliteIndexText.statements
      # NULL is always the value. TRUE and FALSE are the column when the table
      # has one of that name, as C's own RENAME COLUMN shows.
      {
        {"where", ["where"], {} of Symbol => Symbol, "city <> 'x'", "city <> 'x'"},
        {"is", ["is"], {} of Symbol => Symbol, "city IS NOT NULL", "city IS NOT NULL"},
        {"not", ["not", "city"], {} of Symbol => Symbol, "city IS NOT NULL", "city IS NOT NULL"},
        {"null", ["null"], {} of Symbol => Symbol, "city IS NOT NULL", "city IS NOT NULL"},
        {"null", ["null", "city"], {} of Symbol => Symbol, "city IS NULL OR city NOT IN ('x', NULL)", "city IS NULL OR city NOT IN ('x', NULL)"},
        {"true", ["true"], {} of Symbol => Symbol, "city IS NOT TRUE", "city IS NOT \"fresh\""},
        {"false", ["false"], {} of Symbol => Symbol, "city = false", "city = \"fresh\""},
        {"current_date", ["current_date"], {} of Symbol => Symbol, "city <> 'current_date'", "city <> 'current_date'"},
        {"and", ["and"], {} of Symbol => Symbol, "city > 'a' AND id > 0", "city > 'a' AND id > 0"},
        {"or", ["or"], {} of Symbol => Symbol, "city > 'a' OR id > 0", "city > 'a' OR id > 0"},
        {"between", ["between"], {} of Symbol => Symbol, "id BETWEEN 1 AND 9", "id BETWEEN 1 AND 9"},
        {"when", ["when"], {} of Symbol => Symbol, "CASE WHEN id THEN 1 END", "CASE WHEN id THEN 1 END"},
        {"collate", ["collate COLLATE NOCASE"], {} of Symbol => Symbol, nil, nil},
      }.each do |name, columns, order, where, where_after|
        SqliteIndexText.renamed_condition(name, columns, order, where).should eq(where_after)
      end
    ensure
      SqliteIndexText.create
    end

    # On Grant's engine, ALTER TABLE ... RENAME COLUMN itself still changes the
    # DESC and the collation in the index too, and fails (#450).
    {
      {"desc", ["city", "desc"], {:city => :desc}},
      {"nocase", ["nocase COLLATE NOCASE", "city"], {} of Symbol => Symbol},
    }.each do |name, columns, order|
      if GRANT_SQLITE_ENGINE == :grant
        pending "renames a column named #{name} beside that word"
      else
        it "renames a column named #{name} beside that word" do
          SqliteIndexText.renamed_condition(name, columns, order, nil).should be_nil
        ensure
          SqliteIndexText.create
        end
      end
    end

    it "takes a name that differs only in case, and the name it has" do
      SqliteIndexText.create_index("email DESC, city)", "ixt_name")
      statements = SqliteIndexText.statements
      statements.rename_index(SqliteIndexText::TABLE, "ixt_name", "IXT_Name")
      statements.rename_index(SqliteIndexText::TABLE, "IXT_Name", "IXT_Name")
      SqliteIndexText.indexes(SqliteIndexText::TABLE).map(&.first).should eq(["IXT_Name"])
      statements.rename_column(SqliteIndexText::TABLE, :city, :City)
      SqliteIndexText.adapter.schema.columns(SqliteIndexText::TABLE).map(&.name).should contain("City")
    end

    it "is written by add_index as a column with its collation, which counts as the same index as the older form" do
      statements = SqliteIndexText.statements
      create = ->(form : String) { SchemaFixture.exec "CREATE UNIQUE INDEX ixt_ci ON #{SqliteIndexText::TABLE} (#{form})" }
      stored = -> { SqliteIndexText.adapter.open(&.scalar("SELECT sql FROM sqlite_master WHERE name = 'ixt_ci'")) }
      statements.add_index(SqliteIndexText::TABLE, "order COLLATE NOCASE", name: "ixt_ci", unique: true, order: :desc)
      stored.call.should eq(%(CREATE UNIQUE INDEX "ixt_ci" ON "#{SqliteIndexText::TABLE}" ("order" COLLATE NOCASE DESC)))
      statements.remove_index(SqliteIndexText::TABLE, name: "ixt_ci")
      expect_raises(Grant::StatementInvalid, "no such column: emial") do
        statements.add_index(SqliteIndexText::TABLE, "emial COLLATE NOCASE", name: "ixt_ci", unique: true)
      end
      ["(email COLLATE NOCASE)", %("email" COLLATE NOCASE)].each do |form|
        create.call(form)
        text = stored.call
        statements.add_index(SqliteIndexText::TABLE, "email COLLATE NOCASE", name: "ixt_ci", unique: true, if_not_exists: true)
        stored.call.should eq(text)
        # Grant's own engine calls a term in parentheses an expression (#428),
        # so only the load shows what that dump holds.
        SqliteIndexText.snapshot.to_crystal.should contain(%q(t.index ["\"email\" COLLATE NOCASE"], name: "ixt_ci", unique: true)) unless form.starts_with?('(')
        SqliteIndexText.reload
        # Grant's own engine dumps the older form's name as it was written.
        stored.call.should match(/\ACREATE UNIQUE INDEX "ixt_ci" ON "#{SqliteIndexText::TABLE}" \("?email"? COLLATE NOCASE\)\z/)
        SqliteIndexText.refuses_other_case?("email").should be_true
        SqliteIndexText.create
      end
    end
  end

  describe "The collation of a SQLite column" do
    before_each { SqliteIndexText.create }
    after_all { SqliteIndexText.reset }

    it "is in the dump and in the table a load makes" do
      SqliteIndexText.create_index("nc, city)", "ixt_ci")
      text = SqliteIndexText.snapshot.to_crystal
      text.should contain(%(t.text "nc", collation: "NOCASE"\n))
      text.should contain(%(t.text "email"\n))
      SqliteIndexText.reload
      SqliteIndexText.refuses_other_case?("nc").should be_true
      SqliteIndexText.snapshot.to_crystal.should eq(text)
    end

    it "may be given in quotes" do
      [%("NOCASE"), "'NOCASE'", "[NOCASE]", "nocase"].each do |collation|
        SqliteIndexText.reset
        statements = SqliteIndexText.statements
        statements.create_table(SqliteIndexText::TABLE) do |t|
          t.string :email, collation: collation
          t.string :city
        end
        statements.add_column(SqliteIndexText::TABLE, :nick, :string, collation: collation)
        statements.change_column(SqliteIndexText::TABLE, :city, :text, collation: collation)
        extras = SqliteIndexText.snapshot.to_crystal.scan(/collation: "(\w+)"/).map(&.[1].upcase)
        extras.should eq(["NOCASE", "NOCASE", "NOCASE"])
      end
    end

    it "is kept for key columns, odd names and a type Grant has no kind for" do
      SqliteIndexText.reset
      SchemaFixture.exec <<-SQL
        CREATE TABLE #{SqliteIndexText::TABLE}(code VARCHAR(8) NOT NULL COLLATE "NOCASE", "My Key" ODD DEFAULT 'x' COLLATE rtrim,
          plain TEXT COLLATE binary, city TEXT, n INT CHECK (n COLLATE nocase <> 1), PRIMARY KEY (code, "My Key"))
        SQL
      SqliteIndexText.adapter.reset_schema_caches!
      text = SqliteIndexText.snapshot.to_crystal
      text.scan(/t\.\w+ "([^"\n]+)".* collation: "(\w+)"/).map { |match| {match[1], match[2]} }.should eq([{"code", "NOCASE"}, {"My Key", "rtrim"}])
      SqliteIndexText.reload
      SqliteIndexText.refuses_other_case?("code").should be_true
    end
  end
end

if CURRENT_ADAPTER == "sqlite"
  describe Grant::Schema::AdapterStatements do
    # collar: none, a list of statements has no bounds
    describe "#execute_together" do
      it "undoes every statement when one fails, and #execute_batch keeps those before it" do
        SqliteIndexText.create
        statements = SqliteIndexText.statements
        batch = ["INSERT INTO #{SqliteIndexText::TABLE}(city) VALUES ('x')", "INSERT INTO nothing_here VALUES (1)"]
        count = -> { SqliteIndexText.adapter.open(&.scalar("SELECT count(*) FROM #{SqliteIndexText::TABLE}")) }
        expect_raises(Grant::StatementInvalid, "nothing_here") { statements.execute_together(batch) }
        count.call.should eq(0)
        expect_raises(Grant::StatementInvalid, "nothing_here") { statements.execute_batch(batch) }
        count.call.should eq(1)
      ensure
        SqliteIndexText.reset
      end
    end
  end
end

# collar: none, the module holds only class methods, whose results are strings and hashes
describe Grant::Schema::SqliteStoredSql do
  stored = Grant::Schema::SqliteStoredSql

  # collar: none, SQL text has no bounds
  describe ".rename_index" do
    it "changes the name and keeps every other byte" do
      {
        %(CREATE INDEX i ON t(a))                                     => %(CREATE INDEX "n" ON t(a)),
        %(CREATE UNIQUE INDEX "i ON t"ON[t](a  DESC)--c\n)            => %(CREATE UNIQUE INDEX "n"ON[t](a  DESC)--c\n),
        %(create /* INDEX x */ index if not exists aux.[i] on t("é")) => %(create /* INDEX x */ index if not exists "n" on t("é")),
        %(CREATE INDEX "if" ON t(a))                                  => %(CREATE INDEX "n" ON t(a)),
      }.each { |sql, renamed| stored.rename_index(sql, %("n")).should eq(renamed) }
    end

    it "refuses text that names no index" do
      expect_raises(Grant::Schema::InvalidDefinition) { stored.rename_index("CREATE TABLE t(a)", %("n")) }
      expect_raises(Grant::Schema::InvalidDefinition) { stored.rename_index("CREATE INDEX", %("n")) }
    end
  end

  # collar: none, SQL text has no bounds
  describe ".rename_index_column" do
    it "changes the column in the entries and the condition, and nothing else" do
      stored.rename_index_column(%(CREATE INDEX a ON a(A, lower("a"), 'a' COLLATE NOCASE, [a] COLLATE a DESC, a(b), a || 'a' /* a */, CAST(b AS a)) WHERE a.a <> 'a' AND b LIKE a), "a", "c d").should eq(
        %(CREATE INDEX a ON a("c d", lower("c d"), "c d" COLLATE NOCASE, "c d" COLLATE a DESC, a(b), "c d" || 'a' /* a */, CAST(b AS a)) WHERE a."c d" <> 'a' AND b LIKE "c d"))
      stored.rename_index_column("CREATE INDEX i ON t(b LIKE 'x')", "like", "c").should eq("CREATE INDEX i ON t(b LIKE 'x')")
    end

    # What C's own RENAME COLUMN changes in each.
    it "tells a column named like a word of SQL from the word" do
      [
        {"desc", "(kind, desc DESC, desc)", "(kind, # DESC, #)"},
        {"desc", "(kind DESC, desc COLLATE NOCASE DESC)", "(kind DESC, # COLLATE NOCASE DESC)"},
        {"asc", "(asc, kind ASC) WHERE asc > 1", "(#, kind ASC) WHERE # > 1"},
        {"where", %{("where") WHERE "where" > 0}, "(#) WHERE # > 0"},
        {"is", %{("is") WHERE z IS NOT NULL}, "(#) WHERE z IS NOT NULL"},
        {"not", %{("not") WHERE z IS NOT NULL AND NOT "not"}, "(#) WHERE z IS NOT NULL AND NOT #"},
        {"null", %{("null") WHERE z IS NOT NULL}, "(#) WHERE z IS NOT NULL"},
        {"collate", %{("collate" COLLATE NOCASE, z COLLATE NOCASE)}, "(# COLLATE NOCASE, z COLLATE NOCASE)"},
        {"nocase", "(nocase COLLATE nocase, z COLLATE nocase)", "(# COLLATE nocase, z COLLATE nocase)"},
        {"like", "(like LIKE 'like', z NOT LIKE like)", "(# LIKE 'like', z NOT LIKE #)"},
        {"glob", "(glob GLOB glob)", "(# GLOB #)"},
        {"end", "(CASE end WHEN 1 THEN end ELSE z END)", "(CASE # WHEN 1 THEN # ELSE z END)"},
        {"case", %{(CASE "case" WHEN 1 THEN 2 END)}, "(CASE # WHEN 1 THEN 2 END)"},
        {"lower", "(lower(lower), z) WHERE lower /* lower */ <> 'lower'", "(lower(#), z) WHERE # /* lower */ <> 'lower'"},
        {"text", "(CAST(text AS text)) WHERE t.text > 0", "(CAST(# AS text)) WHERE t.# > 0"},
        {"as", %{(CAST("as" AS integer), "as")}, "(CAST(# AS integer), #)"},
        {"between", %{("between") WHERE "between" BETWEEN 1 AND "between"}, "(#) WHERE # BETWEEN 1 AND #"},
        {"in", %{("in") WHERE "in" IN (1, 2) AND z ISNULL}, "(#) WHERE # IN (1, 2) AND z ISNULL"},
        {"null", "(kind) WHERE kind IS NOT NULL AND kind NOT IN (1, NULL)", "(kind) WHERE kind IS NOT NULL AND kind NOT IN (1, NULL)"},
        {"true", "(true) WHERE kind IS TRUE AND kind IN (true, 2)", "(#) WHERE kind IS # AND kind IN (#, 2)"},
        {"false", "(kind) WHERE kind IS NOT false AND NOT false", "(kind) WHERE kind IS NOT # AND NOT #"},
        {"current_date", %{(kind) WHERE kind <> "current_date"}, "(kind) WHERE kind <> #"},
        {"and", %{("and") WHERE kind > 0 AND "and" > 1}, "(#) WHERE kind > 0 AND # > 1"},
        {"or", %{("or") WHERE kind > 0 OR "or" > 1}, "(#) WHERE kind > 0 OR # > 1"},
        {"when", %{(CASE WHEN kind THEN "when" END) WHERE kind}, "(CASE WHEN kind THEN # END) WHERE kind"},
      ].each do |column, before, after|
        stored.rename_index_column("CREATE INDEX i ON t#{before}", column, "n").should eq("CREATE INDEX i ON t#{after.gsub('#', "\"n\"")}")
      end
    end
  end

  # Grant's parser stops at a nesting that C's goes past, so a text may be
  # one Grant cannot read.
  describe ".rename_index_column of a text nested as deep as Grant reads" do
    nested = ->(name : String, depth : Int32) { "CREATE INDEX i ON t(b) WHERE #{"(" * depth}#{name} > 0#{")" * depth}" }
    # The condition itself and the 0 count as one level each.
    deepest = Grant::SQLiteEngine::SQL::Limits::MAX_PARSER_NESTING - 2

    it "changes the column inside a few parentheses" do
      stored.rename_index_column(nested.call("a", 3), "a", "n").should eq(nested.call("\"n\"", 3))
    end

    context "at the boundary: the deepest nesting" do
      it "changes the column" do
        stored.rename_index_column(nested.call("a", deepest), "a", "n").should eq(nested.call("\"n\"", deepest))
      end
    end

    context "just past the boundary: one deeper" do
      it "leaves a text without the name as it is, and refuses one with it, quoted or not" do
        text = nested.call("a", deepest + 1)
        stored.rename_index_column(text, "c", "n").should eq(text)
        stored.rename_index_table(text, "t", "u").should eq(text.sub("ON t(", "ON \"u\"("))
        ["A", "\"a\"", "'a'"].each do |name|
          expect_raises(Grant::Schema::InvalidDefinition, "Cannot read the index 'i', which may use 'a': Expression tree is too large") do
            stored.rename_index_column(nested.call(name, deepest + 1), "a", "n")
          end
        end
      end
    end
  end

  # collar: none, SQL text has no bounds
  describe ".rename_index_table" do
    it "changes the table after ON and before a dot" do
      stored.rename_index_table(%(CREATE INDEX t ON t(t, "t".t) WHERE T.b <> 't'), "t", "u").should eq(%(CREATE INDEX t ON "u"(t, "u".t) WHERE "u".b <> 't'))
    end
  end

  # collar: none, SQL text has no bounds
  describe ".index_parts" do
    it "reads the entries without their order, and the condition" do
      parts = stored.index_parts(%{CREATE INDEX i ON t("a,b" DESC, f(a, ')') ASC, desc)where a > 0 -- c})
      parts.terms.map { |term| {term.sql, term.descending} }.should eq([{"\"a,b\"", true}, {"f(a, ')')", false}, {"desc", true}])
      parts.where.should eq("a > 0")
      stored.index_parts("CREATE INDEX i ON t(somewhere)").where.should be_nil
    end
  end

  # collar: none, SQL text has no bounds
  describe ".index_column" do
    it "quotes a name and its collation, and leaves other expressions" do
      {
        "email COLLATE NOCASE"        => "email COLLATE NOCASE",
        "Order collate 'NOCASE'"      => %("Order" COLLATE NOCASE),
        %(("a""b"collate "my coll"))  => %("a""b" COLLATE "my coll"),
        "`odd name`"                  => %("odd name"),
        "lower(email) COLLATE NOCASE" => nil,
        "a || b COLLATE NOCASE"       => nil,
        "(a) COLLATE (b)"             => nil,
        "'email'"                     => nil,
        "5"                           => nil,
        ""                            => nil,
      }.each { |text, sql| stored.index_column(text).should eq(sql) }
    end
  end

  # collar: none, SQL text has no bounds
  describe ".column_collations" do
    it "reads the COLLATE of each column, the last one written, up to the table constraints" do
      stored.column_collations(<<-SQL).should eq({"a" => "NOCASE", "b c" => "my coll", "constraint" => "RTRIM"})
        CREATE TABLE "t(x)" (A TEXT /* COLLATE x */ COLLATE rtrim COLLATE NOCASE, [b c] DEFAULT (1 COLLATE y) COLLATE 'my coll',
          "constraint" COLLATE RTRIM, d TEXT COLLATE Binary, e, UNIQUE (d COLLATE NOCASE), CHECK (a COLLATE NOCASE))
        SQL
    end
  end
end
