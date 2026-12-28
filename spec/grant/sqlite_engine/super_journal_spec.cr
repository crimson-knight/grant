require "spec"
require "../../support/sqlite_engine/hot_journal_differential"
require "../../support/sqlite_engine/reference_library"
require "../../support/sqlite_engine/super_journal_walk"

# A journal that names a super-journal, as C SQLite leaves it when it dies in
# a COMMIT over several files: played back while the super-journal exists,
# and dropped as saved when it is gone. C SQLite recovers a copy of the same
# files beside Grant's engine in every example that opens one.
module SuperJournalFiles
  alias Journal = SQLiteEngineHotJournal
  alias Engine = Grant::SQLite3::Engine
  alias SuperJournal = Grant::SQLiteEngine::SuperJournal

  ENGINES = {:libsqlite3, :grant}

  # C and the engine keep a journal under its real path, so the folder has one.
  class_getter folder : String do
    path = File.tempname("grant_super_journal")
    Dir.mkdir_p(path)
    File.realpath(path)
  end

  class_getter change : SQLiteEngineSuperJournalWalk::Change { SQLiteEngineSuperJournalWalk::Change.of("change.db") }

  # A synced journal that restores the old pages of `change`.
  def self.journal : Bytes
    change.journal.tap(&.copy_from(change.synced_header))
  end

  def self.named(name : Bytes, **parts) : Bytes
    Journal.with_super_journal(journal, name, SQLiteEngineSuperJournalWalk::PAGE_SIZE.to_u32, **parts)
  end

  def self.path(file : String) : String
    File.join(folder, file)
  end

  # Fills the folder with *files*, opens *database* with *engine*, and
  # returns the values of its table t and the files that are left.
  def self.open(engine : Symbol, files : Hash(String, Bytes), database : String) : {Array(String), Array(String)}
    Dir.each_child(folder) { |child| File.delete(path(child)) }
    files.each { |file, content| File.write(path(file), content) }
    {rows(engine, database), Dir.children(folder).sort!}
  end

  def self.rows(engine : Symbol, database : String) : Array(String)
    code, connection = Engine.named(engine).open(path(database))
    raise "#{engine} open: #{code} #{connection.error_message}" unless code == Engine::OK_CODE
    code, statement = connection.prepare("SELECT DISTINCT substr(a, 1, 3) FROM t ORDER BY 1")
    raise "#{engine} prepare: #{code} #{connection.error_message}" unless code == Engine::OK_CODE
    list_of_values = [] of String
    while (step = statement.step) == Engine::ROW_CODE
      list_of_values << statement.column_text(0)
    end
    raise "#{engine} step: #{step} #{connection.error_message}" unless step == Engine::DONE_CODE
    statement.finalize_statement
    connection.close
    list_of_values
  end

  # Whether each engine takes *journal*, whose super-journal is nowhere, for
  # that of a saved transaction. A name it does not accept means playback.
  def self.expect_saved(saved : Bool, journal : Bytes) : Nil
    ENGINES.each do |engine|
      values, left = open(engine, {"change.db" => change.after, "change.db-journal" => journal}, "change.db")
      {engine, values, left}.should eq({engine, saved ? ["add", "new"] : ["old"], ["change.db"]})
    end
  end

  def self.name_in(journal : Bytes) : String?
    SuperJournal.name_in(SQLiteEngineCrashFileSystem.new({"journal" => journal}).open("journal"))
  end

  # Whether both engines delete a super-journal that lists
  # *list_of_journals* after they roll back change.db, whose journal names
  # it. *others* are more files of the folder, which must stay.
  def self.super_journal_deleted?(list_of_journals : Array(String), others : Hash(String, Bytes) = {} of String => Bytes) : Bool
    files = {"change.db" => change.after, "change.db-journal" => named(path("x-mj0000009AB").to_slice),
             "x-mj0000009AB" => list_of_journals.map { |file| "#{path(file)}\0" }.join.to_slice}.merge(others)
    list_of_outcomes = ENGINES.to_a.map do |engine|
      values, left = open(engine, files, "change.db")
      {engine, values}.should eq({engine, ["old"]})
      left
    end
    by_c, by_grant = list_of_outcomes
    by_grant.should eq(by_c)
    (by_c - ["x-mj0000009AB"]).should eq(["change.db"] + others.keys)
    !by_c.includes?("x-mj0000009AB")
  end

  class_property writer = ""

  def self.build_writer : Nil
    self.writer = File.tempname("grant_super_journal_writer")
    source = File.expand_path("../../support/sqlite_engine/super_journal_writer.cr", __DIR__)
    arguments = ["build", "--no-color", "-o", writer, source]
    if flags = ENV["SPEC_GROUP_LINK_FLAGS"]?
      arguments << "--link-flags" << flags unless flags.empty?
    end
    output = IO::Memory.new
    status = Process.run(spec_crystal_compiler, arguments, output: output, error: output, chdir: File.expand_path("../../..", __DIR__))
    raise "building the super-journal writer failed\n#{output}" unless status.success?
  end

  def self.remove_writer : Nil
    File.delete?(writer)
    File.delete?("#{writer}.dwarf")
    FileUtils.rm_rf(folder)
  end

  # The files C leaves when it dies in place of deletion *stop_before* of a
  # COMMIT over main.db and attached.db.
  def self.crash(stop_before : Int32) : Hash(String, Bytes)
    Dir.each_child(folder) { |child| File.delete(path(child)) }
    output = IO::Memory.new
    status = Process.run(writer, [path("main.db"), path("attached.db"), stop_before.to_s], output: output, error: output)
    raise "the super-journal writer failed: #{output}" unless status.success?
    output.to_s.lines.size.should eq(stop_before)
    Dir.children(folder).to_h { |child| {child, File.open(path(child), "rb", &.getb_to_end)} }
  end

  # Whether both files have their old rows again after C died in place of
  # deletion *stop_before*. Every order of opening the files and every
  # choice of engine for each must give the same and leave no other file.
  def self.rolled_back?(stop_before : Int32) : Bool
    files = crash(stop_before)
    list_of_outcomes = ["main.db", "attached.db"].permutations.flat_map do |order|
      ENGINES.to_a.repeated_permutations(2).map do |engines|
        first, _left = open(engines[0], files, order[0])
        second = rows(engines[1], order[1])
        Dir.children(folder).sort!.should eq(["attached.db", "main.db"])
        {first, second}
      end
    end
    list_of_outcomes.uniq.size.should eq(1)
    outcome = list_of_outcomes.first
    return true if outcome == {["old"], ["old"]}
    outcome.should eq({["new"], ["new"]})
    false
  end
