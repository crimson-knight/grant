require "spec"
require "file_utils"
require "../../support/sqlite_engine/hot_journal_differential"
require "../../support/sqlite_engine/reference_library"

# Each pair starts with identical bytes. Check the whole file after each
# commit, including page 1 and unused parts of every freelist leaf.
private module PageLayout
  alias Engine = Grant::SQLite3::Engine

  def self.run(database : Engine::Database, sql : String) : Nil
    code = database.exec(sql)
    raise "#{sql}: #{code} #{database.error_message}" unless code == Engine::OK_CODE
  end

  def self.open(engine : Symbol, path : String) : Engine::Database
    code, database = Engine.named(engine).open(path)
    raise "#{engine} open #{code}: #{database.error_message}" unless code == Engine::OK_CODE
    database
  end

  def self.difference(seed : String, list_of_statements : Array(String), page_size : UInt32 = 512_u32) : String?
    directory = File.tempname("grant-page-layout")
    Dir.mkdir_p(directory)
    begin
      reference = File.join(directory, "reference.db")
      candidate = File.join(directory, "grant.db")
      unless seed.empty?
        original = open(:libsqlite3, reference)
        begin
          run(original, "PRAGMA page_size=#{page_size}; #{seed}")
        ensure
          original.close
        end
        File.write(candidate, File.read(reference))
      end
      reference_db = open(:libsqlite3, reference)
      grant = open(:grant, candidate)
      begin
        settings = "PRAGMA page_size=#{page_size}; PRAGMA secure_delete=0; PRAGMA journal_mode=DELETE"
        run(reference_db, settings)
        run(grant, settings)
        list_of_statements.each do |sql|
          run(reference_db, sql)
          run(grant, sql)
          expected = File.read(reference).to_slice
          actual = File.read(candidate).to_slice
          return "#{sql} file size: Grant #{actual.size}, C #{expected.size}" unless actual.size == expected.size
          if offset = (0...actual.size).find { |index| actual[index] != expected[index] }
            return "#{sql} page #{offset // page_size + 1} offset #{offset % page_size}: Grant #{actual[offset]}, C #{expected[offset]}"
          end
        end
        nil
      ensure
        grant.close
        reference_db.close
      end
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end

describe "SQLite page layout" do
  if SQLiteEngineReferenceLibrary.linked?
    describe "an index built over existing rows" do
      # Twelve 35-byte blobs occupy 503 of 504 leaf bytes with their
      # cell pointers. The thirteenth promotes the twelfth key.
      [1_u8, 12_u8, 13_u8, 14_u8, 26_u8, 39_u8].each do |count|
        it "refills and deletes #{count} entries at the first and later splits" do
          seed = "CREATE TABLE u (a, b); WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<#{count}) " \
                 "INSERT INTO u SELECT i, zeroblob(35) FROM n"
          PageLayout.difference(seed, ["CREATE INDEX u_b ON u(b)", "DELETE FROM u WHERE a > 0"]).should be_nil
        end
      end

      [false, true].each do |indexed|
        it "matches the freelist after deleting a 36,000-byte entry (indexed=#{indexed})" do
          list_of_statements = [
            "CREATE TABLE u (a, b)",
            "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<301) " \
            "INSERT INTO u SELECT i, 'secret-' || i || '-' || substr('abcdefghij', 1, i % 10) FROM n",
            "INSERT INTO u VALUES (1000, replace(hex(zeroblob(4000)), '00', 'SECRETBIG'))",
          ]
          list_of_statements << "CREATE INDEX u_b ON u (b)" if indexed
          list_of_statements << "DELETE FROM u WHERE a > 0"
          list_of_statements << "DELETE FROM u WHERE a > 0"
          PageLayout.difference("", list_of_statements, 4096_u32).should be_nil
        end
      end
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("whole-file page layout")
  end
end
