require "../../support/sqlite_engine/two_file_scenarios"

{% unless flag?(:win32) %}
  describe "TwoFileScenarios delayed writer" do
    it "commits after a reader releases the shared lock during COMMIT" do
      pending!("requires the pinned SQLite library") unless SQLiteEngineReferenceLibrary.linked?
      modes = TwoFileScenarios::JournalModes.new("DELETE", "DELETE")
      TwoFileScenarios.with_files(TwoFileScenarios::Engine::LibSQLite3Engine.new, modes, {10, 20}, {10}) do |files|
        files.answer("hold main: BEGIN").should eq("101 []")
        files.answer("hold main: SELECT a FROM t").should eq(%(101 ["10"]))
        files.answer("soon main: INSERT INTO t(a) VALUES (20)").should eq("[]")

        # Another process has to acquire its own SHARED lock. It sees BUSY
        # once the writer requests EXCLUSIVE and holds PENDING. The shell
        # reads its completion marker on a separate, unlocked database.
        read = ""
        50_u8.times do
          read = files.answer("process main: SELECT a FROM t;\n.open :memory:")
          break if read.includes?("database is locked (5)")
        end
        read.should contain("database is locked (5)")
        files.answer("free").should eq("")
        files.answer("PRAGMA busy_timeout = 1500").should eq(%(101 ["1500"]))
        files.answer("BEGIN EXCLUSIVE").should eq("101 []")
        files.answer("SELECT a FROM t ORDER BY a").should eq(%(101 ["10", "20"]))
        files.answer("COMMIT").should eq("101 []")
      end
    end
  end
{% end %}
