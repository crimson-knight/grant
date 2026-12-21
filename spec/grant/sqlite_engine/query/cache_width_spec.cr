require "../../../support/sqlite_engine/pragma_comparison"

describe Grant::SQLiteEngine::Pager do
  describe "#cache_size=" do
    it "applies the configured number of pages and accepts a new setting" do
      pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:", cache_pages: 37)
      begin
        pager.cache_size.should eq(37)
        pager.cache_size = -2000
        pager.cache_size.should eq(-2000)
        pager.cache_spill_report.should eq(483)
      ensure
        pager.close
      end
    end

    context "at the boundary of the signed cache settings" do
      it "stores each signed cache setting in four bytes and retains the spill size across zero" do
        pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
        begin
          pager.cache_size.should eq(-2000)
          pager.cache_spill_pages.should eq(1)
          sizeof(typeof(pager.cache_size)).should eq(4)
          sizeof(typeof(pager.cache_spill_pages)).should eq(4)
          pager.cache_size = 0
          pager.spill_threshold.should eq(0_u32)
          pager.cache_size = 1
          pager.spill_threshold.should eq(0_u32)
          pager.cache_size = 9
          pager.spill_threshold.should eq(8_u32)
          pager.cache_size = 10
          pager.spill_threshold.should eq(9_u32)
          pager.cache_size = 11
          pager.spill_threshold.should eq(9_u32)
          pager.cache_size = 2_147_483_647
          pager.cache_size.should eq(Int32::MAX)
          pager.spill_threshold.should eq(1_932_735_282_u32)
          pager.cache_spill_size = -2_147_483_648
          pager.cache_spill_pages.should eq(519_617_971)
          pager.cache_spill_size = 0
          pager.cache_spill_pages.should eq(519_617_971)
          pager.cache_size = -2_147_483_648
          pager.cache_spill_report.should eq(519_617_971)
          pager.cache_spill_size = 2_147_483_647
          pager.cache_spill_report.should eq(Int32::MAX)
        ensure
          pager.close
        end
      end
    end

    context "just past the boundary of the signed cache settings" do
      it "sets zero for either oversized cache size" do
        PragmaComparison.differences([
          {"PRAGMA cache_size=-2147483649", ""},
          {"PRAGMA cache_size", "0"},
          {"PRAGMA cache_size=1", ""},
          {"PRAGMA cache_size=2147483648", ""},
          {"PRAGMA cache_size", "0"},
        ]).should be_empty
      end
    end
  end

  describe ".cache_page_count" do
    it "returns the signed page count for a KiB request" do
      pages = Grant::SQLiteEngine::Pager.cache_page_count(-2000, 4096_u32)
      pages.should eq(483)
      sizeof(typeof(pages)).should eq(4)
    end

    context "at the boundary of a billion pages" do
      it "widens negative KiB before multiplication and caps the result at a billion pages" do
        pager = Grant::SQLiteEngine::Pager
        pager.cache_page_count(-632_812_499, 512_u32).should eq(999_999_998)
        pager.cache_page_count(-632_812_500, 512_u32).should eq(1_000_000_000)
        pager.cache_page_count(2_147_483_647, 512_u32).should eq(Int32::MAX)
      end
    end
    context "just past the boundary of a billion pages" do
      it "keeps the cap through the most negative KiB value" do
        pager = Grant::SQLiteEngine::Pager
        pages = pager.cache_page_count(-632_812_501, 512_u32)
        pages.should eq(1_000_000_000)
        pages.should_not eq(1_000_000_001)
        pager.cache_page_count(-2_147_483_648, 512_u32).should eq(1_000_000_000)
      end
    end
  end
end

describe Grant::SQLiteEngine::Pager do
  describe "#cache_spill_size=" do
    it "stores a positive threshold in pages" do
      PragmaComparison.differences([
        {"PRAGMA cache_spill=701", ""},
        {"PRAGMA cache_spill", "701"},
      ]).should be_empty
    end

    context "at the boundary" do
      it "converts the most negative KiB threshold before comparing it" do
        PragmaComparison.differences([
          {"PRAGMA cache_spill=-2147483648", ""},
          {"PRAGMA cache_spill", "519617971"},
        ]).should be_empty
      end
    end

    context "just past the boundary" do
      it "keeps the threshold below Int32::MIN and disables spills above Int32::MAX" do
        PragmaComparison.differences([
          {"PRAGMA cache_spill=701", ""},
          {"PRAGMA cache_spill=-2147483649", ""},
          {"PRAGMA cache_spill", "701"},
          {"PRAGMA cache_spill=2147483648", ""},
          {"PRAGMA cache_spill", "0"},
        ]).should be_empty
      end
    end
  end
end

describe Grant::SQLiteEngine::Pager do
  describe "#cache_spill_report" do
    it "reports the cache size when it exceeds the spill threshold" do
      PragmaComparison.differences([
        {"PRAGMA cache_size=11", ""},
        {"PRAGMA cache_spill=10", ""},
        {"PRAGMA cache_spill", "11"},
      ]).should be_empty
    end

    context "at the boundary" do
      it "keeps the threshold when the two sizes coincide" do
        PragmaComparison.differences([
          {"PRAGMA cache_size=10", ""},
          {"PRAGMA cache_spill=10", ""},
          {"PRAGMA cache_spill", "10"},
        ]).should be_empty
      end
    end

    context "just past the boundary" do
      it "does not report a cache size one below the spill threshold" do
        PragmaComparison.differences([
          {"PRAGMA cache_size=9", ""},
          {"PRAGMA cache_spill=10", ""},
          {"PRAGMA cache_spill", "10"},
          {"PRAGMA cache_spill=0", ""},
          {"PRAGMA cache_spill", "0"},
          {"PRAGMA cache_spill=ON", ""},
          {"PRAGMA cache_spill", "10"},
        ]).should be_empty
      end
    end
  end
end

describe Grant::SQLiteEngine::Pager do
  describe "#spill_threshold" do
    it "starts at nine tenths of the configured pages" do
      pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:", cache_pages: 100)
      begin
        pager.cache_size.should eq(100)
        pager.spill_threshold.should eq(90_u32)
      ensure
        pager.close
      end
    end

    context "at the boundary" do
      it "rounds down when one page is removed from a multiple of ten" do
        pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:", cache_pages: 99)
        begin
          pager.spill_threshold.should eq(89_u32)
        ensure
          pager.close
        end
      end
    end

    context "just past the boundary" do
      it "keeps the threshold at 90 for 101 pages" do
        pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:", cache_pages: 101)
        begin
          pager.spill_threshold.should eq(90_u32)
          pager.spill_threshold.should_not eq(91_u32)
        ensure
          pager.close
        end
      end
    end
  end
end