end

describe Grant::SQLiteEngine::SuperJournal do
  after_all { SuperJournalFiles.remove_writer }

  describe ".name?" do
    it "accepts what C accepts: -mj, six hex digits, 9 and two hex digits at the end" do
      {"app.db-mj0a1B2c9dE", "-mj9999999ff"}.each do |name|
        Grant::SQLiteEngine::SuperJournal.name?(name).should be_true
        SuperJournalFiles.expect_saved(true, SuperJournalFiles.named(name.to_slice))
      end
    end

    it_with_the_reference_library "refuses a name with one of these characters changed" do
      {"app.db_mj0A1B2C9DE", "app.db-mk0A1B2C9DE", "app.db-mjGA1B2C9DE", "app.db-mj0A1B2G9DE",
       "app.db-mj0A1B2C8DE", "app.db-mj0A1B2C9GE", "app.db-mj0A1B2C9DG"}.each do |name|
        Grant::SQLiteEngine::SuperJournal.name?(name).should be_false
        SuperJournalFiles.expect_saved(false, SuperJournalFiles.named(name.to_slice))
      end
    end

    context "at the boundary of 12 characters" do
      it "accepts the name" do
        Grant::SQLiteEngine::SuperJournal.name?("-mj0000009AB").should be_true
        SuperJournalFiles.expect_saved(true, SuperJournalFiles.named("-mj0000009AB".to_slice))
      end
    end

    context "just past the boundary, at 11 characters" do
      it_with_the_reference_library "refuses the name" do
        Grant::SQLiteEngine::SuperJournal.name?("mj0000009AB").should be_false
        SuperJournalFiles.expect_saved(false, SuperJournalFiles.named("mj0000009AB".to_slice))
      end
    end
  end

  describe ".name_in" do
    it "returns the name at a journal's end, and nil for a journal without one" do
      SuperJournalFiles.name_in(SuperJournalFiles.named("a-mj0000009AB".to_slice)).should eq("a-mj0000009AB")
      SuperJournalFiles.name_in(SuperJournalFiles.journal).should be_nil
      SuperJournalFiles.name_in(Bytes.new(15)).should be_nil
      SuperJournalFiles.expect_saved(false, SuperJournalFiles.journal)
    end

    it_with_the_reference_library "accepts the checksum of signed and of unsigned bytes, and no other" do
      # "\u00E9" is the bytes C3 A9: 364 unsigned, -148 signed.
      name = "caf\u00E9-mj0000009AB".to_slice
      unsigned = name.sum(0_u32)
      {unsigned, unsigned - 512}.each do |checksum|
        SuperJournalFiles.name_in(SuperJournalFiles.named(name, checksum: checksum)).should eq("caf\u00E9-mj0000009AB")
        SuperJournalFiles.expect_saved(true, SuperJournalFiles.named(name, checksum: checksum))
      end
      {unsigned + 1, unsigned - 256}.each do |checksum|
        SuperJournalFiles.name_in(SuperJournalFiles.named(name, checksum: checksum)).should be_nil
        SuperJournalFiles.expect_saved(false, SuperJournalFiles.named(name, checksum: checksum))
      end
    end

    it "ends the name at a zero byte" do
      name = "a-mj0000009AB\0rest".to_slice
      SuperJournalFiles.name_in(SuperJournalFiles.named(name)).should eq("a-mj0000009AB")
      SuperJournalFiles.expect_saved(true, SuperJournalFiles.named(name))
    end

    it "returns nil without the magic at the journal's end" do
      damaged = SQLiteEngineHotJournal::MAGIC.dup
      damaged[7] ^= 1
      journal = SuperJournalFiles.named("a-mj0000009AB".to_slice, magic: damaged)
      SuperJournalFiles.name_in(journal).should be_nil
      SuperJournalFiles.expect_saved(false, journal)
    end

    {% unless flag?(:win32) %}
      context "at the boundary of 512 bytes" do
        it "returns the name" do
          name = "a/" * 250 + "-mj0000009AB"
          SuperJournalFiles.name_in(SuperJournalFiles.named(name.to_slice)).should eq(name)
          SuperJournalFiles.expect_saved(true, SuperJournalFiles.named(name.to_slice))
        end
      end

      # 512 is what SQLite has by default; the library of a system can be built with more.
      context "just past the boundary, at 513 bytes" do
        it_with_the_reference_library "returns nil" do
          name = "a/" * 250 + "b-mj0000009AB"
          SuperJournalFiles.name_in(SuperJournalFiles.named(name.to_slice)).should be_nil
          SuperJournalFiles.expect_saved(false, SuperJournalFiles.named(name.to_slice))
        end
      end
    {% end %}

    context "at the boundary of a name as long as the file allows" do
      it "returns the name" do
        named = SuperJournalFiles.named("a-mj0000009AB".to_slice)
        SuperJournalFiles.name_in(named[named.size - 29, 29]).should eq("a-mj0000009AB")
      end
    end

    context "just past the boundary, with one byte of the name missing" do
      it "returns nil" do
        named = SuperJournalFiles.named("a-mj0000009AB".to_slice)
        SuperJournalFiles.name_in(named[named.size - 28, 28]).should be_nil
      end
    end

    it "returns nil for a length of zero" do
      journal = SuperJournalFiles.named(Bytes.empty)
      SuperJournalFiles.name_in(journal).should be_nil
      SuperJournalFiles.expect_saved(false, journal)
    end
  end

  describe ".delete_unless_needed" do
    it "deletes a super-journal that lists the journal" do
      SuperJournalFiles.super_journal_deleted?(["change.db-journal"]).should be_true
      SuperJournalFiles.super_journal_deleted?(["gone.db-journal", "change.db-journal"]).should be_true
    end

    context "at the boundary: another journal it lists is there and names no super-journal" do
      it "deletes the super-journal" do
        others = {"other.db-journal" => SuperJournalFiles.journal}
        SuperJournalFiles.super_journal_deleted?(["change.db-journal", "other.db-journal"], others).should be_true
      end
    end

    context "just past the boundary: that journal names it, or it does not list the journal" do
      it_with_the_reference_library "keeps the super-journal" do
        others = {"other.db-journal" => SuperJournalFiles.named(SuperJournalFiles.path("x-mj0000009AB").to_slice)}
        SuperJournalFiles.super_journal_deleted?(["change.db-journal", "other.db-journal"], others).should be_false
        SuperJournalFiles.super_journal_deleted?(["gone.db-journal"]).should be_false
      end
    end
  end

  describe "a COMMIT over two files in which C dies" do
    before_all { SuperJournalFiles.build_writer }

    context "at the boundary: before its first deletion, the super-journal's" do
      it "leaves both files old, whichever engine opens which file first" do
        SuperJournalFiles.rolled_back?(0).should be_true
      end
    end

    context "just past the boundary: after 1, 2 or all 3 deletions" do
      it "leaves both files new, whichever engine opens which file first" do
        SuperJournalFiles.rolled_back?(1).should be_false
        SuperJournalFiles.rolled_back?(2).should be_false
        SuperJournalFiles.rolled_back?(3).should be_false
      end
    end
  end

  describe "a crash at each step of a COMMIT over two files and of its recovery" do
    it "leaves both files old before the super-journal is deleted, and both new after it" do
      started = Time.instant
      summary = SQLiteEngineSuperJournalWalk.run
      STDOUT.puts "\n  super-journal walk: #{summary.states} states, #{summary.recoveries} recoveries, no build of its own, " \
                  "#{(Time.instant - started).total_seconds.round(2)} s, #{summary.list_of_faults.size} wrong"
      summary.list_of_faults.should be_empty
      summary.states.should be > 50
    end

    it "is noticed when a journal is played back although its super-journal is gone" do
      faults = SQLiteEngineSuperJournalWalk.run(SQLiteEngineSuperJournalWalk::GoneSuperJournalIgnored).list_of_faults
      faults.count(&.ends_with?("first.db lacks its new rows")).should be > 0
    end

    it "is noticed when a journal passes for saved although its super-journal is there" do
      faults = SQLiteEngineSuperJournalWalk.run(SQLiteEngineSuperJournalWalk::SuperJournalNeverLookedFor).list_of_faults
      faults.count(&.matches?(/lacks its old rows|a file cannot be opened/)).should be > 0
    end

    it "is noticed when the super-journal goes before the last journal that names it" do
      faults = SQLiteEngineSuperJournalWalk.run(SQLiteEngineSuperJournalWalk::OtherJournalOverlooked).list_of_faults
      faults.count(&.matches?(/lacks its old rows|a file cannot be opened/)).should be > 0
    end
  end
end
