require "../../support/schema_fixture"

private alias Use = Grant::Schema::SqliteColumnUse

# What `remove_column` keeps, drops and refuses on SQLite (#475). The examples
# run on the engine the suite runs on.
module SqliteColumnUseFixture
  TABLE = "cu_items"

  def self.statements : Grant::Schema::AdapterStatements
    Grant::Schema::AdapterStatements.new(SchemaFixture.adapter)
  end

  # Makes the table with *constraints* after its columns, and its indexes.
  def self.create(constraints : String = "", indexes : Array(String) = [] of String) : Nil
    statements.drop_table(TABLE, if_exists: true)
    SchemaFixture.exec "CREATE TABLE #{TABLE}(id INTEGER PRIMARY KEY, email TEXT, channel TEXT, note TEXT#{constraints})"
    indexes.each { |sql| SchemaFixture.exec sql }
    SchemaFixture.exec "INSERT INTO #{TABLE}(email, channel, note) VALUES ('a@x', 'sms', 'a@x')"
    SchemaFixture.adapter.reset_schema_caches!
  end

  # The names and SQL the catalog holds for the table.
  def self.catalog : Array({String, String})
    SchemaFixture.adapter.open(&.query_all("SELECT name, sql FROM sqlite_master WHERE tbl_name = '#{TABLE}' AND sql IS NOT NULL ORDER BY name", as: {String, String}))
  end
end

