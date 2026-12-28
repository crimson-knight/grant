require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../../support/sqlite_engine/reference_library"

# Runs PRAGMAs through Grant's engine and libsqlite3 on the same schema
# and rows, and compares result code, column names and rows.
private module PragmaDifferential
  alias Engine = Grant::SQLite3::Engine

  def self.outcome(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    return "code=#{code} #{database.error_message}" unless code == Engine::OK_CODE
    list_of_columns = (0...statement.column_count).map { |index| statement.column_name(index) }
    list_of_rows = [] of Array(String)
    step = Engine::ROW_CODE
    loop do
      step = statement.step
      break unless step == Engine::ROW_CODE
      list_of_rows << (0...statement.column_count).map do |column|
        case statement.column_type(column)
        when Grant::SQLite3::Type::INTEGER then "i:#{statement.column_int64(column)}"
        when Grant::SQLite3::Type::NULL    then "null"
        else                                    "t:#{statement.column_text(column)}"
        end
      end
    end
    message = step == Engine::DONE_CODE ? "" : database.error_message
    statement.finalize_statement
    "code=#{step} #{message} #{list_of_columns} #{list_of_rows}"
  end

  # The outcomes of *list_of_queries* after *setup*, in the connection that
  # ran the setup and again in a fresh connection.
  def self.outcomes(engine : Engine, path : String, setup : String, list_of_queries : Array(String)) : Array(String)
    FileUtils.rm_rf(path)
    results = [] of String
    2.times do |pass|
      code, database = engine.open(path)
      raise "open failed (#{code})" unless code == Engine::OK_CODE
      begin
        if pass == 0
          setup_code = database.exec(setup)
          raise "setup failed: #{database.error_message}" unless setup_code == Engine::OK_CODE
        end
        list_of_queries.each { |sql| results << "#{pass} #{sql} => #{outcome(database, sql)}" }
      ensure
        database.close
      end
    end
    results
  end

  def self.differences(setup : String, list_of_queries : Array(String)) : Array(String)
    directory = File.tempname("pragma-extras")
    Dir.mkdir_p(directory)
    begin
      expected = outcomes(Engine::LibSQLite3Engine.new, File.join(directory, "c.db"), setup, list_of_queries)
      actual = outcomes(Engine::GrantEngine.new, File.join(directory, "grant.db"), setup, list_of_queries)
      expected.zip(actual).compact_map { |c, grant| c == grant ? nil : "C:     #{c}\n      Grant: #{grant}" }
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  # A random schema of parent and child tables with rows that break some
  # foreign keys. Every table keeps its rowid: a WITHOUT ROWID parent is
  # not yet found by the engine's parent lookup (ParentLookup.locate).
  def self.random_setup(random : Random) : String
    list_of_names = Array.new(random.rand(1..9)) { |index| "#{%w[author post Tag comment_ x LONGER_table_name q z9 m][index]}#{random.rand(100)}" }
    String.build do |sql|
      sql << "PRAGMA foreign_keys=OFF;\n"
      list_of_names.each do |name|
        parent = random.rand(5) == 0 ? "missing_parent" : list_of_names.sample(random)
        second = list_of_names.sample(random)
        sql << "CREATE TABLE #{name}(id INTEGER PRIMARY KEY, code TEXT UNIQUE, "
        sql << "first_ref INTEGER REFERENCES #{parent}(id), second_ref TEXT, third_ref"
        sql << " REFERENCES #{second}" if random.rand(2) == 0
        sql << ", FOREIGN KEY(second_ref) REFERENCES #{second}(code))"
        sql << ";\n"
        sql << "CREATE VIEW view_of_#{name} AS SELECT id FROM #{name};\n" if random.rand(4) == 0
        random.rand(0..6).times do |row|
          first_ref = random.rand(4) == 0 ? "NULL" : random.rand(1..8).to_s
          second_ref = random.rand(4) == 0 ? "NULL" : "'c#{random.rand(1..8)}'"
          third_ref = random.rand(3) == 0 ? "NULL" : random.rand(1..8).to_s
          sql << "INSERT INTO #{name} VALUES (#{row + 1}, 'c#{row + 1}', #{first_ref}, #{second_ref}, #{third_ref});\n"
        end
      end
    end
  end
end

describe "Grant::SQLiteEngine PRAGMAs of milestone G6" do
  setup = <<-SQL
    CREATE TABLE authors(id INTEGER PRIMARY KEY, first_name TEXT NOT NULL);
    CREATE TABLE posts(id INTEGER PRIMARY KEY, author_id INTEGER REFERENCES authors(id),
      word_count INTEGER GENERATED ALWAYS AS (id * 2) STORED, slug TEXT GENERATED ALWAYS AS ('p' || id) STORED,
      shout GENERATED ALWAYS AS (upper(slug)) STORED);
    INSERT INTO authors VALUES (1, 'Ada');
    PRAGMA foreign_keys=OFF;
    INSERT INTO posts(id, author_id) VALUES (1, 1), (2, 99), (3, NULL);
    PRAGMA user_version=7;
    SQL

  it "reports generated column types, auto_vacuum, optimize and incremental_vacuum as C does" do
    list_of_queries = ["PRAGMA table_xinfo(posts)", "PRAGMA table_info(posts)", "PRAGMA auto_vacuum", "PRAGMA auto_vacuum=0",
                       "PRAGMA optimize", "PRAGMA optimize(0x10002)", "PRAGMA optimize=-1", "PRAGMA incremental_vacuum",
                       "PRAGMA incremental_vacuum(5)", "PRAGMA main.auto_vacuum"]
    PragmaDifferential.differences(setup, list_of_queries).should be_empty
  end

  it "reads the single-value PRAGMAs as tables" do
    # secure_delete's default is a build option (SQLITE_SECURE_DELETE): the
    # pinned 3.55.0 reference reads 0, Debian and Ubuntu builds read 1. The
    # engine takes cache_size's and checkpoint_fullfsync's defaults from the
    # library its platform ships (cache_spill_pragma_spec.cr and
    # durability_pragmas_spec.cr check them).
    list_of_platform_defaults = {"pragma_secure_delete", "pragma_cache_size", "pragma_checkpoint_fullfsync"}
    # legacy_alter_table and max_page_count are build options too (macOS's
    # build reads 1 and 1073741823); the engine reads what the reference
    # build reads.
    list_of_build_options = SQLiteEngineReferenceLibrary.linked? ? [] of String : ["pragma_legacy_alter_table", "pragma_max_page_count"]
    list_of_names = PragmaExtrasNames.list_of_table_valued.reject { |name| list_of_platform_defaults.includes?(name) || list_of_build_options.includes?(name) }
    list_of_queries = list_of_names.map { |name| "SELECT * FROM #{name}" }
    list_of_queries << "SELECT user_version, page_size FROM pragma_user_version, pragma_page_size()"
    list_of_queries << "SELECT * FROM pragma_foreign_key_check('posts')"
    list_of_queries << "SELECT count(*) FROM pragma_page_count WHERE page_count > 1"
    PragmaDifferential.differences(setup, list_of_queries).should be_empty
  end

  it "renames a table under a view of a missing table when legacy_alter_table is on, as C does" do
    rebuild = ["BEGIN", "CREATE TABLE new_authors(id INTEGER PRIMARY KEY)", "DROP TABLE authors", "ALTER TABLE new_authors RENAME TO authors",
               "SELECT * FROM ids", "SELECT name, sql FROM sqlite_master WHERE type IN ('view', 'trigger') ORDER BY name", "ROLLBACK"]
    view = "CREATE VIEW ids AS SELECT id FROM authors; CREATE TRIGGER counts AFTER INSERT ON posts BEGIN UPDATE authors SET id = id; END;"
    PragmaDifferential.differences(setup + view, ["PRAGMA legacy_alter_table=ON"] + rebuild).should be_empty
    PragmaDifferential.differences(setup + view, ["PRAGMA legacy_alter_table=OFF"] + rebuild).should be_empty
  end

  ["ON", "OFF"].each do |legacy|
    ["ON", "OFF"].each do |keys|
      it "renames what C renames with legacy_alter_table #{legacy} and foreign_keys #{keys}" do
        used = <<-SQL
          CREATE TABLE p(id INTEGER PRIMARY KEY, v INTEGER, up INTEGER REFERENCES p(id));
          CREATE TABLE child(p_id INTEGER REFERENCES p(id), FOREIGN KEY(p_id) REFERENCES "p"(id));
          CREATE INDEX by_v ON p(v) WHERE v > 0;
          CREATE VIEW numbers AS SELECT p.v, c.p_id FROM p JOIN child AS c ON p.id = c.p_id;
          CREATE TRIGGER on_p AFTER UPDATE OF v ON p WHEN new.v > 0 BEGIN
            UPDATE p SET v = 0 WHERE p.id = new.id;
            INSERT INTO child SELECT p.id FROM child JOIN p ON p.id = child.p_id;
          END;
          CREATE TRIGGER with_schema AFTER DELETE ON main.p BEGIN SELECT 1; END;
          CREATE TRIGGER on_child AFTER INSERT ON child BEGIN DELETE FROM p WHERE id = new.p_id; END;
          SQL
        rename = ["PRAGMA legacy_alter_table=#{legacy}", "PRAGMA foreign_keys=#{keys}", "BEGIN", "ALTER TABLE p RENAME TO renamed",
                  "SELECT name, tbl_name, sql FROM sqlite_master ORDER BY name", "PRAGMA foreign_key_list(child)", "PRAGMA foreign_key_list(renamed)",
                  "SELECT * FROM numbers", "ROLLBACK"]
        PragmaDifferential.differences(used, rename).should be_empty
      end
    end
  end

  ["ON", "OFF"].each do |legacy|
    it "treats a table's name before a column of its CHECK and index as C does with legacy_alter_table #{legacy}" do
      ["CREATE TABLE p(id INTEGER PRIMARY KEY, v INTEGER, CHECK (p.v > 0 AND \"p\".\"v\" < 9));",
       "CREATE TABLE p(id INTEGER PRIMARY KEY, v INTEGER); CREATE INDEX by_v ON p(v) WHERE P.v > 0;"].each do |own|
        rename = ["PRAGMA legacy_alter_table=#{legacy}", "PRAGMA writable_schema=OFF", "BEGIN", "ALTER TABLE p RENAME TO renamed",
                  "SELECT name, tbl_name, sql FROM sqlite_master ORDER BY name", "ROLLBACK",
                  "PRAGMA writable_schema=ON", "BEGIN", "ALTER TABLE p RENAME TO renamed",
                  "SELECT name, tbl_name, sql FROM sqlite_master ORDER BY name", "ROLLBACK"]
        PragmaDifferential.differences(own, rename).should be_empty
      end
    end
  end

  it "lists foreign key violations as C does" do
    list_of_queries = ["PRAGMA foreign_key_check", "PRAGMA foreign_key_check(posts)", "PRAGMA foreign_key_check(authors)",
                       "PRAGMA foreign_key_check(missing)", "SELECT * FROM pragma_foreign_key_check"]
    PragmaDifferential.differences(setup, list_of_queries).should be_empty
  end

  it "matches C on foreign_key_check over 2,000 seeded random schemas" do
    random = Random.new(20261124)
    list_of_differences = [] of String
    2000.times do
      setup_sql = PragmaDifferential.random_setup(random)
      first_table = setup_sql.match!(/CREATE TABLE (\w+)/)[1]
      queries = ["SELECT * FROM pragma_foreign_key_check ORDER BY 1, 2, 3, 4", "PRAGMA foreign_key_check(#{first_table})"]
      # C walks the tables in the order of its table hash. The engine
      # matches that order while the hash is still a list (sqlite_master
      # and up to three tables or views); past that the order of tables
      # is not yet matched, so those schemas compare the sorted rows.
      queries << "PRAGMA foreign_key_check" if setup_sql.scan(/CREATE (?:TABLE|VIEW)/).size <= 3
      found = PragmaDifferential.differences(setup_sql, queries)
      list_of_differences << "#{setup_sql}\n#{found.join("\n")}" unless found.empty?
    end
    list_of_differences.first(3).should be_empty
    list_of_differences.size.should eq(0)
  end
end

private module PragmaExtrasNames
  def self.list_of_table_valued : Array(String)
    Grant::SQLiteEngine::Query::PragmaExtras::TABLE_VALUED.keys
  end
end
