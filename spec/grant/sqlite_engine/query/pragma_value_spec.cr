require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../../support/sqlite_engine/reference_library"

# PragmaValue reads a PRAGMA's value as C's sqlite3GetInt32, sqlite3Atoi,
# getSafetyLevel and sqlite3GetBoolean do. The unit examples state C's
# answers from util.c and pragma.c; the differential examples ask the
# linked libsqlite3 (the pinned 3.55.0 build in CI) through PRAGMA
# secure_delete and PRAGMA cache_spill, which read their value with
# sqlite3GetBoolean and sqlite3GetInt32 (cache_spill only against the
# pinned build, whose cache_spill is upstream's).
private module PragmaValueDifferential
  alias Engine = Grant::SQLite3::Engine

  def self.outcome(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    return "#{code} #{database.error_message}" unless code == Engine::OK_CODE
    list_of_rows = [] of String
    step = Engine::ROW_CODE
    loop do
      step = statement.step
      break unless step == Engine::ROW_CODE
      list_of_rows << (0...statement.column_count).map { |column| statement.column_text(column) }.join('|')
    end
    message = step == Engine::DONE_CODE ? "" : database.error_message
    statement.finalize_statement
    "#{step} #{message} #{list_of_rows}"
  end

  # Each statement's outcome on *engine*, in one connection to a new file.
  def self.run(engine : Engine, list_of_statements : Array(String)) : Array(String)
    directory = File.tempname("pragma-value")
    Dir.mkdir_p(directory)
    begin
      code, database = engine.open(File.join(directory, "main.db"))
      raise "open failed (#{code})" unless code == Engine::OK_CODE
      begin
        list_of_statements.map { |sql| "#{sql} => #{outcome(database, sql)}" }
      ensure
        database.close
      end
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  # Grant's outcomes and C's.
  def self.both(list_of_statements : Array(String)) : {Array(String), Array(String)}
    {run(Engine::GrantEngine.new, list_of_statements), run(Engine::LibSQLite3Engine.new, list_of_statements)}
  end

  # Sets secure_delete with each spelling after turning it on, and reads it.
  def self.boolean_list(spellings : Array(String)) : Array(String)
    spellings.flat_map { |spelling| ["PRAGMA secure_delete = 1", "PRAGMA secure_delete = #{spelling}"] }
  end

  # Sets cache_spill with each spelling, and reads the spill size.
  def self.int32_list(spellings : Array(String)) : Array(String)
    spellings.flat_map { |spelling| ["PRAGMA cache_size = -2000", "PRAGMA cache_spill = 1", "PRAGMA cache_spill = #{spelling}", "PRAGMA cache_spill"] }
  end
end

describe Grant::SQLiteEngine::Query::PragmaValue do
  describe ".boolean" do
    it "reads every spelling as sqlite3GetBoolean does" do
      {"1" => true, "0" => false, "on" => true, "YES" => true, "True" => true, "no" => false, "OFF" => false, "false" => false,
       "0x10" => true, "1.5" => true, "1abc" => true}.each do |text, expected|
        Grant::SQLiteEngine::Query::PragmaValue.boolean(text, false).should eq(expected)
      end
    end

    it "uses the same Boolean rule for all connection flags, including the previous value" do
      pending!(SQLiteEngineReferenceLibrary.pending_reason("numeric flags")) unless SQLiteEngineReferenceLibrary.linked?
      flags = %w[foreign_keys defer_foreign_keys recursive_triggers query_only trusted_schema automatic_index legacy_alter_table cell_size_check reverse_unordered_selects writable_schema]
      flags.each do |flag|
        statements = [] of String
        {"0", "1"}.each do |initial|
          {"0", "1", "256", "'0x100'", "2147483647", "2147483648", "'full'", "-1", "''"}.each do |value|
            statements << "PRAGMA #{flag}=#{initial}" << "PRAGMA #{flag}=#{value}" << "PRAGMA #{flag}"
          end
        end
        grant, reference = PragmaValueDifferential.both(statements)
        grant.should eq(reference)
      end
    end

    it_with_the_reference_library "answers C's row for each spelling of PRAGMA secure_delete" do
      grant, c = PragmaValueDifferential.both(PragmaValueDifferential.boolean_list(
        ["'0x10'", "1.5", "'1abc'", "'full'", "-1", "'  1'", "4294967296", "256", "255", "'TRUE'", "no", "extra"]))
      grant.should eq(c)
    end

    context "at the boundary: a nonzero number with a zero low byte" do
      it "uses every bit through the largest signed integer" do
        Grant::SQLiteEngine::Query::PragmaValue.boolean("255", false).should be_true
        Grant::SQLiteEngine::Query::PragmaValue.boolean("256", false).should be_true
        Grant::SQLiteEngine::Query::PragmaValue.boolean("2147483647", false).should be_true
        Grant::SQLiteEngine::Query::PragmaValue.boolean("2147483648", true).should be_false
      end
    end

    context "just past the boundary: text that is no boolean" do
      it "is the default, as C's is" do
        {"full", "extra", "-1", "  1", "maybe", ""}.each do |text|
          Grant::SQLiteEngine::Query::PragmaValue.boolean(text, false).should be_false
          Grant::SQLiteEngine::Query::PragmaValue.boolean(text, true).should be_true
        end
        Grant::SQLiteEngine::Query::PragmaValue.boolean("4294967296", true).should be_false
      end
    end
  end

  describe ".int32" do
    it "reads decimal and hex as sqlite3GetInt32 does, ignoring what follows the digits" do
      {"10" => 10, "+7" => 7, "-3" => -3, "0x10" => 16, "1abc" => 1, "1.5" => 1, "0000000000000042" => 42, "0x" => 0}.each do |text, expected|
        Grant::SQLiteEngine::Query::PragmaValue.int32(text).should eq(expected)
      end
    end

    it "sets C's spill size for each spelling of PRAGMA cache_spill" do
      # Apple's build turns spills on for any integer, so only the pinned
      # build answers as upstream's pragma.c does.
      pending!(SQLiteEngineReferenceLibrary.pending_reason("upstream's cache_spill")) unless SQLiteEngineReferenceLibrary.linked?
      grant, c = PragmaValueDifferential.both(PragmaValueDifferential.int32_list(
        ["5000", "'0x400'", "'1abc'", "'  300'", "2147483647", "2147483648", "'0x7fffffff'", "'0x80000000'", "-4000"]))
      grant.should eq(c)
    end

    context "at the boundary: the largest and smallest 32-bit values" do
      it "reads them" do
        Grant::SQLiteEngine::Query::PragmaValue.int32("2147483647").should eq(Int32::MAX)
        Grant::SQLiteEngine::Query::PragmaValue.int32("-2147483648").should eq(Int32::MIN)
        Grant::SQLiteEngine::Query::PragmaValue.int32("0x7fffffff").should eq(Int32::MAX)
      end
    end

    context "just past the boundary: one past either end, or text that starts with no digit" do
      it "is nil" do
        {"2147483648", "-2147483649", "0x80000000", "4294967296", "  1", "", "x1", "-x"}.each do |text|
          Grant::SQLiteEngine::Query::PragmaValue.int32(text).should be_nil
        end
      end
    end
  end

  describe ".atoi" do
    it "is sqlite3GetInt32's value" do
      Grant::SQLiteEngine::Query::PragmaValue.atoi("12abc").should eq(12)
    end

    context "at the boundary: 2147483647" do
      it "is kept" do
        Grant::SQLiteEngine::Query::PragmaValue.atoi("2147483647").should eq(Int32::MAX)
      end
    end

    context "just past the boundary: 2147483648" do
      it "is 0, as C's sqlite3Atoi is" do
        Grant::SQLiteEngine::Query::PragmaValue.atoi("2147483648").should_not eq(Int32::MIN)
        Grant::SQLiteEngine::Query::PragmaValue.atoi("2147483648").should eq(0)
      end
    end
  end

  describe ".safety_level" do
    it "reads getSafetyLevel's words, full and extra included" do
      {"off" => 0_u8, "on" => 1_u8, "full" => 2_u8, "EXTRA" => 3_u8, "2" => 2_u8, "0x10" => 16_u8}.each do |text, expected|
        Grant::SQLiteEngine::Query::PragmaValue.safety_level(text, false, 1_u8).should eq(expected)
      end
    end

    context "at the boundary: omitFull with yes and no" do
      it "keeps levels 0 and 1" do
        Grant::SQLiteEngine::Query::PragmaValue.safety_level("yes", true, 9_u8).should eq(1_u8)
        Grant::SQLiteEngine::Query::PragmaValue.safety_level("no", true, 9_u8).should eq(0_u8)
      end
    end

    context "just past the boundary: omitFull with full and extra" do
      it "is the default" do
        Grant::SQLiteEngine::Query::PragmaValue.safety_level("full", true, 9_u8).should_not eq(2_u8)
        Grant::SQLiteEngine::Query::PragmaValue.safety_level("full", true, 9_u8).should eq(9_u8)
        Grant::SQLiteEngine::Query::PragmaValue.safety_level("extra", true, 9_u8).should eq(9_u8)
      end
    end
  end
end