# collar: none, the module's methods answer yes or no
describe Grant::Schema::SqliteColumnUse do
  # collar: none, a yes or no without bounds
  describe ".in_index?" do
    it "finds the column in a key term or the WHERE, however it is written" do
      ["(email)", "(a, EMAIL DESC)", %(("email" COLLATE NOCASE)), "([email])", "(`email`)", "('email')", "(a, 'email' COLLATE NOCASE DESC)", "(lower(email))",
       "(t.email)", "(a) WHERE email IS NOT NULL", "(a) WHERE (CAST(email AS TEXT) <> '')"].each do |rest|
        {rest, Use.in_index?("CREATE INDEX email ON t#{rest}", "email")}.should eq({rest, true})
      end
    end

    it "passes over a text, a comment and another thing's name" do
      ["(a) WHERE a <> 'email'", "(a || 'email')", "(a /* email */)", "(a) -- email", "(a COLLATE email)", "(email(a))", "(email_address)", "(CAST(a AS email))", "(lower('email'))"].each do |rest|
        {rest, Use.in_index?("CREATE INDEX email ON email#{rest}", "email")}.should eq({rest, false})
      end
      Use.in_index?("CREATE INDEX i ON t(a LIKE 'x')", "like").should be_false
      Use.in_index?(%(CREATE INDEX i ON t("like")), "like").should be_true
    end
  end

  # collar: none, a yes or no without bounds
  describe ".in_index_key?" do
    it "leaves out the WHERE" do
      Use.in_index_key?("CREATE INDEX i ON t(a, email) WHERE a > 0", "email").should be_true
      Use.in_index_key?("CREATE INDEX i ON t(a) WHERE email > 0", "email").should be_false
    end
  end

  # collar: none, a yes or no without bounds
  describe ".in_constraint?" do
    it "reads each kind of table constraint" do
      {
        "CHECK (email <> '')"                                     => true,
        "CONSTRAINT email CHECK (channel IN ('email', 'sms'))"    => false,
        "CONSTRAINT c CHECK (channel <> 'x' OR email IS NULL)"    => true,
        "UNIQUE ('email', channel)"                               => true,
        "UNIQUE (channel COLLATE NOCASE, email COLLATE NOCASE)"   => true,
        "UNIQUE (channel /* email */ DESC)"                       => false,
        "CHECK (t.channel <> 'x' AND NOT channel IS NULL)"        => false,
        "PRIMARY KEY (author, email DESC)"                        => true,
        "UNIQUE (channel) ON CONFLICT REPLACE"                    => false,
        "FOREIGN KEY (email) REFERENCES people(address)"          => true,
        "FOREIGN KEY (author) REFERENCES people(email)"           => false,
        "FOREIGN KEY (author) REFERENCES T(email)"                => true,
        "FOREIGN KEY (author) REFERENCES email ON DELETE CASCADE" => false,
      }.each { |text, used| {text, Use.in_constraint?(text, "email", "t", ["email", "channel", "author"])}.should eq({text, used}) }
    end
  end

  # collar: none, a yes or no without bounds
  describe ".in_constraint_key?" do
    it "leaves out what the constraint refers to, and finds no key in a CHECK" do
      {
        "UNIQUE (email COLLATE NOCASE)"                 => true,
        "UNIQUE (email ASC)"                            => true,
        "UNIQUE (/* why */ email)"                      => true,
        "UNIQUE (channel -- email\n)"                   => false,
        "FOREIGN KEY (email) REFERENCES people(author)" => true,
        "FOREIGN KEY (author) REFERENCES t(email)"      => false,
        "CHECK (email <> '')"                           => false,
      }.each { |text, used| {text, Use.in_constraint_key?(text, "email", "t", ["email", "channel", "author"])}.should eq({text, used}) }
    end
  end

  # A word of SQL is no column of that name.
  it "tells a column from the word of SQL it is named like" do
    %w[desc asc not is null and case when then else between end like].each do |word|
      names = [word, "a", "b"]
      Use.in_index?("CREATE INDEX i ON t(a ASC, b DESC) WHERE a IS NOT NULL AND b BETWEEN 1 AND 2 AND b LIKE 'x' AND CASE WHEN a THEN 1 ELSE 2 END", word).should be_false
      Use.in_constraint?("CHECK (a IS NOT NULL AND b BETWEEN 1 AND 2 AND b LIKE 'x' AND CASE WHEN a THEN 1 ELSE 2 END)", word, "t", names).should be_false
      Use.in_index?("CREATE INDEX i ON t(a DESC, \"#{word}\")", word).should be_true
      Use.in_constraint?("CHECK (\"#{word}\" IS NOT NULL)", word, "t", names).should be_true
    end
    Use.in_constraint?("CHECK (t.a > 0)", "t", "t", ["a", "t"]).should be_false
    Use.in_constraint?("CHECK (t.t > 0)", "t", "t", ["a", "t"]).should be_true
  end

  # collar: none, SQL text has no bounds
  describe ".without_table_name" do
    it "takes the table's name from before a column, in a CHECK alone" do
      {
        "CHECK (t.a > 0 AND T.t < \"t\".\"b c\" AND main.t.a <> 't.a')" => "CHECK (\"a\" > 0 AND \"t\" < \"b c\" AND \"a\" <> 't.a')",
        "CONSTRAINT t CHECK (t(t.a) /* t.a */ > `t` . [a]) -- t.a"      => "CONSTRAINT t CHECK (t(\"a\") /* t.a */ > \"a\") -- t.a",
        "CHECK (u.a > 0 AND t > 0)"                                     => "CHECK (u.a > 0 AND t > 0)",
        "CHECK (é.a > 't.é' OR t.\"é\" > t.a)"                          => "CHECK (é.a > 't.é' OR \"é\" > \"a\")",
        "CHECK (t.current_date > t.'a' OR t.rowid > t.true)"            => "CHECK (\"current_date\" > \"a\" OR rowid > \"true\")",
        "UNIQUE (t)"                                                    => "UNIQUE (t)",
        "CHECK (t.a >"                                                  => "CHECK (t.a >",
      }.each { |text, after| Use.without_table_name(text, "t", ["a", "t", "b c", "é", "current_date", "true"]).should eq(after) }
      Use.without_table_name("a INT DEFAULT 't.a' CHECK (t.a > 0) REFERENCES t(a)", "t", ["a"], column: true).should eq("a INT DEFAULT 't.a' CHECK (\"a\" > 0) REFERENCES t(a)")
      Use.without_table_name("g AS (t.a + 1)", "t", ["a", "g"], column: true).should eq("g AS (\"a\" + 1)")
      # With or without a column of that name.
      [["a"], ["a", "rowid"]].each do |names|
        Use.without_table_name(%(CHECK (t.rowid > t."rowid" AND t.a > 1)), "t", names).should eq(%(CHECK (rowid > "rowid" AND "a" > 1)))
      end
      # Alone, "nope" would be a text.
      Use.without_table_name("CHECK (t.\"nope\" > 1 AND t.a > 1)", "t", ["a"]).should eq("CHECK (t.\"nope\" > 1 AND \"a\" > 1)")
    end
  end

  # Grant's parser stops at a nesting that C's goes past.
  describe ".in_constraint? of a text nested as deep as Grant reads" do
    nested = ->(name : String, depth : Int32) { "CHECK (#{"(" * depth}#{name} > 0#{")" * depth})" }
    # The condition itself and the 0 count as one level each.
    deepest = Grant::SQLiteEngine::SQL::Limits::MAX_PARSER_NESTING - 2

    it "finds the column inside a few parentheses" do
      Use.in_constraint?(nested.call("email", 3), "email", "t", ["email", "a"]).should be_true
    end

    context "at the boundary: the deepest nesting" do
      it "finds the column" do
        Use.in_constraint?(nested.call("email", deepest), "email", "t", ["email", "a"]).should be_true
        Use.in_constraint?(nested.call("a", deepest), "email", "t", ["email", "a"]).should be_false
      end
    end

    context "just past the boundary: one deeper" do
      it "takes a text without the name for no use, and refuses one with it" do
        Use.in_constraint?(nested.call("a", deepest + 1), "email", "t", ["email", "a"]).should be_false
        expect_raises(Grant::Schema::InvalidDefinition, "Cannot read the table 't' at") do
          Use.in_constraint?(nested.call("a <> 'EMAIL' AND a", deepest + 1), "email", "t", ["email", "a"])
        end
      end
    end
  end

  # collar: none, a yes or no without bounds
  describe ".in_column?" do
    it "reads the CHECK, the generated value and a reference to the table itself" do
      {
        "note TEXT CHECK (note <> email)"              => true,
        "note TEXT GENERATED ALWAYS AS (email || 'x')" => true,
        "note TEXT REFERENCES t(email)"                => true,
        "note TEXT CHECK (note <> 'email')"            => false,
        "note TEXT DEFAULT 'email'"                    => false,
        "note TEXT REFERENCES people(email)"           => false,
        "note email(10)"                               => false,
      }.each { |text, used| {text, Use.in_column?(text, "email", "t")}.should eq({text, used}) }
    end
  end

  # collar: none, it reads one name
  describe ".index_name" do
    it "is the name without quotes" do
      Use.index_name(%(CREATE UNIQUE INDEX "a ""b""" ON t(x))).should eq(%(a "b"))
    end
  end
