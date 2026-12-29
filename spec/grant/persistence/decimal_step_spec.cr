require "../../spec_helper"

# Values and expected answers count hundredths of the last declared place in
# Int128. Only the call under test uses decimal arithmetic.
module DecimalStepWalk
  alias Step = Grant::Counters::DecimalStep

  SCALES  = {nil, -1, 0, 2, 4, 1000}
  STORED  = {nil, 0_i128, 40_i128, 100_i128, -100_i128, 101000_i128, 33333333333333300_i128, -33333333333333300_i128}
  EDITS   = {nil, 0_i128, 100_i128, -100_i128, 101000_i128, 33333333333333300_i128}
  AMOUNTS = {0_i128, 1_i128, -1_i128, 49_i128, -49_i128, 50_i128, -50_i128, 51_i128, -51_i128, 100_i128, -100_i128, 2000_i128}

  RULE_START  = "a pending edit is where the sum starts, else the stored value"
  RULE_ROUND  = "the sum is rounded once to the declared scale, half away from zero"
  RULE_EXACT  = "without a scale the sum stays exact"
  RULE_ALONE  = "without an edit the row adds the caller's amount"
  RULE_AGREES = "with an edit the row ends at what the record remembers"

  def self.decimal(parts : Int128, scale : Int32?) : BigDecimal
    BigDecimal.new(parts, (scale || 2) + 2)
  end

  def self.expected(parts : Int128, scale : Int32?) : Int128
    return parts unless scale
    units, rest = parts.abs.divmod(100)
    units += 1 if rest >= 50
    (parts < 0 ? -units : units) * 100
  end

  # Takes one step, checks it, and returns what the record remembers.
  def self.check(scale : Int32?, stored : Int128?, edited : Bool, edit : Int128?, amount : Int128) : Int128
    pending = edited ? Step::Edit.new(edit.try { |parts| decimal(parts, scale) }) : nil
    step = Step.decide(scale, stored.try { |parts| decimal(parts, scale) }, pending, decimal(amount, scale))
    sum = expected(((edited ? edit : stored) || 0_i128) + amount, scale)
    input = "scale #{scale.inspect}, stored #{stored.inspect}, edit #{edited ? edit.inspect : "none"}, amount #{amount}"
    step.remembered.should eq(decimal(sum, scale)), "#{RULE_START}; #{scale ? RULE_ROUND : RULE_EXACT}: #{input}"
    if edited
      row = decimal(stored || 0_i128, scale) + step.difference.should(be_a(BigDecimal))
      row.should eq(step.remembered), "#{RULE_AGREES}: #{input}"
    else
      step.difference.should be_nil, "#{RULE_ALONE}: #{input}"
    end
    sum
  end

  # Returns the number of steps walked at *scale*.
  def self.walk(scale : Int32?) : UInt16
    count = 0_u16
    STORED.each do |stored|
      AMOUNTS.each do |amount|
        starts = [{false, nil.as(Int128?)}]
        EDITS.each { |edit| starts << {true, edit} }
        starts.each do |edited, edit|
          sum = check(scale, stored, edited, edit, amount)
          AMOUNTS.each { |second| check(scale, sum, false, nil, second) }
          check(scale, sum, true, stored.try { |parts| expected(parts, scale) }, amount)
          count += AMOUNTS.size + 2
        end
      end
    end
    count
  end
end

describe Grant::Counters::DecimalStep do
  DecimalStepWalk::SCALES.each do |scale|
    it "walks every stored value, edit and amount, and the step after it, at scale #{scale.inspect}" do
      DecimalStepWalk.walk(scale).should eq(9408)
    end
  end

  context "at the boundary" do
    {0 => "20.00", 1000 => "20.40"}.each do |scale, sum|
      it "rounds the sum once at scale #{scale}, and adds the difference from the stored value" do
        edit = DecimalStepWalk::Step::Edit.new(BigDecimal.new("15.90"))
        step = DecimalStepWalk::Step.decide(scale, BigDecimal.new("10.10"), edit, BigDecimal.new("4.50"))
        step.remembered.should eq(BigDecimal.new(sum))
        step.difference.should eq(BigDecimal.new(sum) - BigDecimal.new("10.10"))
      end
    end
  end

  context "just past the boundary" do
    it "rounds to scale -1, which SQLite and MySQL columns do not have, as the setter does" do
      edit = DecimalStepWalk::Step::Edit.new(BigDecimal.new(20))
      step = DecimalStepWalk::Step.decide(-1, BigDecimal.new(10), edit, BigDecimal.new(4))
      step.remembered.should eq(BigDecimal.new(20))
      step.difference.should eq(BigDecimal.new(10))
    end
  end
end
