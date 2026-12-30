require "../../spec_helper"

# A small statement has thirteen binds and room for at most three tuples.
# Start with one counter, then add a tenant and a timestamp independently.
private module CounterKeyWalk
  alias Selection = Grant::Counters::KeySelection
  BIND_LIMIT  =   13_u16
  TUPLE_LIMIT =    3_u32
  MAX_STEPS   = 1680_u16
  KEY_RULE    = "Only complete non-nil composite keys select rows"
  ORDER_RULE  = "Every pair stays together in declaration order"
  SPLIT_RULE  = "Each statement holds as many whole keys as its free binds allow"

  # Solve by trying each possible batch, independently of the division in Grant.
  def self.check(columns : Array(String), keys : Array(Tuple), missing : UInt8, reserved : UInt64) : Nil
    if !keys.empty? && (columns.size == 1 || keys.first.size != columns.size || missing > 0)
      message = "Expected a complete counter key (#{columns.join(", ")}) with one non-nil value per column"
      begin
        Selection.decide(columns, keys, BIND_LIMIT, reserved, TUPLE_LIMIT)
        fail KEY_RULE
      rescue error : ArgumentError
        error.message.should eq(message), KEY_RULE
      end
      return
    end

    result = Selection.decide(columns, keys, BIND_LIMIT, reserved, TUPLE_LIMIT)
    result.columns.should eq(columns), ORDER_RULE
    result.values.should eq(keys.map(&.to_a)), ORDER_RULE
    expected = 0_u16
    (1_u16..TUPLE_LIMIT.to_u16).each do |candidate|
      expected = candidate if reserved + candidate * columns.size <= BIND_LIMIT
    end
    result.batch_size.should eq(expected), SPLIT_RULE
  end

  def self.run : UInt16
    steps = 0_u16
    (1_u8..4_u8).each do |width|
      columns = ["a", "b", "c", "d"].first(width)
      {% for size in 0..5 %}
        (0_u8..{{ size }}.to_u8).each do |missing|
          (0_u8..4_u8).each do |length|
            keys = Array.new(length) do |row|
              Tuple.new(
                {% for index in 0...size %}
                  missing == {{ index + 1 }} ? nil : row.to_i64 * 10 + {{ index }},
                {% end %}
              )
            end
            [false, true].each do |scoped|
              [false, true].each do |touch|
                steps += 1
                raise "Counter key walk exceeded 1680 steps" if steps > MAX_STEPS
                raise "Counter key walk exceeded 2 GB" if GC.stats.heap_size > 2_000_000_000_u64
                check(columns, keys, missing, 1_u64 + (scoped ? 1 : 0) + (touch ? 1 : 0))
              end
            end
          end
        end
      {% end %}
    end
    steps
  end
end

describe "Grant::Counters::KeySelection.decide" do
  describe ".decide" do
    it "selects only complete non-nil composite keys in declaration order within both limits" do
      CounterKeyWalk.run.should eq(CounterKeyWalk::MAX_STEPS)
    end

    it "caps PostgreSQL row lists while honoring smaller limits" do
      [999_u32, 1000_u32, 1001_u32].each do |limit|
        [false, true].each do |postgres|
          result = Grant::Counters::KeySelection.decide(["shop_id", "code"], [{1, "a"}], 32_767_u16, 2_u64, limit, postgres: postgres)
          result.batch_size.should eq(postgres && limit > 1000 ? 1000 : limit)
        end
      end
    end

    context "at the boundary of one key" do
      it "reserves the last two free binds for one key" do
        [32_766_u16, 32_767_u16, 65_535_u16].each do |limit|
          result = Grant::Counters::KeySelection.decide(["shop_id", "code"], [{1, "a"}], limit, limit.to_u64 - 2, 1_u32)
          result.batch_size.should eq(1)
        end
      end
    end

    context "just past the boundary of one key" do
      it "refuses one free bind or an exhausted budget" do
        [32_766_u16, 32_767_u16, 65_535_u16].each do |limit|
          message = "Counter update cannot fit one key (shop_id, code) in #{limit} binds"
          [limit.to_u64 - 1, limit.to_u64, UInt64::MAX].each do |reserved|
            expect_raises(ArgumentError, message) do
              Grant::Counters::KeySelection.decide(["shop_id", "code"], [{1, "a"}], limit, reserved, 1_u32)
            end
          end
        end
      end

      it "refuses a key without columns and a limit of zero keys" do
        keys = [] of Tuple(Int32, String)
        expect_raises(ArgumentError, "A counter key needs at least one column") do
          Grant::Counters::KeySelection.decide([] of String, keys, 13_u16, 1_u64, 1_u32)
        end
        expect_raises(ArgumentError, "A counter update needs a limit of at least one key") do
          Grant::Counters::KeySelection.decide(["shop_id", "code"], keys, 13_u16, 1_u64, 0_u32)
        end
      end
    end
  end

  describe ".incomplete_key" do
    it "names every column in the required order" do
      error = Grant::Counters::KeySelection.incomplete_key(["shop_id", "code", "part"])
      error.message.should eq("Expected a complete counter key (shop_id, code, part) with one non-nil value per column")
    end

    context "at the boundary of two columns" do
      it "names the smallest composite key" do
        error = Grant::Counters::KeySelection.incomplete_key(["shop_id", "code"])
        error.message.should eq("Expected a complete counter key (shop_id, code) with one non-nil value per column")
      end
    end

    context "just past the boundary of a single column" do
      it "names the primary column when a tuple is given to a single-key model" do
        message = "Expected a complete counter key (id) with one non-nil value per column"
        expect_raises(ArgumentError, message) do
          Grant::Counters::KeySelection.decide(["id"], [{1}], 13_u16, 1_u64, 1_u32)
        end
      end
    end
  end
end
