require "spec"
require "../../../../src/grant/sqlite_engine"

private alias RenameEngine = Grant::SQLiteEngine

private def with_rename_table(& : RenameEngine::Query::Session ->) : Nil
  pager = RenameEngine::Pager.open_read_write(RenameEngine::MemoryFileSystem.new, ":memory:")
  session = RenameEngine::Query::Session.new(RenameEngine::Database.new(pager))
  begin
    session.prepare("CREATE TABLE items(email TEXT PRIMARY KEY, kind TEXT)").step
    yield session
  ensure
    session.database.close
  end
end

private def rename_value(session : RenameEngine::Query::Session, sql : String) : RenameEngine::Value
  query = session.prepare(sql)
  query.step.should be_true
  value = query.row.first
  query.step.should be_false
  value
end

# Expects the rename of items.email to *target* to fail with *message* and to
# leave every stored statement as it was.
private def expect_refused_rename(session : RenameEngine::Query::Session, type : T.class, message : String, target : String = "mail") : Nil forall T
  stored = "SELECT group_concat(sql, ';') FROM sqlite_schema"
  before = rename_value(session, stored)
  expect_raises(type, message) { session.prepare("ALTER TABLE items RENAME COLUMN email TO #{target}").step }
  session.column_rename.should be_nil
  rename_value(session, stored).should eq(before)
  rename_value(session, "SELECT count(email) FROM items").should be_a(Int64)
end