end

# collar: none, the class edits SQL text, which has no bounds
describe Grant::Schema::TableRebuild do
  # collar: none, a name has no bounds
  describe "#remove_index" do
    it "leaves out the index of that name, and says whether there was one" do
      rebuild = Grant::Schema::TableRebuild.new("t", "CREATE TABLE t(a, b)", [%(CREATE INDEX "One" ON t(a)), "CREATE INDEX two ON t(b)"])
      rebuild.remove_index("one").should be_true
      rebuild.remove_index("one").should be_false
      rebuild.statements.select(&.starts_with?("CREATE INDEX")).should eq(["CREATE INDEX two ON t(b)"])
    end

    it "keeps the table's own index when the name says another schema" do
      rebuild = Grant::Schema::TableRebuild.new("t", "CREATE TABLE t(a, b)", ["CREATE INDEX i ON t(b)", "CREATE INDEX \"a.i\" ON t(b)"])
      rebuild.remove_index("aux.i").should be_false
      rebuild.remove_index("a.i").should be_false
      rebuild.statements.count(&.starts_with?("CREATE INDEX")).should eq(2)
      rebuild.remove_index("MAIN.i").should be_true
      attached = Grant::Schema::TableRebuild.new("aux.t", "CREATE TABLE t(a, b)", ["CREATE INDEX i ON t(b)"])
      attached.remove_index("main.i").should be_false
      attached.remove_index("AUX.i").should be_true
      temporary = Grant::Schema::TableRebuild.new("temp.t", "CREATE TABLE t(a, b)", ["CREATE INDEX i ON t(b)"])
      temporary.remove_index("main.i").should be_false
      temporary.remove_index("temp.i").should be_true
    end
  end

  # collar: none, a list of statements has no bounds
  describe "#statements" do
    it "rebuilds the table and then runs what comes after, in one transaction" do
      rebuild = Grant::Schema::TableRebuild.new("t", "CREATE TABLE t(a, b CHECK (t.b > 0))", ["CREATE INDEX two ON t(b)"])
      rebuild.remove_column("a")
      statements = rebuild.statements(after: ["DROP INDEX other"])
      statements.first(2).should eq(["PRAGMA foreign_keys = OFF", "BEGIN"])
      statements[2].should eq(%(CREATE TABLE "__grant_rebuild_t" (\n  b CHECK ("b" > 0)\n)))
      statements.last(4).should eq(["CREATE INDEX two ON t(b)", "DROP INDEX other", "COMMIT", "PRAGMA foreign_keys = ON"])
      rebuild.statements.should_not contain("DROP INDEX other")
    end
  end
end

