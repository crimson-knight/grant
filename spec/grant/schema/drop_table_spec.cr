require "../../support/m03_fixture"

class DropPostsOutsideTransaction < Grant::Schema::Migration
  migration_version 20261222000501
  disable_ddl_transaction!

  def up : Nil
    drop_table :posts
  end
end

class DropPostsInTransaction < Grant::Schema::Migration
  migration_version 20261222000502

  def up : Nil
    drop_table :posts
  end
end

class CreatePostsOutsideTransaction < Grant::Schema::Migration
  migration_version 20261222000503
  disable_ddl_transaction!

  def change : Nil
    create_table(:posts) { }
  end
end

class RebuildPostsKeepingComments < Grant::Schema::Migration
  migration_version 20261222000506

  def up : Nil
    execute "CREATE TABLE new_posts(id INTEGER PRIMARY KEY, title VARCHAR(50))"
    execute "INSERT INTO new_posts SELECT id, title FROM posts"
    drop_table :posts
    execute "ALTER TABLE new_posts RENAME TO posts"
  end
end

class DropPostsWithActions < Grant::Schema::Migration
  migration_version 20261222000505
  disable_ddl_transaction!

  def up : Nil
    drop_table :posts, allow_foreign_key_actions: true
  end
end

private def with_drop_database(& : Grant::Adapter::Base, DB::Connection, Grant::Schema::AdapterStatements -> T) : T forall T
  M03Fixture.with_second_adapter do |adapter|
    adapter.with_connection do |db|
      db.exec "PRAGMA foreign_keys = ON"
      yield adapter, db, Grant::Schema::AdapterStatements.new(adapter)
    end
  end
end

private def seed_posts(db : DB::Connection, action : String = "CASCADE") : Nil
  db.exec "CREATE TABLE posts(id INTEGER PRIMARY KEY, title TEXT)"
  db.exec "INSERT INTO posts VALUES (7, 'original')"
  db.exec "CREATE TABLE comments(id INTEGER PRIMARY KEY, post_id INTEGER REFERENCES posts(id) ON DELETE #{action})"
  db.exec "INSERT INTO comments VALUES (1, 7), (2, NULL)"
end

private def check_comments(db : DB::Connection) : Nil
  db.query_all("SELECT id, post_id FROM comments ORDER BY id", as: {Int64, Int64?}).should eq [{1_i64, 7_i64}, {2_i64, nil}]
  db.scalar("PRAGMA foreign_keys").should eq 1_i64
end