describe Grant::SQLiteEngine::Query::ColumnRename do
  describe "#rewrite" do
    # ON CONFLICT names the target's columns in four places: the target, its
    # WHERE, both sides of DO UPDATE SET, and the WHERE after it. `{c}` is the
    # renamed column.
    {
      "the conflict target"          => {"('a', 'n')", "ON CONFLICT({c}) DO NOTHING"},
      "the target's WHERE"           => {"('c', 'k')", "ON CONFLICT(kind) WHERE {c} <> 'z' DO NOTHING"},
      "both sides of DO UPDATE SET"  => {"('a', 'n')", "ON CONFLICT DO UPDATE SET {c} = {c} || excluded.{c} || items.{c}"},
      "the WHERE of DO UPDATE"       => {"('c', 'k')", "ON CONFLICT DO UPDATE SET kind = 'b' WHERE items.{c} <> 'z' AND excluded.{c} > {c}"},
      "every clause"                 => {"('a', 'n')", "ON CONFLICT(kind) WHERE {c} <> 'z' DO NOTHING ON CONFLICT({c}) DO UPDATE SET {c} = excluded.{c} || 'y' WHERE items.{c} <> 'z'"},
      "a name in double quotes"      => {"('a', 'n')", %(ON CONFLICT("{c}") DO UPDATE SET "{c}" = excluded."{c}" || 'y' WHERE "items"."{c}" <> 'email')},
      "NEW beside the target's name" => {"('a', 'n')", "ON CONFLICT({c}) DO UPDATE SET {c} = NEW.email || {c} WHERE excluded.{c} <> NEW.v"},
    }.each do |place, (row, clause)|
      it "renames #{place} of an upsert in a trigger, which then writes as before" do
        with_rename_table do |session|
          session.prepare("CREATE TABLE log(email TEXT, v TEXT)").step
          session.prepare("CREATE UNIQUE INDEX kinds ON items(kind) WHERE email <> 'z'").step
          session.prepare("CREATE TRIGGER copies AFTER INSERT ON log BEGIN INSERT INTO items(email, kind) VALUES (NEW.email, NEW.v) #{clause.gsub("{c}", "email")}; END").step
          session.prepare("INSERT INTO items VALUES ('a', 'k')").step
          session.prepare("SAVEPOINT before").step
          session.prepare("INSERT INTO log VALUES #{row}").step
          written = rename_value(session, "SELECT group_concat(email || '=' || kind) FROM items")
          session.prepare("ROLLBACK TO before").step
          session.prepare("ALTER TABLE items RENAME COLUMN email TO mail").step
          rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='copies'")
            .should eq("CREATE TRIGGER copies AFTER INSERT ON log BEGIN INSERT INTO items(mail, kind) VALUES (NEW.email, NEW.v) #{clause.gsub("{c}", "mail")}; END")
          session.prepare("INSERT INTO log VALUES #{row}").step
          rename_value(session, "SELECT group_concat(mail || '=' || kind) FROM items").should eq(written)
        end
      end
    end

    it "writes a keyword plain where the ALTER and the statement do, and quotes it where one has quotes" do
      with_rename_table do |session|
        session.prepare("CREATE VIEW v AS SELECT email, [email] FROM items").step
        session.prepare("ALTER TABLE items RENAME COLUMN email TO key").step
        rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='v'").should eq(%(CREATE VIEW v AS SELECT key, "key" FROM items))
      end
    end

    it "names the statement whose name it does not resolve, and keeps the catalog" do
      with_rename_table do |session|
        session.prepare("CREATE VIEW v AS WITH unread AS (SELECT email FROM items) SELECT 1 AS one").step
        expect_refused_rename(session, RenameEngine::UnsupportedSQL, "RENAME COLUMN email, named at byte 40 where Grant's engine does not resolve it, in view v")
      end
    end

    context "at the boundary of a table's columns" do
      it "renames the only column, and the last one of the most a table can have" do
        with_rename_table do |session|
          session.prepare("CREATE TABLE narrow(email)").step
          session.prepare("ALTER TABLE narrow RENAME COLUMN email TO mail").step
          rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='narrow'").should eq("CREATE TABLE narrow(mail)")
          others = Array.new(RenameEngine::Limits::MAX_COLUMNS - 1) { |number| "c#{number}" }.join(", ")
          session.prepare("CREATE TABLE wide(#{others}, email)").step
          session.prepare("CREATE VIEW v AS SELECT email FROM wide").step
          session.prepare("ALTER TABLE wide RENAME COLUMN email TO mail").step
          rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='wide'").should eq("CREATE TABLE wide(#{others}, mail)")
          rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='v'").should eq("CREATE VIEW v AS SELECT mail FROM wide")
        end
      end
    end

    context "just past the boundary of a table's columns" do
      it "has no table to rename, since CREATE TABLE refuses it" do
        with_rename_table do |session|
          names = Array.new(RenameEngine::Limits::MAX_COLUMNS + 1) { |number| "c#{number}" }.join(", ")
          expect_raises(RenameEngine::SQLError, "too many columns on wide") { session.prepare("CREATE TABLE wide(#{names})").step }
        end
      end
    end

    it "follows an ORDER BY name to a result column past the 65,536th" do
      with_rename_table do |session|
        # Each number once: a view's equal names are told apart by counting up.
        results = String.build { |text| (UInt16::MAX.to_u32 + 1).times { |number| text << number << ", " } }
        session.prepare("CREATE VIEW v AS SELECT #{results}email AS e FROM items ORDER BY e").step
        session.prepare("ALTER TABLE items RENAME COLUMN email TO mail").step
        rename_value(session, "SELECT sql = 'CREATE VIEW v AS SELECT #{results}mail AS e FROM items ORDER BY e' FROM sqlite_schema WHERE name='v'").should eq(1_i64)
      end
    end

    # Each answer is that of C SQLite 3.55.0.
    {
      "a column the table does not have" => {"gone TO mail", %(no such column: "gone")},
      "an empty old name"                => {"\"\" TO mail", %(no such column: """")},
      "a new name another column has"    => {"email TO kind", "error in table items after rename: duplicate column name: kind"},
      "a missing new name"               => {"email TO", "incomplete input"},
    }.each do |input, (names, message)|
      it "refuses #{input} and keeps the table" do
        with_rename_table do |session|
          expect_raises(RenameEngine::SQLError, message) { session.prepare("ALTER TABLE items RENAME COLUMN #{names}").step }
          rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='items'").should eq("CREATE TABLE items(email TEXT PRIMARY KEY, kind TEXT)")
        end
      end
    end

    it "takes the name the column has, the same name in another case, and an empty name" do
      with_rename_table do |session|
        {"email" => "email", "EMAIL" => "EMAIL", %("") => %(""), "mail" => %("mail")}.each do |target, written|
          column = rename_value(session, "SELECT name FROM pragma_table_info('items') WHERE cid = 0")
          session.prepare(%(ALTER TABLE items RENAME COLUMN "#{column}" TO #{target})).step
          rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='items'").should eq("CREATE TABLE items(#{written} TEXT PRIMARY KEY, kind TEXT)")
        end
      end
    end

    it "renames references across tables while preserving the child column" do
      with_rename_table do |session|
        session.prepare("CREATE TABLE child(email REFERENCES items(email))").step
        session.prepare("ALTER TABLE items RENAME COLUMN email TO mail").step
        rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='child'").should eq("CREATE TABLE child(email REFERENCES items(mail))")
      end
    end

    context "at the boundary of one referenced column" do
      it "preserves text through a second rename" do
        with_rename_table do |session|
          session.prepare(%(CREATE VIEW v AS SELECT email || "mail" AS label FROM items)).step
          session.prepare("INSERT INTO items VALUES ('x', 'y')").step
          rename_value(session, "SELECT label FROM v").should eq("xmail")
          session.prepare("ALTER TABLE items RENAME COLUMN email TO mail").step
          rename_value(session, "SELECT label FROM v").should eq("xmail")
          session.column_rename.should be_nil
          session.prepare("ALTER TABLE items RENAME COLUMN mail TO next_name").step
          rename_value(session, "SELECT label FROM v").should eq("xmail")
          session.column_rename.should be_nil
        end
      end
    end

    context "just past the boundary with a missing trigger destination" do
      it "restores the binding collector and keeps the old catalog on error" do
        with_rename_table do |session|
          session.prepare("CREATE TRIGGER broken AFTER INSERT ON items BEGIN INSERT INTO gone VALUES (NEW.email); END").step
          expect_raises(RenameEngine::SQLError, "error in trigger broken: no such table: main.gone") do
            session.prepare("ALTER TABLE items RENAME COLUMN email TO mail").step
          end
          session.column_rename.should be_nil
          rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='items'").should eq("CREATE TABLE items(email TEXT PRIMARY KEY, kind TEXT)")
          session.prepare("DROP TRIGGER broken").step
          session.prepare("ALTER TABLE items RENAME COLUMN email TO mail").step
          rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='items'").should eq("CREATE TABLE items(mail TEXT PRIMARY KEY, kind TEXT)")
        end
      end
    end
  end

  # collar: none, a name is found, lost, or found with another meaning
  describe "#verify" do
    it "refuses the rename when a view over a view loses the name" do
      with_rename_table do |session|
        session.prepare("CREATE VIEW inner_v AS SELECT email FROM items").step
        session.prepare("CREATE VIEW outer_v AS SELECT email FROM inner_v").step
        expect_refused_rename(session, RenameEngine::SQLError, "error in view outer_v after rename: no such column: email")
      end
    end

    it "refuses the rename when a NATURAL join gains the column" do
      with_rename_table do |session|
        session.prepare("CREATE TABLE other(mail TEXT, kind TEXT)").step
        session.prepare("CREATE VIEW v AS SELECT count(*) AS n FROM items NATURAL JOIN other").step
        expect_refused_rename(session, RenameEngine::UnsupportedSQL, "RENAME COLUMN email TO mail, which changes what a name means in view v")
      end
    end

    it "keeps the earlier writes of a transaction in which it refuses" do
      with_rename_table do |session|
        session.prepare("CREATE VIEW inner_v AS SELECT email FROM items").step
        session.prepare("CREATE VIEW outer_v AS SELECT email FROM inner_v").step
        session.prepare("BEGIN").step
        session.prepare("INSERT INTO items VALUES ('a', 'k')").step
        expect_refused_rename(session, RenameEngine::SQLError, "error in view outer_v after rename: no such column: email")
        session.prepare("COMMIT").step
        rename_value(session, "SELECT email FROM outer_v").should eq("a")
      end
    end
  end

  # collar: none, a name is the alias or a column
  describe "#aliased" do
    it "keeps an ORDER BY name that is the alias of another column" do
      with_rename_table do |session|
        session.prepare("CREATE VIEW v AS SELECT kind AS email FROM items WHERE email > '' ORDER BY email").step
        session.prepare("ALTER TABLE items RENAME COLUMN email TO mail").step
        rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='v'").should eq("CREATE VIEW v AS SELECT kind AS email FROM items WHERE mail > '' ORDER BY email")
      end
    end
  end

  # collar: none, the name is TRUE or FALSE
  describe "#constant" do
    it "refuses a new name that would turn TRUE into the column" do
      with_rename_table do |session|
        session.prepare("CREATE VIEW v AS SELECT kind FROM items WHERE true").step
        expect_refused_rename(session, RenameEngine::UnsupportedSQL, "RENAME COLUMN email TO true, which changes what a name means in view v", target: %("true"))
      end
    end
  end

  # collar: none, a join names its columns after USING or not at all
  describe "#joined" do
    it "refuses to rename the column that a join compares" do
      with_rename_table do |session|
        session.prepare("CREATE TABLE other(email TEXT)").step
        session.prepare("CREATE VIEW v AS SELECT kind FROM items JOIN other USING(email)").step
        expect_refused_rename(session, RenameEngine::SQLError, "cannot rename email because it appears in a USING clause of VIEW v")
      end
    end
  end

  # collar: none, a join is read or it is not
  describe "#reads_join" do
    it "refuses a NATURAL join that the resolver never read" do
      with_rename_table do |session|
        session.prepare("CREATE TABLE other(email TEXT)").step
        session.prepare("CREATE VIEW v AS WITH unread AS (SELECT kind FROM items NATURAL JOIN other) SELECT 1 AS one").step
        expect_refused_rename(session, RenameEngine::UnsupportedSQL, "RENAME COLUMN email, with a NATURAL join that Grant's engine does not resolve, in view v")
      end
    end
  end

  # collar: none, a term repeats a result expression or it does not
  describe "#repeated" do
    it "renames a compound's ORDER BY expression as the result it repeats" do
      with_rename_table do |session|
        session.prepare("CREATE VIEW v AS SELECT lower(email) FROM items UNION ALL SELECT 'z' ORDER BY lower(email)").step
        session.prepare("ALTER TABLE items RENAME COLUMN email TO mail").step
        rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='v'").should eq("CREATE VIEW v AS SELECT lower(mail) FROM items UNION ALL SELECT 'z' ORDER BY lower(mail)")
      end
    end
  end

  # collar: none, `#number_of_reports` gives the only numbers it takes
  describe "#forget_after" do
    it "follows an ORDER BY name to the SELECT that returns it, past one that only has it" do
      with_rename_table do |session|
        session.prepare("CREATE TABLE other(email TEXT, v TEXT)").step
        session.prepare("CREATE VIEW v AS SELECT v FROM other UNION ALL SELECT email FROM items ORDER BY email").step
        session.prepare("ALTER TABLE items RENAME COLUMN email TO mail").step
        rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='v'").should eq("CREATE VIEW v AS SELECT v FROM other UNION ALL SELECT mail FROM items ORDER BY mail")
      end
    end
  end

  # collar: none, the resolver supplies a name in this statement or a nested one
  describe "#literal" do
    it "quotes the text in its own view and leaves an outer alias alone" do
      with_rename_table do |session|
        session.prepare(%(CREATE VIEW inner_v AS SELECT "mail" AS label FROM items)).step
        session.prepare(%(CREATE VIEW outer_v AS SELECT "label" AS "mail" FROM inner_v)).step
        session.prepare("ALTER TABLE items RENAME COLUMN email TO mail").step
        rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='inner_v'").should eq("CREATE VIEW inner_v AS SELECT 'mail' AS label FROM items")
        rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='outer_v'").should eq(%(CREATE VIEW outer_v AS SELECT "label" AS "mail" FROM inner_v))
      end
    end
  end

  # collar: none, binding is determined by the table and alias
  describe "#bound" do
    it "keeps the other side of a join bound to its own email" do
      with_rename_table do |session|
        session.prepare("CREATE TABLE other(email TEXT)").step
        session.prepare("CREATE VIEW v AS SELECT a.email, b.email FROM items a JOIN other b ON a.email=b.email").step
        session.prepare("ALTER TABLE items RENAME COLUMN email TO mail").step
        rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='v'").should eq("CREATE VIEW v AS SELECT a.mail, b.email FROM items a JOIN other b ON a.mail=b.email")
      end
    end
  end

  # collar: none, a trigger belongs to the renamed table or another table
  describe "#trigger_column" do
    it "distinguishes the trigger row from its destination and follows the column through OLD" do
      with_rename_table do |session|
        session.prepare("CREATE TABLE log(email TEXT)").step
        session.prepare("CREATE TRIGGER save_old AFTER UPDATE OF email ON items BEGIN INSERT INTO log(email) VALUES(OLD.email); END").step
        session.prepare("INSERT INTO items VALUES ('é', 'É')").step
        session.prepare("ALTER TABLE items RENAME COLUMN email TO mail").step
        session.prepare("UPDATE items SET mail='new'").step
        rename_value(session, "SELECT email FROM log").should eq("é")
      end
    end
  end

  it "names the view Grant's engine cannot read when a table is renamed or loses a column, and keeps the catalog" do
    with_rename_table do |session|
      session.prepare("CREATE VIEW v AS SELECT sum(1) OVER () AS n FROM items").step
      {"RENAME TO things", "RENAME COLUMN email TO mail", "DROP COLUMN kind"}.each do |change|
        expect_raises(RenameEngine::UnsupportedSQL, "window function sum() in view v") { session.prepare("ALTER TABLE items #{change}").step }
      end
      rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='items'").should eq("CREATE TABLE items(email TEXT PRIMARY KEY, kind TEXT)")
    end
  end

  it "distinguishes é from É in trigger column lists and foreign key names" do
    with_rename_table do |session|
      session.prepare("CREATE TABLE accents(é TEXT UNIQUE, v TEXT)").step
      session.prepare("CREATE TABLE child(É REFERENCES accents(é))").step
      session.prepare("CREATE TABLE log(v TEXT)").step
      session.prepare("CREATE TRIGGER watch AFTER UPDATE OF É ON accents BEGIN INSERT INTO log VALUES(OLD.é); END").step
      session.prepare("ALTER TABLE accents RENAME COLUMN é TO value").step
      rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='child'").should eq("CREATE TABLE child(É REFERENCES accents(value))")
      rename_value(session, "SELECT sql FROM sqlite_schema WHERE name='watch'").should eq("CREATE TRIGGER watch AFTER UPDATE OF É ON accents BEGIN INSERT INTO log VALUES(OLD.value); END")
      session.prepare("INSERT INTO accents VALUES ('a','b')").step
      session.prepare("UPDATE accents SET value='c'").step
      rename_value(session, "SELECT count(*) FROM log").should eq(0)
    end
  end

  it "uses the accented index and WITH name during a journaled write" do
    with_rename_table do |session|
      session.prepare("CREATE UNIQUE INDEX é ON items(kind)").step
      session.prepare("INSERT INTO items VALUES ('before','one')").step
      session.prepare("ALTER TABLE items RENAME COLUMN email TO mail").step
      session.prepare("WITH É(v) AS (VALUES ('after')) UPDATE items INDEXED BY é SET mail=(SELECT v FROM É) WHERE kind='one'").step
      rename_value(session, "SELECT mail FROM items").should eq("after")
    end
  end
end
