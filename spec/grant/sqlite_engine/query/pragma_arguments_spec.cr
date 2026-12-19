require "../../../support/sqlite_engine/pragma_comparison"

describe "SQLite table-valued PRAGMA arguments" do
  it "refuses extra arguments during preparation even when there are no rows to step" do
    %w[analysis_limit application_id automatic_index busy_timeout cell_size_check checkpoint_fullfsync
      database_list defer_foreign_keys encoding foreign_keys freelist_count fullfsync legacy_alter_table
      query_only recursive_triggers reverse_unordered_selects schema_version secure_delete temp_store
      threads trusted_schema user_version].each do |pragma|
      PragmaComparison.differences([
        {"SELECT * FROM pragma_#{pragma}(1)", "prepare 1 too many arguments on pragma_#{pragma}() - max 0"},
      ]).should be_empty
    end
    PragmaComparison.differences([
      {"SELECT * FROM pragma_secure_delete('main')", "prepare 1 too many arguments on pragma_secure_delete() - max 0"},
      {"SELECT * FROM pragma_user_version(5)", "prepare 1 too many arguments on pragma_user_version() - max 0"},
      {"SELECT * FROM pragma_user_version()", "0"},
    ]).should be_empty
  end

  it "treats the sole schema slot as a database name at step time" do
    PragmaComparison.differences([
      {"CREATE TABLE t (x)", ""},
      {"SELECT * FROM pragma_max_page_count(20)", "step 1 unknown database '20'"},
      {"SELECT * FROM pragma_max_page_count('main')", "4294967294"},
      {"SELECT * FROM pragma_cache_size(7)", "step 1 unknown database '7'"},
      {"SELECT * FROM pragma_journal_mode('wal')", "step 1 unknown database 'wal'"},
      {"SELECT * FROM pragma_cache_size('can''t')", "step 1 unknown database 'can''t'"},
      {"SELECT * FROM pragma_cache_size(NULL)", "-2000"},
      {"SELECT * FROM pragma_cache_size('')", "step 1 unknown database ''"},
    ]).should be_empty
    %w[auto_vacuum cache_size cache_spill journal_mode max_page_count page_count page_size synchronous].each do |pragma|
      PragmaComparison.differences([
        {"SELECT * FROM pragma_#{pragma}('nowhere')", "step 1 unknown database 'nowhere'"},
        {"SELECT * FROM pragma_#{pragma}('main', 1)", "prepare 1 too many arguments on pragma_#{pragma}() - max 1"},
      ]).should be_empty
    end
  end

  it "allows a value followed by a schema for each two-slot function" do
    %w[foreign_key_check foreign_key_list index_info index_list index_xinfo integrity_check quick_check table_info table_xinfo].each do |pragma|
      PragmaComparison.differences([
        {"CREATE TABLE t (x)", ""},
        {"SELECT * FROM pragma_#{pragma}('t', 'nowhere')", "step 1 unknown database 'nowhere'"},
        {"SELECT * FROM pragma_#{pragma}('t', 'main', 3)", "prepare 1 too many arguments on pragma_#{pragma}() - max 2"},
      ]).should be_empty
    end
  end

  it "distinguishes a single value from a schema, an empty string and a missing argument" do
    PragmaComparison.differences([
      {"CREATE TABLE t (x)", ""},
      {"SELECT name FROM pragma_table_list('t')", "t"},
      {"SELECT name FROM pragma_table_list('')", ""},
      {"SELECT name FROM pragma_table_list(NULL) WHERE name='t'", "t"},
      {"SELECT * FROM pragma_table_list('t','main')", "prepare 1 too many arguments on pragma_table_list() - max 1"},
      {"SELECT * FROM pragma_optimize(0)", ""},
      {"SELECT * FROM pragma_optimize(0,'main')", "prepare 1 too many arguments on pragma_optimize() - max 1"},
      {"SELECT * FROM pragma_table_info()", ""},
      {"SELECT * FROM pragma_table_info(NULL,'main')", ""},
      {"SELECT * FROM pragma_table_info('t','main')", "0|x||0|NULL|0"},
    ]).should be_empty
  end

  it "resolves a different schema on each row and keeps identically named objects separate" do
    PragmaComparison.differences([
      {"CREATE TABLE t (x)", ""},
      {"CREATE INDEX idx ON t(x)", ""},
      {"ATTACH ':memory:' AS aux", ""},
      {"PRAGMA aux.page_size=1024", ""},
      {"CREATE TABLE aux.t (y REFERENCES parent(id))", ""},
      {"CREATE INDEX aux.idx ON t(y)", ""},
      {"PRAGMA aux.cache_size=37", ""},
      {"PRAGMA aux.max_page_count=42", "42"},
      {"SELECT * FROM pragma_cache_size('AUX')", "37"},
      {"SELECT * FROM pragma_cache_spill('aux')", "37"},
      {"SELECT * FROM pragma_journal_mode('aux')", "memory"},
      {"SELECT * FROM pragma_auto_vacuum('aux')", "0"},
      {"SELECT * FROM pragma_synchronous('aux')", "2"},
      {"SELECT * FROM pragma_max_page_count('aux')", "42"},
      {"SELECT * FROM pragma_page_size('aux')", "1024"},
      {"SELECT * FROM pragma_page_count('aux')", "3"},
      {"SELECT name FROM pragma_table_info('t','aux')", "y"},
      {"SELECT name FROM pragma_table_xinfo('t','main')", "x"},
      {"SELECT name FROM pragma_index_info('idx','aux')", "y"},
      {"SELECT name FROM pragma_index_xinfo('idx','aux') WHERE cid=0", "y"},
      {"SELECT [from] FROM pragma_foreign_key_list('t','aux')", "y"},
      {"SELECT * FROM pragma_foreign_key_check('missing','aux')", "step 1 no such table: aux.missing"},
      {"SELECT * FROM pragma_quick_check('missing','aux')", "step 1 no such table: aux.missing"},
      {"SELECT * FROM pragma_integrity_check('missing')", "step 1 no such table: missing"},
      {"SELECT * FROM pragma_quick_check(1)", "step 1 no such table: 1"},
      {"SELECT * FROM pragma_quick_check('t','aux')", "ok"},
      {"SELECT * FROM pragma_integrity_check('t','main')", "ok"},
      {"SELECT p.name FROM pragma_database_list d, pragma_table_info('t',d.name) p ORDER BY d.seq", "x\ny"},
    ]).should be_empty
  end