private def refusal_message(action : String = "CASCADE", parent : String = %("main"."posts"), child : String = %("comments")) : String
  %(Cannot drop #{parent} with SQLite foreign keys on. Referencing rows in #{child} (ON DELETE #{action}). Run PRAGMA foreign_keys = OFF before the change and PRAGMA foreign_keys = ON afterward, or pass allow_foreign_key_actions: true to drop_table.)
end

private def expect_drop_refusal(action : String = "CASCADE", parent : String = %("main"."posts"), child : String = %("comments"), &) : Nil
  error = expect_raises(Grant::Schema::ReferencedTableError, "Cannot drop") { yield }
  error.message.should eq refusal_message(action, parent, child)
end

private def check_refusal(action : String) : Array(String)
  with_drop_database do |adapter, db, _|
    seed_posts(db, action)
    check_comments(db)
    context = Grant::Schema::MigrationContext.for(adapter, DropPostsOutsideTransaction, verbose: false)
    Grant::Schema::SchemaMigration.new(adapter).create_table
    M03Fixture.versions(adapter).should be_empty
    catalog = "SELECT name, sql FROM sqlite_master WHERE type = 'table' ORDER BY name"
    before = db.query_all(catalog, as: {String, String})
    list_of_drops = [] of String
    handler = ->(event : Grant::Events::SQL) { list_of_drops << event.sql if event.sql.starts_with?("DROP TABLE"); nil }
    Grant::Notifications.subscribed(Grant::Events::SQL, handler) do
      expect_drop_refusal(action) { context.migrate }
    end

    db.exec "BEGIN"
    db.query_all(catalog, as: {String, String}).should eq before
    db.query_all("SELECT id, title FROM posts", as: {Int64, String}).should eq [{7_i64, "original"}]
    check_comments(db)
    M03Fixture.versions(adapter).should be_empty
    db.scalar("PRAGMA integrity_check").should eq "ok"
    db.exec "ROLLBACK"
    list_of_drops
  end
end

describe Grant::Schema::SchemaStatements do
  it "drops an unreferenced table in a migration without a DDL transaction" do
    M03Fixture.with_second_adapter do |adapter|
      adapter.with_connection do |db|
        db.exec "CREATE TABLE posts(id INTEGER PRIMARY KEY)"
        Grant::Schema::MigrationContext.for(adapter, DropPostsOutsideTransaction, verbose: false).migrate.should eq [20261222000501_i64]
        db.exec "CREATE TABLE posts(id INTEGER PRIMARY KEY)"
      end
    end
  end

  if CURRENT_ADAPTER == "pg" || CURRENT_ADAPTER == "mysql"
    it "sends the original drop and reports the server refusal on #{CURRENT_ADAPTER}" do
      M03Fixture.with_second_adapter do |adapter|
        statements = Grant::Schema::AdapterStatements.new(adapter)
        statements.execute "CREATE TABLE posts(id INTEGER PRIMARY KEY)"
        statements.execute "CREATE TABLE comments(post_id INTEGER, CONSTRAINT fk_comments FOREIGN KEY(post_id) REFERENCES posts(id) ON DELETE CASCADE)"
        statements.execute "INSERT INTO posts VALUES (7)"
        statements.execute "INSERT INTO comments VALUES (7)"
        sql = CURRENT_ADAPTER == "pg" ? %(DROP TABLE "posts") : "DROP TABLE `posts`"
        message = CURRENT_ADAPTER == "pg" ? "cannot drop table posts" : "Cannot drop table 'posts'"
        native = expect_raises(Grant::StatementInvalid, message) { statements.execute(sql) }
        error = expect_raises(Grant::StatementInvalid, message) { statements.drop_table(:posts) }
        error.class.should eq native.class
        error.message.should eq native.message
        error.sql.should eq sql
        adapter.with_connection do |db|
          db.scalar("SELECT post_id FROM comments").should eq 7
          db.scalar("SELECT id FROM posts").should eq 7
        end
      end
    end
  end

  if CURRENT_ADAPTER == "sqlite"
    it "reads table_info from the named database even when main shadows it" do
      with_drop_database do |_, db, _|
        db.exec "ATTACH DATABASE ':memory:' AS attached"
        db.exec "CREATE TABLE t(wrong TEXT)"
        db.exec "CREATE TABLE attached.t(code INTEGER PRIMARY KEY)"
        columns = db.query_all("PRAGMA attached.table_info(t)", as: {Int64, String, String, Int64, String?, Int64})
        columns.should eq [{0_i64, "code", "INTEGER", 0_i64, nil, 1_i64}]
        db.exec "DROP TABLE attached.t"
        db.query_all("PRAGMA attached.table_info(t)", as: {Int64, String, String, Int64, String?, Int64}).should be_empty
      end
    end

    it "reads table_xinfo from the named database even when main shadows it" do
      with_drop_database do |_, db, _|
        db.exec "ATTACH DATABASE ':memory:' AS attached"
        db.exec "CREATE TABLE t(wrong TEXT)"
        db.exec "CREATE TABLE attached.t(code INTEGER PRIMARY KEY, next INTEGER AS (code + 1))"
        columns = db.query_all("PRAGMA attached.table_xinfo(t)", as: {Int64, String, String, Int64, String?, Int64, Int64})
        columns.should eq [{0_i64, "code", "INTEGER", 0_i64, nil, 1_i64, 0_i64}, {1_i64, "next", "INTEGER", 0_i64, nil, 0_i64, 2_i64}]
      end
    end

    it "reads foreign_key_list from the named database even when main shadows it" do
      with_drop_database do |_, db, _|
        db.exec "ATTACH DATABASE ':memory:' AS attached"
        db.exec "CREATE TABLE t(wrong TEXT)"
        db.exec "CREATE TABLE attached.posts(code INTEGER PRIMARY KEY)"
        db.exec "CREATE TABLE attached.t(link INTEGER REFERENCES posts(code) ON DELETE SET NULL)"
        keys = db.query_all("PRAGMA attached.foreign_key_list(t)", as: {Int64, Int64, String, String, String, String, String, String})
        keys.should eq [{0_i64, 0_i64, "posts", "link", "code", "NO ACTION", "SET NULL", "NONE"}]
        db.query_all("PRAGMA main.foreign_key_list(t)", as: {Int64, Int64, String, String, String, String, String, String}).should be_empty
      end
    end

    describe "#drop_table" do
      it "records a dry run without a live catalog" do
        recorder = Grant::Schema::RecordingStatements.new(Grant::Schema::Dialect::Sqlite)
        recorder.drop_table(:posts, if_exists: true)
        recorder.statements.should eq [%(DROP TABLE IF EXISTS "posts")]
      end

      context "at the boundary with zero live external references" do
        it "drops the parent of an empty child and skips a missing table only with if_exists" do
          with_drop_database do |_, db, statements|
            seed_posts(db)
            db.exec "DELETE FROM comments"
            statements.drop_table(:posts)
            statements.drop_table(:posts, if_exists: true)
            error = expect_raises(Grant::StatementInvalid, "no such table: posts") { statements.drop_table(:posts) }
            error.message.should eq "no such table: posts"
            db.scalar("SELECT count(*) FROM comments").should eq 0_i64
          end
        end

        it "leaves null and unmatched references alone" do
          with_drop_database do |_, db, statements|
            seed_posts(db)
            db.exec "PRAGMA foreign_keys = OFF"
            db.exec "UPDATE comments SET post_id = 8 WHERE id = 1"
            db.exec "PRAGMA foreign_keys = ON"
            statements.drop_table(:posts)
            db.query_all("SELECT post_id FROM comments ORDER BY id", as: Int64?).should eq [8_i64, nil]
            db.exec "CREATE TABLE posts(id INTEGER PRIMARY KEY)"
          end
        end

        {
          "a table without a primary key"      => {"posts(id INTEGER)", "posts"},
          "one column of a primary key of two" => {"posts(id INTEGER, part INTEGER, PRIMARY KEY(id, part))", "posts"},
          "a column that the parent lacks"     => {"posts(id INTEGER PRIMARY KEY)", "posts(code)"},
        }.each do |title, (parent, target)|
          it "drops the parent like SQLite when a key references #{title}, empty or with rows" do
            with_drop_database do |_, db, statements|
              [false, true].each do |filled|
                db.exec "PRAGMA foreign_keys = OFF"
                db.exec "DROP TABLE IF EXISTS comments"
                db.exec "CREATE TABLE #{parent}"
                db.exec "CREATE TABLE comments(post_id INTEGER REFERENCES #{target} ON DELETE CASCADE)"
                db.exec "INSERT INTO posts(id) VALUES (7)" if filled && !parent.includes?("part")
                db.exec "INSERT INTO posts VALUES (7, 1)" if filled && parent.includes?("part")
                db.exec "INSERT INTO comments VALUES (7)" if filled
                db.exec "PRAGMA foreign_keys = ON"
                statements.drop_table(:posts)
                db.scalar("SELECT count(*) FROM sqlite_master WHERE name = 'posts'").should eq 0_i64
                db.query_all("SELECT post_id FROM comments", as: Int64).should eq(filled ? [7_i64] : [] of Int64)
              end
            end
          end
        end

        it "drops a self-referencing table" do
          with_drop_database do |_, db, statements|
            db.exec "CREATE TABLE posts(id INTEGER PRIMARY KEY, parent INTEGER REFERENCES posts ON DELETE CASCADE)"
            db.exec "INSERT INTO posts VALUES (7, 7)"
            statements.drop_table(:posts)
            db.scalar("SELECT count(*) FROM sqlite_master WHERE name = 'posts'").should eq 0_i64
          end
        end
      end

      context "just past the boundary with one live external reference" do
        it "refuses CASCADE before sending the drop" do
          check_refusal("CASCADE").should be_empty
        end

        it "refuses SET NULL before sending the drop" do
          check_refusal("SET NULL").should be_empty
        end

        it "refuses a reference to a generated column and to a column without a UNIQUE index" do
          with_drop_database do |_, db, statements|
            db.exec "CREATE TABLE posts(id INTEGER PRIMARY KEY, code INTEGER GENERATED ALWAYS AS (id + 1) STORED UNIQUE)"
            db.exec "INSERT INTO posts(id) VALUES (7)"
            # SQLite finds the parent's column in capitals too.
            db.exec "CREATE TABLE comments(code INTEGER REFERENCES posts(CODE) ON DELETE CASCADE)"
            db.exec "INSERT INTO comments VALUES (8)"
            expect_drop_refusal { statements.drop_table(:posts) }
            db.scalar("SELECT code FROM comments").should eq 8_i64

            db.exec "PRAGMA foreign_keys = OFF"
            db.exec "CREATE TABLE tags(name TEXT)"
            db.exec "INSERT INTO tags VALUES ('new')"
            db.exec "CREATE TABLE links(name TEXT REFERENCES tags(name) ON DELETE SET NULL)"
            db.exec "INSERT INTO links VALUES ('new')"
            db.exec "PRAGMA foreign_keys = ON"
            expect_drop_refusal("SET NULL", %("main"."tags"), %("links")) { statements.drop_table(:tags) }
            db.scalar("SELECT name FROM links").should eq "new"
          end
        end

        it "refuses every drop that would change a row, for each pair of column types and stored values" do
          list_of_types = ["", "TEXT", "INTEGER", "REAL", "NUMERIC", "BLOB"]
          list_of_values = ["7", "'7'", "'07'", "'a'", "x'37'"]
          refused = 0_u32
          with_drop_database do |_, db, statements|
            list_of_types.cartesian_product(list_of_types, list_of_values, list_of_values).each do |parent_type, child_type, parent_value, child_value|
              pair = "posts(code #{parent_type}) #{parent_value}, comments(code #{child_type}) #{child_value}"
              db.exec "PRAGMA foreign_keys = OFF"
              db.exec "DROP TABLE IF EXISTS comments"
              db.exec "DROP TABLE IF EXISTS posts"
              db.exec "CREATE TABLE posts(code #{parent_type} UNIQUE)"
              db.exec "CREATE TABLE comments(code #{child_type} REFERENCES posts(code) ON DELETE CASCADE)"
              db.exec "INSERT INTO posts VALUES (#{parent_value})"
              db.exec "INSERT INTO comments VALUES (#{child_value})"
              db.exec "PRAGMA foreign_keys = ON"
              begin
                statements.drop_table(:posts)
              rescue Grant::Schema::ReferencedTableError
                refused += 1
                next
              end
              {pair, db.scalar("SELECT count(*) FROM comments")}.should eq({pair, 1_i64})
            end
          end
          refused.should eq 352_u32
        end

        it "reports a driver error of the check as a Grant error" do
          with_drop_database do |_, db, statements|
            # The column is computed when the check reads it, and this value has no absolute one.
            db.exec "PRAGMA foreign_keys = OFF"
            db.exec "CREATE TABLE posts(id INTEGER PRIMARY KEY)"
            db.exec "INSERT INTO posts VALUES (7)"
            db.exec "CREATE TABLE comments(value INTEGER)"
            db.exec "INSERT INTO comments VALUES (-9223372036854775807 - 1)"
            db.exec "ALTER TABLE comments ADD COLUMN post_id INTEGER GENERATED ALWAYS AS (abs(value)) VIRTUAL REFERENCES posts"
            db.exec "PRAGMA foreign_keys = ON"
            error = expect_raises(Grant::StatementInvalid, "integer overflow") { statements.drop_table(:posts) }
            error.message.should eq "integer overflow"
            db.scalar("SELECT id FROM posts").should eq 7_i64
            db.exec "BEGIN"
            db.exec "ROLLBACK"
          end
        end

        it "names every live action and ignores the PostgreSQL cascade flag" do
          with_drop_database do |_, db, statements|
            seed_posts(db)
            db.exec "CREATE TABLE likes(id INTEGER REFERENCES posts ON DELETE SET NULL, other INTEGER REFERENCES posts ON DELETE SET DEFAULT)"
            db.exec "INSERT INTO likes VALUES (7, 7)"
            db.exec "CREATE TABLE drafts(id INTEGER REFERENCES posts)"
            db.exec "INSERT INTO drafts VALUES (NULL)"
            error = expect_raises(Grant::Schema::ReferencedTableError, "Cannot drop") { statements.drop_table("POSTS", cascade: true) }
            error.message.should eq %(Cannot drop "main"."posts" with SQLite foreign keys on. Referencing rows in "comments" (ON DELETE CASCADE), "likes" (ON DELETE SET DEFAULT), "likes" (ON DELETE SET NULL). Run PRAGMA foreign_keys = OFF before the change and PRAGMA foreign_keys = ON afterward, or pass allow_foreign_key_actions: true to drop_table.)
            db.query_one("SELECT * FROM likes", as: {Int64, Int64}).should eq({7_i64, 7_i64})
            check_comments(db)
          end
        end

        it "checks a reversed create_table and retains its applied version" do
          with_drop_database do |adapter, db, _|
            context = Grant::Schema::MigrationContext.for(adapter, CreatePostsOutsideTransaction, verbose: false)
            context.migrate.should eq [20261222000503_i64]
            db.exec "INSERT INTO posts(id) VALUES (7)"
            db.exec "CREATE TABLE comments(id INTEGER REFERENCES posts ON DELETE CASCADE)"
            db.exec "INSERT INTO comments VALUES (7)"
            expect_drop_refusal { context.rollback }
            M03Fixture.versions(adapter).should eq [20261222000503_i64]
            db.scalar("SELECT id FROM comments").should eq 7_i64
            db.scalar("SELECT id FROM posts").should eq 7_i64
          end
        end

        it "checks the correct attached file despite shadowing and quoted mixed-case names" do
          with_drop_database do |_, db, statements|
            db.exec %(ATTACH DATABASE ':memory:' AS "Other DB")
            db.exec %(CREATE TABLE "P""osts"(wrong INTEGER PRIMARY KEY))
            db.exec %(CREATE TABLE "chi""ld.one"(wrong INTEGER))
            db.exec %(CREATE TABLE "Other DB"."P""osts"("A" INTEGER PRIMARY KEY))
            db.exec %(CREATE TABLE "Other DB"."chi""ld.one"("post""id" INTEGER REFERENCES "p""OSTS" ON DELETE CASCADE))
            db.exec %(INSERT INTO "Other DB"."P""osts" VALUES (7))
            db.exec %(INSERT INTO "Other DB"."chi""ld.one" VALUES (7))
            parent = %("Other DB"."P""osts")
            child = %("chi""ld.one")
            expect_drop_refusal("CASCADE", parent, child) { statements.drop_table(%(OTHER db.p"OSTS)) }
            statements.drop_table(%(p"osts))
            expect_drop_refusal("CASCADE", parent, child) { statements.drop_table(%(p"osts)) }
            db.scalar(%(SELECT * FROM "Other DB"."chi""ld.one")).should eq 7_i64
          end
        end

        it "resolves temp before main and rolls back earlier names in a refused drop" do
          with_drop_database do |_, db, statements|
            seed_posts(db)
            db.exec "CREATE TEMP TABLE posts(id INTEGER)"
            statements.drop_table(:posts)
            db.exec "CREATE TABLE spare(id INTEGER)"
            expect_drop_refusal { statements.drop_table(:spare, :posts) }
            db.scalar("SELECT count(*) FROM spare").should eq 0_i64
            check_comments(db)
            statements.drop_table(:comments, :posts)
            db.exec "CREATE TABLE posts(id INTEGER)"
          end
        end

        it "matches implicit composite keys in primary key order with the parent's collation" do
          with_drop_database do |_, db, statements|
            db.exec "CREATE TABLE posts(a TEXT COLLATE NOCASE, b INTEGER, PRIMARY KEY(b, a))"
            db.exec "INSERT INTO posts VALUES ('Key', 7)"
            db.exec "CREATE TABLE comments(x TEXT, y TEXT, FOREIGN KEY(x,y) REFERENCES posts ON DELETE RESTRICT)"
            db.exec "INSERT INTO comments VALUES ('07', NULL), ('07', 'KEY')"
            expect_drop_refusal("RESTRICT") { statements.drop_table(:posts) }
            db.exec "DELETE FROM comments WHERE y IS NOT NULL"
            statements.drop_table(:posts)
            db.query_one("SELECT * FROM comments", as: {String, String?}).should eq({"07", nil})
          end
        end
      end

      it "opts in to SQLite deleting and nullifying only the matching rows" do
        with_drop_database do |adapter, db, _|
          seed_posts(db)
          db.exec "CREATE TABLE likes(id INTEGER PRIMARY KEY, post_id INTEGER REFERENCES posts ON DELETE SET NULL)"
          db.exec "INSERT INTO likes VALUES (3, 7)"
          Grant::Schema::MigrationContext.for(adapter, DropPostsWithActions, verbose: false).migrate.should eq [20261222000505_i64]
          db.query_all("SELECT * FROM comments", as: {Int64, Int64?}).should eq [{2_i64, nil}]
          db.query_all("SELECT * FROM likes", as: {Int64, Int64?}).should eq [{3_i64, nil}]
          db.scalar("PRAGMA foreign_keys").should eq 1_i64
          db.exec "CREATE TABLE posts(id INTEGER PRIMARY KEY)"
        end
      end

      it "keeps SQLite's own refusal when the author permits a restricted drop" do
        with_drop_database do |_, db, statements|
          seed_posts(db, "RESTRICT")
          error = expect_raises(Grant::InvalidForeignKey, "FOREIGN KEY constraint failed") do
            statements.drop_table(:posts, allow_foreign_key_actions: true)
          end
          error.message.should eq "FOREIGN KEY constraint failed"
          db.exec "BEGIN"
          check_comments(db)
          db.scalar("SELECT title FROM posts").should eq "original"
          db.exec "ROLLBACK"
        end
      end

      it "runs the guide's copy and rename with the original child links" do
        with_drop_database do |adapter, db, _|
          seed_posts(db)
          Grant::Schema::MigrationContext.for(adapter, RebuildPostsKeepingComments, verbose: false).migrate.should eq [20261222000506_i64]
          db.query_all("SELECT id, title FROM posts", as: {Int64, String}).should eq [{7_i64, "original"}]
          check_comments(db)
          db.exec "BEGIN"
          db.exec "ROLLBACK"
        end
      end

      it "observes a manual change to enforcement on this connection" do
        with_drop_database do |_, db, statements|
          seed_posts(db)
          db.exec "PRAGMA foreign_keys = OFF"
          statements.drop_table(:posts)
          db.scalar("PRAGMA foreign_keys").should eq 0_i64
          db.exec "CREATE TABLE posts(id INTEGER PRIMARY KEY)"
          db.exec "INSERT INTO posts VALUES (7)"
          db.exec "PRAGMA foreign_keys = ON"
          check_comments(db)
          expect_drop_refusal { statements.drop_table(:posts, allow_foreign_key_actions: false) }
          check_comments(db)
        end
      end

      it "checks an explicit non-primary key and bounds allocations for a warm refusal" do
        with_drop_database do |_, db, statements|
          db.exec "CREATE TABLE posts(id INTEGER PRIMARY KEY, code TEXT UNIQUE)"
          db.exec "INSERT INTO posts VALUES (7, 'article')"
          db.exec "CREATE TABLE comments(code TEXT REFERENCES posts(code))"
          db.exec "INSERT INTO comments VALUES ('article')"
          expect_drop_refusal("NO ACTION") { statements.drop_table(:posts) }
          before = GC.stats.total_bytes
          expect_drop_refusal("NO ACTION") { statements.drop_table(:posts) }
          (GC.stats.total_bytes - before).should be < 262_144_u64
          db.scalar("SELECT code FROM comments").should eq "article"
        end
      end

      it "keeps ordinary transactional migrations and foreign key restoration intact" do
        with_drop_database do |adapter, db, _|
          seed_posts(db)
          Grant::Schema::MigrationContext.for(adapter, DropPostsInTransaction, verbose: false).migrate.should eq [20261222000502_i64]
          check_comments(db)
          db.exec "CREATE TABLE posts(id INTEGER PRIMARY KEY)"
        end
      end

      it "keeps rows and restores enforcement around Grant's own table rebuild" do
        with_drop_database do |_, db, statements|
          seed_posts(db)
          statements.remove_column(:posts, :title)
          db.query_one("SELECT * FROM posts", as: Int64).should eq 7_i64
          check_comments(db)
        end
      end

      it "leaves the SQL in a NoTransaction file to its author" do
        with_drop_database do |adapter, db, _|
          seed_posts(db)
          M03Fixture.tmpdir do |dir|
            File.write(File.join(dir, "20261222000504_drop_posts.sql"), "-- +micrate Up\n-- +micrate NoTransaction\nDROP TABLE posts;\n")
            Grant::Schema::MigrationContext.new(adapter, paths: [dir], verbose: false).migrate.should eq [20261222000504_i64]
          end
          db.query_all("SELECT id FROM comments", as: Int64).should eq [2_i64]
        end
      end

      it "checks the migration block form and passes its explicit permission through" do
        with_drop_database do |adapter, db, statements|
          seed_posts(db)
          migration = DropPostsWithActions.new.attach(statements, adapter, verbose: false)
          expect_drop_refusal { migration.drop_table(:posts) { } }
          check_comments(db)
          migration.drop_table(:posts, allow_foreign_key_actions: true) { }
          db.query_all("SELECT id FROM comments", as: Int64).should eq [2_i64]
        end
      end
    end
  end
end

if CURRENT_ADAPTER == "sqlite"
  describe Grant::Schema::SchemaStatements do
    describe "#create_table" do
      it "creates a missing table with force" do
        with_drop_database do |_, db, statements|
          statements.create_table(:posts, force: true) { }
          db.scalar("SELECT count(*) FROM posts").should eq 0_i64
        end
      end

      context "at the boundary without live references" do
        it "replaces the existing table" do
          with_drop_database do |_, db, statements|
            seed_posts(db)
            db.exec "DELETE FROM comments"
            statements.create_table(:posts, force: :cascade) { }
            db.scalar("SELECT count(*) FROM posts").should eq 0_i64
          end
        end
      end

      context "just past the boundary with a live reference" do
        it "refuses before the replacement" do
          with_drop_database do |_, db, statements|
            seed_posts(db)
            error = expect_raises(Grant::Schema::ReferencedTableError, refusal_message) { statements.create_table(:posts, force: true) { } }
            error.message.should eq refusal_message
            db.scalar("SELECT title FROM posts").should eq "original"
            check_comments(db)
          end
        end
      end
    end
  end

  describe Grant::Schema::AlterStatements do
    describe "#drop_join_table" do
      it "uses the derived table name" do
        with_drop_database do |_, db, statements|
          db.exec "CREATE TABLE a_b(id INTEGER)"
          statements.drop_join_table(:b, :a)
          db.scalar("SELECT count(*) FROM sqlite_master WHERE name = 'a_b'").should eq 0_i64
        end
      end

      context "at the boundary with a missing table" do
        it "honors if_exists" do
          with_drop_database do |_, db, statements|
            statements.drop_join_table(:a, :b, if_exists: true)
            db.scalar("PRAGMA foreign_keys").should eq 1_i64
          end
        end
      end

      context "just past the boundary with a live reference" do
        it "checks the explicit table name" do
          with_drop_database do |_, db, statements|
            seed_posts(db)
            error = expect_raises(Grant::Schema::ReferencedTableError, refusal_message) { statements.drop_join_table(:a, :b, table_name: :posts) }
            error.message.should eq refusal_message
            check_comments(db)
          end
        end

        it "checks recorded join drops and both inverses of create_join_table" do
          with_drop_database do |_, db, statements|
            seed_posts(db)
            recorder = Grant::Schema::CommandRecorder.new
            recorder.create_join_table(:a, :b, table_name: :posts)
            expect_drop_refusal { recorder.commands.last.undo(statements) }
            recorder.create_join_table(:a, :b, table_name: :posts) { }
            expect_drop_refusal { recorder.commands.last.undo(statements) }
            recorder.drop_join_table(:a, :b, table_name: :posts)
            expect_drop_refusal { recorder.commands.last.apply(statements) }
            check_comments(db)
          end
        end
      end
    end
  end

  describe Grant::Schema::SqliteDropCheck do
    describe "#run" do
      it "leaves a surrounding transaction open after a refusal" do
        with_drop_database do |_, db, statements|
          seed_posts(db)
          db.exec "BEGIN"
          db.exec "UPDATE posts SET title = 'caller'"
          expect_drop_refusal { statements.drop_table(:posts) }
          db.scalar("SELECT title FROM posts").should eq "caller"
          db.exec "ROLLBACK"
          db.scalar("SELECT title FROM posts").should eq "original"
          check_comments(db)
        end
      end

      context "at the boundary with no external references" do
        it "holds a snapshot through the actual drop and releases it afterward" do
          with_drop_database do |_, db, _|
            db.exec "CREATE TABLE posts(id INTEGER)"
            Grant::Schema::SqliteDropCheck.new(db).run(["posts"]) do |table|
              table.should eq "posts"
              # SQLite ignores this setting while a transaction is open.
              db.exec "PRAGMA foreign_keys = OFF"
              db.scalar("PRAGMA foreign_keys").should eq 1_i64
              db.exec "DROP TABLE posts"
            end
            db.exec "BEGIN"
            db.scalar("SELECT count(*) FROM sqlite_master WHERE name = 'posts'").should eq 0_i64
            db.exec "ROLLBACK"
          end
        end
      end

      context "just past the boundary when the caller fails" do
        it "reports the first error when the savepoint is already gone" do
          with_drop_database do |_, db, _|
            db.exec "CREATE TABLE posts(id INTEGER)"
            expect_raises(ArgumentError, "stop after rollback") do
              Grant::Schema::SqliteDropCheck.new(db).run(["posts"]) do |_|
                db.exec "DROP TABLE posts"
                db.exec "ROLLBACK"
                raise ArgumentError.new("stop after rollback")
              end
            end
            db.scalar("SELECT count(*) FROM posts").should eq 0_i64
          end
        end

        it "rolls back the drop and releases the savepoint" do
          with_drop_database do |_, db, _|
            db.exec "CREATE TABLE posts(id INTEGER)"
            expect_raises(ArgumentError, "stop after drop") do
              Grant::Schema::SqliteDropCheck.new(db).run(["posts"]) do |_|
                db.exec "DROP TABLE posts"
                raise ArgumentError.new("stop after drop")
              end
            end
            db.exec "BEGIN"
            db.scalar("SELECT count(*) FROM posts").should eq 0_i64
            db.exec "ROLLBACK"
          end
        end
      end
    end
  end

  describe Grant::Schema::CommandRecorder do
    describe "#drop_table" do
      it "forwards the option when replaying a recorded drop" do
        with_drop_database do |_, db, statements|
          seed_posts(db)
          recorder = Grant::Schema::CommandRecorder.new
          recorder.drop_table(:posts, allow_foreign_key_actions: true)
          recorder.commands.first.apply(statements)
          db.query_all("SELECT id FROM comments", as: Int64).should eq [2_i64]
        end
      end

      context "at the boundary with explicit permission and a block" do
        it "keeps the opt-in on the forward step and recreates the table on undo" do
          with_drop_database do |_, db, statements|
            seed_posts(db)
            recorder = Grant::Schema::CommandRecorder.new
            recorder.drop_table(:posts, allow_foreign_key_actions: true) { }
            recorder.commands.first.apply(statements)
            db.query_all("SELECT id FROM comments", as: Int64).should eq [2_i64]
            recorder.commands.first.undo(statements)
            db.scalar("SELECT count(*) FROM posts").should eq 0_i64
          end
        end
      end

      context "just past the boundary with permission omitted" do
        it "checks the rows present at replay time" do
          with_drop_database do |_, db, statements|
            recorder = Grant::Schema::CommandRecorder.new
            recorder.drop_table(:posts) { }
            seed_posts(db)
            error = expect_raises(Grant::Schema::ReferencedTableError, refusal_message) { recorder.commands.first.apply(statements) }
            error.message.should eq refusal_message
            check_comments(db)
          end
        end
      end
    end
  end
end
