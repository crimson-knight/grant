require "spec"
require "../../../../src/grant/sqlite_engine"

# Walks a search for the keys of a list in memory, over every index of a few
# entries, also one out of order. A file fixes where each seek lands, so an index
# is its entries and one landing for each key: the walk takes all of them.
module ListedKeysWalk
  alias Core = Grant::SQLiteEngine
  alias Query = Grant::SQLiteEngine::Query
  alias Value = Grant::SQLiteEngine::Value

  FRAME = Query::Frame.new(0, 0, [] of Value,
    Query::Session.new(Core::Database.new(Core::Pager.open_read_write(Core::MemoryFileSystem.new, "keys.db"))))

  class Keys < Query::ListedKeys
    def self.of(lists : Array(Array(Value)), order : Query::IndexOrder, is_reverse_scan : Bool) : self
      list_of_values = lists.map do |values|
        values.map { |value| {Query::ConstantExpr.new(value).as(Query::Expr), Query::ExpressionAffinity::None} }
      end
      new(list_of_values, order, is_reverse_scan).tap(&.fill)
    end

    protected def fill : Nil
      read(FRAME)
    end
  end

  # A broken version: it takes any entry as one in order.
  class TrustingKeys < Keys
    def key_after(entry : Array(Value)) : Array(Value)?
      first_key(entry)
    end
  end

  enum Ending
    Done
    Damaged
    Endless
  end

  # Far more steps than each key and each entry once.
  MOST_STEPS = 100_u32

  # Searches *entries* with the steps of `AlongIndexSource` and `GatheredListSource`.
  # *landings* tells where the seek for each key ends; `entries.size` is the end.
  # Returns how it ended and the places of the entries it gave.
  def self.search(keys : Keys, order : Query::IndexOrder, entries : Array(Array(Value)), & : Array(Value) -> Int32) : {Ending, Array(Int32)}
    given = [] of Int32
    first = keys.first_key([] of Value)
    place = first ? yield(first) : entries.size
    MOST_STEPS.times do
      entry = entries[place]?
      return {Ending::Done, given} unless entry
      key = keys.key_after(entry)
      return {Ending::Done, given} unless key
      if order.compare(entry, key) == 0
        given << place
        place += 1
      else
        place = yield key
      end
    end
    {Ending::Endless, given}
  rescue Core::CorruptDatabase
    {Ending::Damaged, given || [] of Int32}
  end

  # The keys of `IN (1, 2)` and `IN (5, 7)`, the second column descending:
  # (1, 7), (1, 5), (2, 7), (2, 5).
  def self.two_columns : Keys
    binary = Core::Collation::Binary
    lists = [[1_i64, 2_i64], [5_i64, 7_i64]].map(&.map(&.as(Value)))
    Keys.of(lists, Query::IndexOrder.new([binary, binary], [false, true]), false)
  end

  LETTERS = ["a", "B", "c"] of Value
  LISTS   = [["a"], ["B"], ["a", "B"], ["a", "c"], ["c", "B"], ["B", "a", "c", "b"]].map(&.map(&.as(Value)))

  # The order of an index and the direction of the scan.
  def self.each_order(& : Query::IndexOrder, Bool ->) : Nil
    [Core::Collation::Binary, Core::Collation::NoCase].each do |collation|
      {false, true}.each do |descending|
        {false, true}.each { |reverse| yield Query::IndexOrder.new([collation], [descending]), reverse }
      end
    end
  end

  # Every index of up to three entries with every landing of up to three keys.
  # Returns the number of searches with each ending.
  def self.walk(type : Keys.class) : Hash(Ending, UInt32)
    endings = Hash(Ending, UInt32).new(0_u32)
    each_order do |order, reverse|
      LISTS.each do |list|
        keys = type.of([list], order, reverse)
        list_of_keys = [] of Value
        (0..3).each do |size|
          Indexable.each_cartesian(Array.new(size, LETTERS)) do |letters|
            entries = letters.map { |letter| [letter, 1_i64] of Value }
            Indexable.each_cartesian(Array.new(3, (0..size).to_a)) do |landings|
              ending, _ = search(keys, order, entries) do |key|
                list_of_keys << key[0] unless list_of_keys.includes?(key[0])
                landings[list_of_keys.index!(key[0]) % 3]
              end
              endings[ending] += 1
            end
          end
        end
      end
    end
    endings
  end
end

