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
      error = expect_raises(ArgumentError, message) { Selection.decide(columns, keys, BIND_LIMIT, reserved, TUPLE_LIMIT) }
      error.message.should eq(message), KEY_RULE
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

describe Grant::Counters::KeySelection do
  it "selects only complete non-nil composite keys in declaration order within both limits" do
    CounterKeyWalk.run.should eq(CounterKeyWalk::MAX_STEPS)
  end

  it "reserves the last two free binds for one key and refuses one fewer" do
    columns = ["shop_id", "code"]
    keys = [{1, "a"}]
    [32_766_u16, 32_767_u16, 65_535_u16].each do |limit|
      Grant::Counters::KeySelection.decide(columns, keys, limit, limit.to_u64 - 2, 1_u32).batch_size.should eq(1)
      message = "Counter update cannot fit one key (shop_id, code) in #{limit} binds"
      expect_raises(ArgumentError, message) do
        Grant::Counters::KeySelection.decide(columns, keys, limit, limit.to_u64 - 1, 1_u32)
      end
    end
  end
end
