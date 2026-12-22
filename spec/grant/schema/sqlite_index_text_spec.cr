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
      ["(email COLLATE NOCASE)", %("email" COLLATE NOCASE)].each do |form|
        create.call(form)
        text = stored.call
        statements.add_index(SqliteIndexText::TABLE, "email COLLATE NOCASE", name: "ixt_ci", unique: true, if_not_exists: true)
        stored.call.should eq(text)
        # Grant's own engine calls a term in parentheses an expression (#428),
        # so only the load shows what that dump holds.
        SqliteIndexText.snapshot.to_crystal.should contain(%q(t.index ["\"email\" COLLATE NOCASE"], name: "ixt_ci", unique: true)) unless form.starts_with?('(')
        SqliteIndexText.reload
        stored.call.should eq(%(CREATE UNIQUE INDEX "ixt_ci" ON "#{SqliteIndexText::TABLE}" ("email" COLLATE NOCASE)))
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
        "email COLLATE NOCASE"        => %("email" COLLATE NOCASE),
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