{% if env("CURRENT_ADAPTER") == "sqlite" || !env("CURRENT_ADAPTER") %}
  describe "remove_column on SQLite" do
    fixture = SqliteColumnUseFixture
    after_all { fixture.statements.drop_table(SqliteColumnUseFixture::TABLE, if_exists: true) }

    it "keeps a CHECK and the indexes that hold the name only as text or in a comment" do
      fixture.create(", CONSTRAINT ck CHECK(channel IN ('email', 'sms')), UNIQUE (note /* email */)", [
        "CREATE INDEX cu_part ON cu_items(channel) WHERE channel <> 'email'",
        "CREATE INDEX cu_text ON cu_items(channel || 'email')",
        "CREATE INDEX cu_note ON cu_items(note) -- email",
      ])
      fixture.statements.remove_column(:cu_items, :email)
      SchemaFixture.adapter.schema.columns("cu_items").map(&.name).should eq(["id", "channel", "note"])
      names = fixture.catalog.to_h
      names.keys.should eq(["cu_items", "cu_note", "cu_part", "cu_text"])
      names["cu_items"].should contain("CONSTRAINT ck CHECK(channel IN ('email', 'sms'))")
      names["cu_part"].should end_with("ON cu_items(channel) WHERE channel <> 'email'")
      expect_raises(Grant::StatementInvalid, "CHECK constraint failed: ck") { SchemaFixture.exec "INSERT INTO cu_items(channel) VALUES ('junk')" }
      expect_raises(Exception, "UNIQUE") { SchemaFixture.exec "INSERT INTO cu_items(note) VALUES ('a@x')" }
    end

    it "refuses while a CHECK, another column or an index over several columns uses the column, and changes nothing" do
      {
        {", CONSTRAINT ck CHECK(email <> '')", [] of String}                              => "CONSTRAINT ck CHECK(email <> '')",
        {", more TEXT CHECK(more <> \"email\")", [] of String}                            => "column 'more'",
        {", UNIQUE (channel, email)", [] of String}                                       => "UNIQUE (channel, email)",
        {", UNIQUE (email), FOREIGN KEY (note) REFERENCES cu_items(email)", [] of String} => "FOREIGN KEY (note)",
        {"", ["CREATE UNIQUE INDEX cu_two ON cu_items(channel, email)"]}                  => "index 'cu_two'",
        {"", ["CREATE INDEX cu_where ON cu_items(channel) WHERE email IS NOT NULL"]}      => "index 'cu_where'",
      }.each do |(constraints, indexes), named|
        fixture.create(constraints, indexes)
        before = fixture.catalog
        expect_raises(Grant::Schema::InvalidDefinition, named) { fixture.statements.remove_column(:cu_items, :email) }
        fixture.catalog.should eq(before)
      end
    end

    it "drops what serves the removed columns alone, and removes a column once nothing uses it" do
      fixture.create(", UNIQUE (email), FOREIGN KEY (email) REFERENCES cu_items(note)", ["CREATE UNIQUE INDEX cu_uniq ON cu_items(note)", "CREATE INDEX cu_mail ON cu_items(lower(email)) WHERE email <> '' AND note <> ''", "CREATE INDEX cu_two ON cu_items(channel, email)"])
      fixture.statements.remove_columns(:cu_items, :email, :channel)
      fixture.catalog.map(&.first).should eq(["cu_items", "cu_uniq"])
      fixture.catalog.first[1].should_not match(/UNIQUE|FOREIGN/)

      # A UNIQUE or an index on the column alone, however it is written.
      ["UNIQUE (email COLLATE NOCASE)", "UNIQUE (email ASC)", "UNIQUE (/* the address */ email)", "UNIQUE ('email')"].each do |unique|
        fixture.create(", #{unique}", ["CREATE INDEX cu_mail ON cu_items(email COLLATE NOCASE DESC)", "CREATE INDEX cu_note ON cu_items(note DESC)"])
        fixture.statements.remove_column(:cu_items, :email)
        fixture.catalog.map(&.first).should eq(["cu_items", "cu_note"])
        fixture.catalog.first[1].should_not contain("UNIQUE")
      end

      fixture.create("", ["CREATE INDEX cu_two ON cu_items(channel, email)"])
      fixture.statements.remove_index(:cu_items, name: "cu_two")
      fixture.statements.remove_column(:cu_items, :email)
      SchemaFixture.adapter.schema.columns("cu_items").map(&.name).should eq(["id", "channel", "note"])
    end

    it "keeps what a CHECK means for a column named like each word of SQL, with the table's name before it" do
      words = Grant::SQLiteEngine::SQL::Keywords::TABLE.keys.map(&.downcase) + ["rowid", "oid", "_rowid_", "plain"]
      forms = words + ["'n'", "\"n\"", "[n]", "`n`", "'current_date'", "\"null\"", "[current_time]", "`true`"]
      compared = 0_u32
      forms.each do |form|
        name = Grant::SQLiteEngine::CreateStatement.unquote(form)
        fixture.statements.drop_table(:cu_items, if_exists: true)
        begin
          SchemaFixture.exec %(CREATE TABLE cu_items(id INTEGER PRIMARY KEY, note TEXT, "#{name}" INT, CHECK (cu_items.#{form} > 5)))
        rescue Grant::StatementInvalid
          # SQLite takes the word here only in quotes.
          next
        end
        SchemaFixture.adapter.reset_schema_caches!
        refused = -> do
          [1, 5, 6, 9_000].map do |value|
            SchemaFixture.exec %(INSERT INTO cu_items("#{name}") VALUES (#{value}))
            false
          rescue Grant::StatementInvalid
            true
          end
        end
        before = refused.call
        fixture.statements.remove_column(:cu_items, :note)
        {form, refused.call}.should eq({form, before})
        {form, before}.should eq({form, [true, true, false, false]})
        compared += 1
      end
      compared.should be > 60_u32
    end

    # Grant's engine takes é and É for one name (#496).
    if GRANT_SQLITE_ENGINE == :grant
      pending "keeps the values of the columns é and É, which are two to SQLite"
    else
      it "keeps the values of the columns é and É, which are two to SQLite" do
        fixture.create(%(, "é" TEXT, "É" TEXT, UNIQUE (note)))
        SchemaFixture.exec %(UPDATE cu_items SET "é" = 'small', "É" = 'large')
        fixture.statements.remove_column(:cu_items, :note)
        SchemaFixture.adapter.open(&.query_one(%(SELECT "é", "É" FROM cu_items), as: {String?, String?})).should eq({"small", "large"})
        SchemaFixture.exec %(CREATE INDEX cu_small ON cu_items("é", channel))
        SchemaFixture.exec %(CREATE INDEX cu_large ON cu_items("É"))
        SchemaFixture.adapter.reset_schema_caches!
        fixture.statements.remove_column(:cu_items, "É")
        fixture.catalog.map(&.first).should eq(["cu_items", "cu_small"])
        SchemaFixture.adapter.open(&.query_one(%(SELECT "é" FROM cu_items), as: String?)).should eq("small")
      end
    end

    it "removes an index and a column it covers in one change_table, and still reports an index that is not there" do
      {true, false}.each do |if_exists|
        fixture.create("", ["CREATE INDEX cu_two ON cu_items(channel, email)", "CREATE INDEX index_cu_items_on_note_and_email ON cu_items(note, email)", "CREATE INDEX cu_mail ON cu_items(email)"])
        fixture.statements.change_table(:cu_items) do |t|
          t.remove_index(name: "CU_two", if_exists: if_exists)
          t.remove_index([:note, :email])
          t.remove_index(name: "cu_mail")
          t.remove(:email)
          t.index(:channel, name: "cu_two")
        end
        fixture.catalog.map(&.first).should eq(["cu_items", "cu_two"])
        fixture.catalog.last[1].should_not contain("email")
      end
    end

    it "changes nothing when an index the same change_table removes is not there" do
      fixture.create("", ["CREATE INDEX cu_note ON cu_items(channel)"])
      before = fixture.catalog
      expect_raises(Grant::StatementInvalid, "no such index: cu_gone") do
        fixture.statements.change_table(:cu_items) do |t|
          t.remove_index(name: "cu_gone")
          t.remove(:note)
        end
      end
      fixture.catalog.should eq(before)
      SchemaFixture.adapter.open(&.scalar("SELECT note FROM cu_items")).should eq("a@x")
    end

    it "removes a column from a table whose CHECK names the table, and keeps the CHECK" do
      fixture.create(", cu_items INT DEFAULT 1 CHECK(cu_items.cu_items > 0), CONSTRAINT ck CHECK(\"cu_items\".\"channel\" <> 'cu_items.x')")
      fixture.statements.remove_column(:cu_items, :email)
      fixture.catalog.first[1].should contain("CONSTRAINT ck CHECK(\"channel\" <> 'cu_items.x')")
      expect_raises(Grant::StatementInvalid, "CHECK constraint failed: ck") { SchemaFixture.exec "INSERT INTO cu_items(channel) VALUES ('cu_items.x')" }
      expect_raises(Grant::StatementInvalid, "CHECK constraint failed") { SchemaFixture.exec "INSERT INTO cu_items(cu_items) VALUES (0)" }
      SchemaFixture.exec "INSERT INTO cu_items(channel) VALUES ('sms')"
    end
  end
{% end %}
