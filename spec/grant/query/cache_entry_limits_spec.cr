require "../../spec_helper"

private def cached_read(bind : Int64, answer : Int64) : Int64
  Grant::QueryCache.fetch(Review.adapter, "SELECT ?", [bind] of Grant::Columns::Type, nil) { answer }
end

describe Grant::QueryCache do
  describe "#fetch" do
    it "includes the bind in the key and drops the outer cache on exit" do
      Grant.cache do
        cached_read(0_i64, 1_i64).should eq(1_i64)
        cached_read(0_i64, 2_i64).should eq(1_i64)
        cached_read(1_i64, 3_i64).should eq(3_i64)
      end
      Grant::QueryCache.current?.should be_nil
      cached_read(0_i64, 4_i64).should eq(4_i64)
    end

    context "at the boundary: the last available slot" do
      it "promotes the first entry and evicts the second on exactly the third insertion" do
        prior = Grant.settings.query_cache_max_entries
        begin
          Grant.settings.query_cache_max_entries = 2
          Grant.cache do
            state = Grant::QueryCache.current? || fail("missing cache")
            state.size.should eq(0)
            cached_read(1_i64, 1_i64).should eq(1_i64)
            state.size.should eq(1)
            cached_read(2_i64, 2_i64).should eq(2_i64)
            state.size.should eq(2)
            cached_read(1_i64, 3_i64).should eq(1_i64)
            cached_read(3_i64, 4_i64).should eq(4_i64)
            state.size.should eq(2)
            cached_read(1_i64, 5_i64).should eq(1_i64)
            cached_read(2_i64, 6_i64).should eq(6_i64)
            state.hits.should eq(2_i64)
            state.misses.should eq(4_i64)
          end
        ensure
          Grant.settings.query_cache_max_entries = prior
        end
      end

      it "restores the outer cache after an uncached block" do
        Grant.cache do
          cached_read(1_i64, 1_i64).should eq(1_i64)
          Grant.uncached { cached_read(1_i64, 2_i64) }.should eq(2_i64)
          cached_read(1_i64, 3_i64).should eq(1_i64)
        end
      end
    end

    context "just past the boundary: writes, locking reads and invalidated results" do
      it "leaves empty text, writes and locking statements outside the cache" do
        Grant.cache do
          ["", "UPDATE reviews SET upvotes = 1", "SELECT * FROM reviews FOR UPDATE"].each do |sql|
            Grant::QueryCache.fetch(Review.adapter, sql, [] of Grant::Columns::Type, nil) { 1 }.should eq(1)
            Grant::QueryCache.fetch(Review.adapter, sql, [] of Grant::Columns::Type, nil) { 2 }.should eq(2)
          end
          state = Grant::QueryCache.current? || fail("missing cache")
          state.entries.should be_empty
        end
      end

      it "drops earlier entries and skips a result invalidated during the read" do
        Grant.cache do
          cached_read(1_i64, 1_i64).should eq(1_i64)
          Grant::QueryCache.fetch(Review.adapter, "SELECT ?", [2_i64] of Grant::Columns::Type, nil) do
            Grant::QueryCache.invalidate!
            2_i64
          end.should eq(2_i64)
          cached_read(2_i64, 3_i64).should eq(3_i64)
          cached_read(1_i64, 4_i64).should eq(4_i64)
        end
      end
    end
  end
end
