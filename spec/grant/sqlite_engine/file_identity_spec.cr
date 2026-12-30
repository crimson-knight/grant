{% skip_file if flag?(:win32) %}

require "spec"
require "../../../src/grant/sqlite_engine"
require "../../support/sqlite_engine/open_files"
require "../../support/sqlite_engine/shared_lock_walk"

private module FileIdentitySpec
  alias Table = Grant::SQLiteEngine::ProcessLockTable
  alias NativeFile = Grant::SQLiteEngine::PosixFile

  def self.with_file(& : String, String ->) : Nil
    path = File.tempname("grant_identity")
    other = "#{path}.link"
    before = OpenFiles.count
    yield path, other
    OpenFiles.count.should eq(before)
  ensure
    File.delete?(other) if other
    File.delete?(path) if path
  end
end

describe Grant::SQLiteEngine::FileSystem do
  describe "#open_database" do
    it "creates a missing database and shares its lock with a second opener" do
      FileIdentitySpec.with_file do |path, _|
        system = Grant::SQLiteEngine::FileSystem.native
        first = system.open_database(path)
        second = system.open_database(path)
        first.size.should eq(0)
        first.lock(:shared).should be_true
        first.lock(:exclusive).should be_true
        second.lock(:shared).should be_false
        first.close
        second.lock(:shared).should be_true
        second.close
        FileIdentitySpec::Table.for(path).should be_nil
      end
    end

    context "at the boundary: the first page is still empty" do
      it "keeps the physical marker out of the pager and leaves a sidecar empty" do
        folder = ENV["GRANT_TEST_FAT_DIRECTORY"]?
        path = File.tempname("grant_marker", dir: folder || Dir.tempdir)
        system = Grant::SQLiteEngine::FileSystem.native
        begin
          system.open(path).close
          File.size(path).should eq(0)
          database = system.open_database(path)
          database.size.should eq(0)
          database.close
          File.read(path).should eq(folder ? "S" : "")
          reader = Grant::SQLiteEngine::Database.open(path)
          reader.page_count.should eq(0)
          reader.close
          FileIdentitySpec::Table.for(path).should be_nil
        ensure
          File.delete?(path)
        end
      end
    end

    context "just past the boundary: two bytes or a missing parent directory" do
      it "preserves both bytes and reports a missing parent without registering the file" do
        FileIdentitySpec.with_file do |path, other|
          system = Grant::SQLiteEngine::FileSystem.native
          File.write(path, "SQ")
          database = system.open_database(path)
          database.size.should eq(2)
          database.close
          File.read(path).should eq("SQ")
          missing = File.join(other, "absent.db")
          expect_raises(File::NotFoundError, "Error opening file") { system.open_database(missing) }
          FileIdentitySpec::Table.for(missing).should be_nil
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::PosixDescriptor do
  describe ".same_file?" do
    it "checks every order of opens, closes and replacements through six moves" do
      SQLiteEngineSharedLockWalk::IdentityWalk.visit(6_u8).should eq(106_629_u32)
    end

    context "at the boundary of device and inode numbers" do
      it "matches the full native key" do
        key = {LibC::DevT::MAX, LibC::InoT::MAX}
        Grant::SQLiteEngine::PosixDescriptor.same_file?(key, key).should be_true
      end
    end

    context "just past the boundary of an open descriptor or a live name" do
      it "refuses missing identities even when both are absent" do
        key = {LibC::DevT::MAX, LibC::InoT::MAX}
        Grant::SQLiteEngine::PosixDescriptor.same_file?(nil, key).should be_false
        Grant::SQLiteEngine::PosixDescriptor.same_file?(key, nil).should be_false
        Grant::SQLiteEngine::PosixDescriptor.same_file?(nil, nil).should be_false
      end

      it "checks the empty sequence and refuses a seventh move" do
        SQLiteEngineSharedLockWalk::IdentityWalk.visit(0_u8).should eq(1_u32)
        expect_raises(ArgumentError, "Identity walk allows at most six moves") do
          SQLiteEngineSharedLockWalk::IdentityWalk.visit(7_u8)
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::ProcessLockTable do
  describe ".for" do
    it "identifies the open file even when its original name is replaced" do
      FileIdentitySpec.with_file do |path, other|
        first = FileIdentitySpec::NativeFile.new(path)
        File.link(path, other)
        begin
          first.lock(:shared).should be_true
          first.lock(:exclusive).should be_true
          locks = FileIdentitySpec::Table.for(path)
          locks.should_not be_nil
          FileIdentitySpec::Table.for(other).should be(locks)
          File.delete(path)
          FileIdentitySpec::Table.for(path).should be_nil
          replacement = FileIdentitySpec::NativeFile.new(path)
          begin
            FileIdentitySpec::Table.for(path).should_not be(locks)
            replacement.lock(:shared).should be_true
            replacement.lock(:exclusive).should be_true
            FileIdentitySpec::Table.for(other).should be(locks)
          ensure
            replacement.close
          end
          FileIdentitySpec::Table.for(path).should be_nil
        ensure
          first.close
        end
        FileIdentitySpec::Table.for(other).should be_nil
      end
    end

    context "at the boundary: one descriptor still in use" do
      it "reuses both kinds of waiting descriptor under either name" do
        FileIdentitySpec.with_file do |path, other|
          owner = FileIdentitySpec::NativeFile.new(path)
          File.link(path, other)
          begin
            owner.lock(:shared).should be_true
            owner.lock(:reserved).should be_true
            before = OpenFiles.count
            16.times do
              {other, path}.each do |alias_path|
                peer = FileIdentitySpec::NativeFile.new(alias_path)
                peer.lock(:shared).should be_true
                peer.lock(:reserved).should be_false
                peer.close
                Grant::SQLiteEngine::FileByteSource.new(alias_path).close
                OpenFiles.count.should eq(before + 2)
              end
            end
          ensure
            owner.close
          end
          FileIdentitySpec::Table.for(other).should be_nil
        end
      end
    end

    context "just past the boundary: the last close" do
      it "forgets the record before the same device and inode can be used again" do
        FileIdentitySpec.with_file do |path, _|
          first = FileIdentitySpec::NativeFile.new(path)
          first.lock(:shared).should be_true
          first.lock(:exclusive).should be_true
          old = FileIdentitySpec::Table.for(path)
          old.should_not be_nil
          first.close
          FileIdentitySpec::Table.for(path).should be_nil

          # First reuse the exact key, even on APFS which assigns fresh inode
          # numbers. Then delete and recreate where the OS may recycle it.
          2.times do
            fresh = FileIdentitySpec::NativeFile.new(path)
            begin
              FileIdentitySpec::Table.for(path).should_not be(old)
              fresh.lock(:shared).should be_true
              fresh.lock(:exclusive).should be_true
            ensure
              fresh.close
            end
            FileIdentitySpec::Table.for(path).should be_nil
            File.delete(path)
          end
        end
      end
    end
  end

  describe "every state of two names, two files and three handles" do
    it "keeps every rule after every move of three handles that lock" do
      before = OpenFiles.count
      summary = SQLiteEngineSharedLockWalk.run(readers: 0_u8)
      summary.list_of_faults.first(5).should be_empty
      {summary.states, summary.moves}.should eq({1528_u32, 16_506_u32})
      OpenFiles.count.should eq(before)
    end

    it "keeps every rule after every move of two handles that lock or only read" do
      before = OpenFiles.count
      summary = SQLiteEngineSharedLockWalk.run(handles: 2_u8)
      summary.list_of_faults.first(5).should be_empty
      {summary.states, summary.moves}.should eq({485_u32, 3841_u32})
      OpenFiles.count.should eq(before)
    end

    {
      {SQLiteEngineSharedLockWalk::KnownByName, SQLiteEngineSharedLockWalk::Rule::OneFileOneLock},
      {SQLiteEngineSharedLockWalk::OneRecordForAll, SQLiteEngineSharedLockWalk::Rule::OneFileOneLock},
      {SQLiteEngineSharedLockWalk::KnownByName, SQLiteEngineSharedLockWalk::Rule::LocksOutliveOtherCloses},
      {SQLiteEngineSharedLockWalk::ClosesAtOnce, SQLiteEngineSharedLockWalk::Rule::LocksOutliveOtherCloses},
      {SQLiteEngineSharedLockWalk::LeftOutOfTheCount, SQLiteEngineSharedLockWalk::Rule::RecordCountsHandles},
      {SQLiteEngineSharedLockWalk::RecordOutlivesHandles, SQLiteEngineSharedLockWalk::Rule::RecordEndsWithLastHandle},
      {SQLiteEngineSharedLockWalk::PassesOverTheWaiting, SQLiteEngineSharedLockWalk::Rule::WaitingDescriptorIsTaken},
      {SQLiteEngineSharedLockWalk::NeverCloses, SQLiteEngineSharedLockWalk::Rule::LastCloseLeavesNoDescriptor},
    }.each do |broken, rule|
      it "notices #{broken.name.split("::").last}, for which this no longer holds: #{SQLiteEngineSharedLockWalk::RULES[rule]}" do
        before = OpenFiles.count
        SQLiteEngineSharedLockWalk.run(broken, until_broken: rule).broken_rules.should contain(rule)
        OpenFiles.count.should eq(before)
      end
    end

    it "notices ReaderClosesAtOnce, for which this no longer holds: #{SQLiteEngineSharedLockWalk::RULES[SQLiteEngineSharedLockWalk::Rule::LocksOutliveOtherCloses]}" do
      before = OpenFiles.count
      rule = SQLiteEngineSharedLockWalk::Rule::LocksOutliveOtherCloses
      SQLiteEngineSharedLockWalk.run(reader_type: SQLiteEngineSharedLockWalk::ReaderClosesAtOnce, until_broken: rule).broken_rules.should contain(rule)
      OpenFiles.count.should eq(before)
    end
  end
end
