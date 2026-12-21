require "../../../support/sqlite_engine/pragma_comparison"

private module AttachedOnly
  alias Engine = Grant::SQLite3::Engine

  def self.files(engine : Engine, existing : Bool) : {Bytes, Bytes}
    directory = File.tempname("attached-only")
    Dir.mkdir_p(directory)
    begin
      main = File.join(directory, "main.db")
      aux = File.join(directory, "aux.db")
      PragmaComparison.with_database(engine, main) do |database|
        database.exec("CREATE TABLE keep (x)").should eq(Engine::OK_CODE) if existing
        before = File.read(main)
        database.exec("ATTACH '#{aux.gsub("'", "''")}' AS aux").should eq(Engine::OK_CODE)
        File.read(main).should eq(before)
        database.exec("CREATE TABLE aux.t (x)").should eq(Engine::OK_CODE)
        File.read(main).should eq(before)
        database.exec("INSERT INTO aux.t VALUES (1)").should eq(Engine::OK_CODE)
        File.read(main).should eq(before)
        database.exec("DETACH aux").should eq(Engine::OK_CODE)
        File.read(main).should eq(before)
      end
      PragmaComparison.with_database(engine, aux) do |database|
        PragmaComparison.outcome(database, "SELECT x FROM t").should eq("1")
      end
      {File.read(main).to_slice, File.read(aux).to_slice}
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end

describe "SQLite writes in an attached database" do
  it "keeps main empty through DETACH and close and persists the auxiliary row" do
    files = AttachedOnly.files(Grant::SQLite3::Engine::GrantEngine.new, false)
    files[0].size.should eq(0)
    files[1].size.should eq(8192)
    if SQLiteEngineReferenceLibrary.linked?
      files.should eq(AttachedOnly.files(Grant::SQLite3::Engine::LibSQLite3Engine.new, false))
    end
  end

  it "preserves an existing main file byte for byte" do
    files = AttachedOnly.files(Grant::SQLite3::Engine::GrantEngine.new, true)
    files[0].size.should eq(8192)
    if SQLiteEngineReferenceLibrary.linked?
      files.should eq(AttachedOnly.files(Grant::SQLite3::Engine::LibSQLite3Engine.new, true))
    end
  end

  it "initializes main at its first write and retains the root across ROLLBACK TO" do
    PragmaComparison.differences([
      {"ATTACH ':memory:' AS aux", ""},
      {"BEGIN", ""},
      {"CREATE TABLE aux.t (x)", ""},
      {"PRAGMA main.page_count", "0"},
      {"SAVEPOINT before_main", ""},
      {"CREATE TABLE m (x)", ""},
      {"PRAGMA main.page_count", "2"},
      {"ROLLBACK TO before_main", ""},
      {"PRAGMA main.page_count", "1"},
      {"COMMIT", ""},
      {"PRAGMA main.page_count", "1"},
      {"CREATE TABLE m (x)", ""},
      {"PRAGMA main.page_count", "2"},
      {"INSERT INTO m VALUES (3)", ""},
      {"SELECT x FROM m", "3"},
    ]).should be_empty
  end

  it "restores zero pages on full rollback and accepts a header as the first main write" do
    PragmaComparison.differences([
      {"ATTACH ':memory:' AS aux", ""},
      {"CREATE TABLE aux.t (x)", ""},
      {"PRAGMA main.page_count", "0"},
      {"BEGIN", ""},
      {"CREATE TABLE m (x)", ""},
      {"PRAGMA main.page_count", "2"},
      {"ROLLBACK", ""},
      {"PRAGMA main.page_count", "0"},
      {"PRAGMA user_version=3", ""},
      {"PRAGMA main.page_count", "1"},
      {"PRAGMA user_version", "3"},
    ]).should be_empty
  end

  it "counts no schema rows in main, temp and an attached database without a page" do
    PragmaComparison.differences([
      {"ATTACH ':memory:' AS aux", ""},
      {"SELECT count(*) FROM main.sqlite_schema", "0"},
      {"SELECT count(*) FROM temp.sqlite_schema", "0"},
      {"SELECT count(*) FROM aux.sqlite_schema", "0"},
      {"BEGIN", ""},
      {"CREATE TABLE aux.t (x)", ""},
      {"SELECT count(*) FROM main.sqlite_schema", "0"},
      {"SELECT name FROM main.sqlite_schema", ""},
      {"PRAGMA main.page_count", "0"},
      {"SELECT count(*) FROM aux.sqlite_schema", "1"},
      {"COMMIT", ""},
    ]).should be_empty
  end

  it "creates temp's first page when a trigger is its first write" do
    PragmaComparison.differences([
      {"CREATE TABLE m (a)", ""},
      {"CREATE TABLE log (x)", ""},
      {"PRAGMA temp.page_count", "0"},
      {"CREATE TEMP TRIGGER t AFTER INSERT ON m BEGIN INSERT INTO log VALUES (NEW.a); END", ""},
      {"PRAGMA temp.page_count", "1"},
      {"INSERT INTO m VALUES (7)", ""},
      {"SELECT x FROM log", "7"},
      {"SELECT name FROM sqlite_temp_master", "t"},
      {"DROP TRIGGER t", ""},
      {"SELECT count(*) FROM sqlite_temp_master", "0"},
      {"PRAGMA temp.page_count", "1"},
    ]).should be_empty
  end

  it "undoes a trigger that was temp's first write, on ROLLBACK TO and on ROLLBACK" do
    PragmaComparison.differences([
      {"CREATE TABLE m (a)", ""},
      {"BEGIN", ""},
      {"SAVEPOINT before_trigger", ""},
      {"CREATE TEMP TRIGGER t AFTER INSERT ON m BEGIN SELECT 1; END", ""},
      {"SELECT count(*) FROM sqlite_temp_master", "1"},
      {"ROLLBACK TO before_trigger", ""},
      {"SELECT count(*) FROM sqlite_temp_master", "0"},
      {"CREATE TEMP TRIGGER t AFTER INSERT ON m BEGIN SELECT 1; END", ""},
      {"SELECT name FROM sqlite_temp_master", "t"},
      {"ROLLBACK", ""},
      {"SELECT count(*) FROM sqlite_temp_master", "0"},
      {"CREATE TEMP TRIGGER t AFTER INSERT ON m BEGIN SELECT 1; END", ""},
      {"SELECT name FROM sqlite_temp_master", "t"},
    ]).should be_empty
  end

  it "alters and drops main's objects while temp is still empty" do
    PragmaComparison.differences([
      {"CREATE TABLE m (a, b)", ""},
      {"PRAGMA temp.page_count", "0"},
      {"ALTER TABLE m RENAME TO n", ""},
      {"ALTER TABLE n RENAME COLUMN a TO c", ""},
      {"ALTER TABLE n DROP COLUMN b", ""},
      {"INSERT INTO n VALUES (5)", ""},
      {"SELECT c FROM n", "5"},
      {"ANALYZE", ""},
      {"DROP TABLE n", ""},
      {"PRAGMA integrity_check", "ok"},
    ]).should be_empty
  end

  it "still creates page one for an explicit immediate transaction" do
    PragmaComparison.differences([
      {"PRAGMA page_count", "0"},
      {"BEGIN IMMEDIATE", ""},
      {"PRAGMA page_count", "1"},
      {"COMMIT", ""},
      {"PRAGMA page_count", "1"},
    ]).should be_empty
  end
end