describe Grant::SQLiteEngine::Query::ListedKeys do
  describe "#key_after" do
    it "ends a search in every index of three entries, wherever its seeks land" do
      endings = ListedKeysWalk.walk(ListedKeysWalk::Keys)
      endings[ListedKeysWalk::Ending::Endless].should eq(0)
      endings[ListedKeysWalk::Ending::Damaged].should be > 1_000
      endings[ListedKeysWalk::Ending::Done].should be > 1_000
      endings.values.sum.should eq(8 * 6 * (1 + 3 * 8 + 9 * 27 + 27 * 64))
    end

    it "is seen to go in a circle when it takes any entry as one in order" do
      ListedKeysWalk.walk(ListedKeysWalk::TrustingKeys)[ListedKeysWalk::Ending::Endless].should be > 1_000
    end

    it "gives each match of an index in order, and never calls it damaged" do
      cases = 0_u32
      ListedKeysWalk.each_order do |order, reverse|
        ListedKeysWalk::LISTS.each do |list|
          keys = ListedKeysWalk::Keys.of([list], order, reverse)
          (0..5).each do |size|
            Indexable.each_cartesian(Array.new(size, ListedKeysWalk::LETTERS)) do |letters|
              entries = letters.map_with_index { |letter, rowid| [letter, rowid.to_i64] of ListedKeysWalk::Value }
              entries.sort! { |left, right| reverse ? order.compare(right, left) : order.compare(left, right) }
              ending, given = ListedKeysWalk.search(keys, order, entries) do |key|
                entries.index { |entry| (order.compare(entry, key) * (reverse ? -1 : 1)) >= 0 } || entries.size
              end
              matches = entries.each_index.select do |place|
                list.any? { |value| order.compare(entries[place], [value]) == 0 }
              end
              {ending, given}.should eq({ListedKeysWalk::Ending::Done, matches.to_a})
              cases += 1
            end
          end
        end
      end
      cases.should eq(8 * 6 * 364)
    end

    it "compares each column of the key, the first ones first" do
      keys = ListedKeysWalk.two_columns
      keys.first_key([1_i64] of ListedKeysWalk::Value).should eq([1, 7])
      keys.key_after([1_i64, 6_i64] of ListedKeysWalk::Value).should eq([1, 5])
      keys.key_after([2_i64, 9_i64] of ListedKeysWalk::Value).should eq([2, 7])
    end

    it "starts the later columns at their first value for the next value of a column" do
      keys = ListedKeysWalk.two_columns
      keys.first_key([1_i64, 5_i64] of ListedKeysWalk::Value).should eq([1, 5])
      keys.key_after([1_i64, 4_i64] of ListedKeysWalk::Value).should eq([2, 7])
    end

    it "compares each column with its own collation" do
      order = ListedKeysWalk::Query::IndexOrder.new([ListedKeysWalk::Core::Collation::NoCase, ListedKeysWalk::Core::Collation::Binary], [false, false])
      keys = ListedKeysWalk::Keys.of([["a"] of ListedKeysWalk::Value, [1_i64, 2_i64] of ListedKeysWalk::Value], order, false)
      keys.first_key([] of ListedKeysWalk::Value).should eq(["a", 1])
      keys.key_after(["A", 2_i64] of ListedKeysWalk::Value).should eq(["a", 2])
    end

    context "at the boundary: an entry with the values of the last key" do
      it "gives the same key" do
        keys = ListedKeysWalk.two_columns
        keys.first_key([1_i64] of ListedKeysWalk::Value).should eq([1, 7])
        keys.key_after([1_i64, 7_i64] of ListedKeysWalk::Value).should eq([1, 7])
      end
    end

    context "just past the boundary: an entry before the last key" do
      it "raises, also where only the second column differs" do
        # The second column lies descending, so 8 comes before 7.
        { {1_i64, 8_i64}, {0_i64, 7_i64} }.each do |entry|
          keys = ListedKeysWalk.two_columns
          keys.first_key([1_i64] of ListedKeysWalk::Value).should eq([1, 7])
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, "database disk image is malformed: an index entry lies before the key that a search asked for") do
            keys.key_after([entry[0], entry[1]] of ListedKeysWalk::Value)
          end
        end
      end
    end
  end

  describe "#size" do
    it "counts each combination of two values for each of two columns" do
      ListedKeysWalk.two_columns.size.should eq(4)
    end

    order = ListedKeysWalk::Query::IndexOrder.new([ListedKeysWalk::Core::Collation::Binary, ListedKeysWalk::Core::Collation::Binary], [false, false])

    context "at the boundary: a column with one value, given twice" do
      it "counts that value once" do
        ListedKeysWalk::Keys.of([[1_i64, 1_i64] of ListedKeysWalk::Value, [5_i64, 7_i64] of ListedKeysWalk::Value], order, false).size.should eq(2)
      end
    end

    context "just past the boundary: a column without a value" do
      it "counts no key" do
        keys = ListedKeysWalk::Keys.of([[1_i64] of ListedKeysWalk::Value, [nil] of ListedKeysWalk::Value], order, false)
        keys.size.should eq(0)
        keys.first_key([] of ListedKeysWalk::Value).should be_nil
      end
    end
  end

  describe "#first_key" do
    it "gives no key where a column has no value" do
      order = ListedKeysWalk::Query::IndexOrder.new([ListedKeysWalk::Core::Collation::Binary, ListedKeysWalk::Core::Collation::Binary], [false, false])
      keys = ListedKeysWalk::Keys.of([[1_i64] of ListedKeysWalk::Value, [nil] of ListedKeysWalk::Value], order, false)
      keys.first_key([] of ListedKeysWalk::Value).should be_nil
    end

    it "starts afresh with each call, as after a write" do
      keys = ListedKeysWalk.two_columns
      keys.first_key([2_i64] of ListedKeysWalk::Value).should eq([2, 7])
      keys.first_key([] of ListedKeysWalk::Value).should eq([1, 7])
      keys.key_after([1_i64, 7_i64] of ListedKeysWalk::Value).should eq([1, 7])
    end

    context "at the boundary: the place of the last key" do
      it "gives that key, or none when it is passed over" do
        keys = ListedKeysWalk.two_columns
        keys.first_key([2_i64, 5_i64] of ListedKeysWalk::Value).should eq([2, 5])
        keys.first_key([2_i64, 5_i64] of ListedKeysWalk::Value, strict: true).should be_nil
      end
    end

    context "just past the boundary: a place behind the last key" do
      it "gives no key" do
        keys = ListedKeysWalk.two_columns
        keys.first_key([2_i64, 4_i64] of ListedKeysWalk::Value).should be_nil
        keys.first_key([3_i64] of ListedKeysWalk::Value).should be_nil
        keys.first_key([2_i64, 5_i64] of ListedKeysWalk::Value).should_not be_nil
      end
    end
  end
end
