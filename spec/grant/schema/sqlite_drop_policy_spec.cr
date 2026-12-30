require "spec"
require "../../../src/grant/schema/sqlite_drop_policy"

# A move appends one of 40 key facts. Repetition includes two keys with
# the same action, and every ordering is visited at each depth.
private module DropWalk
  # The second name needs its quotation mark doubled. The labels are written out,
  # so the policy's own quoting is under test.
  LABELS  = {"a" => %("a"), %(b"c) => %("b""c")}
  TABLES  = LABELS.keys
  ACTIONS = ["CASCADE", "NO ACTION", "RESTRICT", "SET DEFAULT", "SET NULL"]
  alias Key = Grant::Schema::SqliteDropPolicy::Key
  STEPS = 262_564_u32
  BYTES = 2_147_483_648_u64
  RULE = "Only live external rows stop an enforced drop without permission, once per table and action in order"

  def self.limit(steps : UInt32, bytes : UInt64) : Nil
    raise ArgumentError.new("SQLite drop walk exceeded 262564 steps") if steps > STEPS
    raise ArgumentError.new("SQLite drop walk exceeded 2 GiB") if bytes > BYTES
  end

  # Build the expected list in display order. Ask a separate existence
  # question for each possible label, irrespective of the catalog order.
  def self.expected(enforced : Bool, allowed : Bool, keys : Array(Key)) : Array(String)
    labels = [] of String
    if enforced && !allowed
      TABLES.each do |table|
        ACTIONS.each do |action|
          if keys.any? { |key| key[:table] == table && key[:action] == action && key[:matches] && !key[:self_reference] }
            labels << "#{LABELS[table]} (ON DELETE #{action})"
          end
        end
      end
    end
    labels
  end

  def self.walk : UInt32
    facts = [] of Key
    bits = [false, true]
    TABLES.reverse_each do |table|
      ACTIONS.reverse_each do |action|
        bits.each do |self_reference|
          bits.each do |matches|
            facts << {table: table, action: action, self_reference: self_reference, matches: matches}
          end
        end
      end
    end

    steps = 0_u32
    bits.each do |enforced|
      bits.each do |allowed|
        policy = Grant::Schema::SqliteDropPolicy.new(enforced, allowed)
        [0_u8, 1_u8, 2_u8, 3_u8].each do |depth|
          facts.each_repeated_permutation(depth, reuse: true) do |keys|
            steps += 1_u32
            limit(steps, GC.stats.heap_size)
            wanted = expected(enforced, allowed, keys)
            got = policy.refusals(keys)
            unless got == wanted
              raise ArgumentError.new("#{RULE}. enforcement=#{enforced} permission=#{allowed} keys=#{keys} expected=#{wanted} actual=#{got}")
            end
          end
        end
      end
    end
    steps
  end
end

describe Grant::Schema::SqliteDropPolicy do
  describe "#refusals" do
    it "checks every ordered list of zero through three keys" do
      DropWalk.walk.should eq DropWalk::STEPS
    end

    context "at the boundary of the walk" do
      it "accepts the last step at the heap limit" do
        DropWalk.limit(DropWalk::STEPS, DropWalk::BYTES).should be_nil
      end
    end

    context "just past the boundary of the walk" do
      it "stops at the first excess step" do
        expect_raises(ArgumentError, "SQLite drop walk exceeded 262564 steps") { DropWalk.limit(262_565_u32, 0_u64) }
      end

      it "stops at the first excess byte" do
        expect_raises(ArgumentError, "SQLite drop walk exceeded 2 GiB") { DropWalk.limit(0_u32, 2_147_483_649_u64) }
      end
    end
  end
end
