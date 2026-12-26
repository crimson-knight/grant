require "spec"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"

private alias Pager = Grant::SQLiteEngine::Pager

# A database in memory of *page_count* pages, with these two header fields.
private def pager_with(change_counter : UInt32, schema_cookie : UInt32, page_size : UInt32 = 4096_u32, page_count : UInt32 = 1_u32) : Pager
  pager = Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:", page_size: page_size.to_i32)
  pager.begin_write
  (page_count - 1).times { pager.allocate_page }
  # The commit adds 1 to the counter.
  pager.set_header_field(Pager::CHANGE_COUNTER_OFFSET, change_counter &- 1)
  pager.set_header_field(Pager::SCHEMA_COOKIE_OFFSET, schema_cookie)
  pager.commit
  pager
end

private def counters_of(pager : Pager) : {UInt32, UInt32}
  pager.with_read_lock { {pager.header_field(Pager::CHANGE_COUNTER_OFFSET), pager.header_field(Pager::SCHEMA_COOKIE_OFFSET)} }
end

describe Grant::SQLiteEngine::Pager do
  describe "#replace_contents_with" do
    {4096_u32, 1024_u32}.each do |page_size|
      it "counts on from its own change counter and schema cookie (source pages of #{page_size})" do
        target = pager_with(100_u32, 7_u32)
        target.replace_contents_with(pager_with(500_u32, 50_u32, page_size, 3_u32), counts_on: true)
        counters_of(target).should eq({101_u32, 8_u32})
        target.page_count.should eq(3)
        target.page_size.should eq(page_size)
      end

      it "takes the source's fields without counts_on, as for a new file (source pages of #{page_size})" do
        target = pager_with(100_u32, 7_u32)
        target.replace_contents_with(pager_with(500_u32, 50_u32, page_size))
        counters_of(target).should eq({501_u32, 50_u32})
      end
    end

    context "at the boundary: the largest fields" do
      it "goes on at 0, as C does" do
        {4096_u32, 1024_u32}.each do |page_size|
          target = pager_with(UInt32::MAX, UInt32::MAX)
          target.replace_contents_with(pager_with(500_u32, 50_u32, page_size), counts_on: true)
          counters_of(target).should eq({0_u32, 0_u32})
        end
      end
    end

    context "just past the boundary: a read or a write of the target is open" do
      it "is refused and changes nothing" do
        target, source = pager_with(100_u32, 7_u32), pager_with(500_u32, 50_u32)
        target.with_read_lock do
          expect_raises(Grant::SQLiteEngine::Error, "destination database is in use") { target.replace_contents_with(source, counts_on: true) }
        end
        target.begin_write
        expect_raises(Grant::SQLiteEngine::Error, "destination database is in use") { target.replace_contents_with(source, counts_on: true) }
        target.rollback
        counters_of(target).should eq({100_u32, 7_u32})
        target.replace_contents_with(source, counts_on: true)
        counters_of(target).should eq({101_u32, 8_u32})
      end
    end

    it "refuses itself as the source" do
      target = pager_with(100_u32, 7_u32)
      expect_raises(Grant::SQLiteEngine::Error, "source and destination must be distinct") { target.replace_contents_with(target, counts_on: true) }
      counters_of(target).should eq({100_u32, 7_u32})
    end

    it "is locked out by a write transaction of the source" do
      target, source = pager_with(100_u32, 7_u32), pager_with(500_u32, 50_u32)
      source.begin_write
      expect_raises(Grant::SQLiteEngine::Busy, "database is locked") { target.replace_contents_with(source, counts_on: true) }
      source.rollback
      counters_of(target).should eq({100_u32, 7_u32})
    end
  end
end