end

describe Grant::SQLiteEngine::Query::Catalog do
  describe ".rows" do
    it "returns the named table columns" do
      PragmaComparison.differences([
        {"CREATE TABLE t(x)", ""},
        {"SELECT name FROM pragma_table_info('t')", "x"},
      ]).should be_empty
    end

    context "at the boundary" do
      it "selects indexes from the named schema" do
        PragmaComparison.differences([
          {"CREATE TABLE t(x)", ""},
          {"ATTACH ':memory:' AS aux", ""},
          {"CREATE TABLE aux.t(y)", ""},
          {"CREATE INDEX aux.i ON t(y)", ""},
          {"SELECT name FROM pragma_index_list('t','aux')", "i"},
          {"SELECT name FROM pragma_index_list('t','main')", ""},
        ]).should be_empty
      end
    end

    context "just past the boundary" do
      it "refuses a third slot" do
        PragmaComparison.differences([
          {"CREATE TABLE t(x)", ""},
          {"SELECT * FROM pragma_table_info('t','main',3)", "prepare 1 too many arguments on pragma_table_info() - max 2"},
        ]).should be_empty
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::CatalogProducer do
  describe ".new" do
    it "accepts an empty argument list" do
      PragmaComparison.differences([{"SELECT * FROM pragma_query_only()", "0"}]).should be_empty
    end

    context "at the boundary" do
      it "accepts exactly the schema slot" do
        PragmaComparison.differences([{"SELECT * FROM pragma_page_count('main')", "0"}]).should be_empty
      end
    end

    context "just past the boundary" do
      it "rejects the extra slot before stepping even with LIMIT 0" do
        PragmaComparison.differences([{"SELECT * FROM pragma_page_count('main',NULL) LIMIT 0", "prepare 1 too many arguments on pragma_page_count() - max 1"}]).should be_empty
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::CatalogProducer do
  describe "#open" do
    it "looks up a name containing a single quote" do
      PragmaComparison.differences([
        {"CREATE TABLE [t's](c)", ""},
        {"SELECT name FROM pragma_table_info('t''s')", "c"},
      ]).should be_empty
    end

    context "at the boundary" do
      it "defaults a NULL schema on a nonempty argument" do
        PragmaComparison.differences([
          {"CREATE TABLE t(x)", ""},
          {"SELECT name FROM pragma_table_info('t',NULL)", "x"},
        ]).should be_empty
      end
    end

    context "just past the boundary" do
      it "reports an unknown schema even for a NULL value" do
        PragmaComparison.differences([
          {"CREATE TABLE t(x)", ""},
          {"SELECT * FROM pragma_table_info(NULL,'missing')", "step 1 unknown database 'missing'"},
        ]).should be_empty
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#index_layout" do
    it "reads an index without a qualifier" do
      PragmaComparison.differences([
        {"CREATE TABLE t(x)", ""},
        {"CREATE INDEX i ON t(x)", ""},
        {"SELECT name FROM pragma_index_info('i')", "x"},
      ]).should be_empty
    end

    context "at the boundary" do
      it "resolves an index on a shadowed table" do
        PragmaComparison.differences([
          {"CREATE TABLE t(x)", ""},
          {"ATTACH ':memory:' AS aux", ""},
          {"CREATE TABLE aux.t(y)", ""},
          {"CREATE INDEX aux.i ON t(y)", ""},
          {"SELECT name FROM pragma_index_info('i','AUX')", "y"},
        ]).should be_empty
      end
    end

    context "just past the boundary" do
      it "leaves a same-named index in another schema out of the result" do
        PragmaComparison.differences([
          {"CREATE TABLE t(x)", ""},
          {"ATTACH ':memory:' AS aux", ""},
          {"CREATE TABLE aux.t(y)", ""},
          {"CREATE INDEX aux.i ON t(y)", ""},
          {"SELECT name FROM pragma_index_info('i','main')", ""},
        ]).should be_empty
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PragmaExtras do
  describe ".rows" do
    it "reads the main vacuum mode" do
      PragmaComparison.differences([{"SELECT * FROM pragma_auto_vacuum()", "0"}]).should be_empty
    end

    context "at the boundary" do
      it "accepts an attached schema" do
        PragmaComparison.differences([
          {"ATTACH ':memory:' AS aux", ""},
          {"SELECT * FROM pragma_auto_vacuum('aux')", "0"},
        ]).should be_empty
      end
    end

    context "just past the boundary" do
      it "refuses a detached schema" do
        PragmaComparison.differences([
          {"ATTACH ':memory:' AS aux", ""},
          {"DETACH aux", ""},
          {"SELECT * FROM pragma_auto_vacuum('aux')", "step 1 unknown database 'aux'"},
        ]).should be_empty
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ForeignKeyCheck do
  describe ".columns" do
    it "accepts a present table" do
      PragmaComparison.differences([
        {"CREATE TABLE t(x)", ""},
        {"SELECT * FROM pragma_foreign_key_check('t')", ""},
      ]).should be_empty
    end

    context "at the boundary" do
      it "accepts a child in the selected schema" do
        PragmaComparison.differences([
          {"ATTACH ':memory:' AS aux", ""},
          {"CREATE TABLE aux.t(y)", ""},
          {"SELECT * FROM pragma_foreign_key_check('t','aux')", ""},
        ]).should be_empty
      end
    end

    context "just past the boundary" do
      it "rejects a child that exists only in main" do
        PragmaComparison.differences([
          {"CREATE TABLE t(x)", ""},
          {"ATTACH ':memory:' AS aux", ""},
          {"SELECT * FROM pragma_foreign_key_check('t','aux')", "step 1 no such table: aux.t"},
        ]).should be_empty
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ForeignKeyCheck do
  describe "#rows" do
    it "reports the attached child that lacks its parent" do
      PragmaComparison.differences([
        {"CREATE TABLE t(x)", ""},
        {"ATTACH ':memory:' AS aux", ""},
        {"PRAGMA foreign_keys=OFF", ""},
        {"CREATE TABLE aux.t(y REFERENCES missing(id))", ""},
        {"INSERT INTO aux.t VALUES(1)", ""},
        {"SELECT * FROM pragma_foreign_key_check('t','aux')", "t|1|missing|0"},
      ]).should be_empty
    end

    context "at the boundary" do
      it "checks all tables of the named schema for a NULL first slot" do
        PragmaComparison.differences([
          {"CREATE TABLE t(x)", ""},
          {"ATTACH ':memory:' AS aux", ""},
          {"PRAGMA foreign_keys=OFF", ""},
          {"CREATE TABLE aux.t(y REFERENCES missing(id))", ""},
          {"INSERT INTO aux.t VALUES(1)", ""},
          {"SELECT * FROM pragma_foreign_key_check(NULL,'aux')", "t|1|missing|0"},
        ]).should be_empty
      end
    end

    context "just past the boundary" do
      it "keeps the violation out of the main schema" do
        PragmaComparison.differences([
          {"CREATE TABLE t(x)", ""},
          {"ATTACH ':memory:' AS aux", ""},
          {"PRAGMA foreign_keys=OFF", ""},
          {"CREATE TABLE aux.t(y REFERENCES missing(id))", ""},
          {"INSERT INTO aux.t VALUES(1)", ""},
          {"SELECT * FROM pragma_foreign_key_check('t','main')", ""},
        ]).should be_empty
      end
    end
  end
end
