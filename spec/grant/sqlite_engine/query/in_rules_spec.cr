require "spec"
require "../../../support/sqlite_engine/prepared_statement_scenarios"

private alias Rules = Grant::SQLiteEngine::Query::InRules
private alias Affinity = Grant::SQLiteEngine::Query::ExpressionAffinity

# Each bit is one Boolean fact, in argument order, low bit first. The
# accepted masks below are truth tables independent of the implementation.
describe Rules do
  it Rules::CONSTANT do
    Rules::Node.values.each do |node|
      8_u8.times do |facts|
        expected = case node
                   in .fixed?     then true
                   in .dependent? then false
                   in .operator?  then facts.in?(1, 3, 5, 7)
                   in .call?      then facts == 3
                   end
        Rules.constant?(node, facts.bit(0) == 1, facts.bit(1) == 1, facts.bit(2) == 1).should eq(expected), "#{node}: #{facts}"
      end
    end
  end

  it Rules::SEEK do
    Affinity.values.each do |affinity|
      Affinity.values.each do |column|
        compatible = case affinity
                     in .none?, .blob?                           then true
                     in .text?                                   then column.text?
                     in .numeric?, .integer?, .real?, .flex_num? then column.in?(Affinity::Numeric, Affinity::Integer, Affinity::Real, Affinity::FlexNum)
                     end
        32_u8.times do |facts|
          # 14 and 30 are rowid matches. 22 needs a compatible column.
          expected = facts.in?(14, 30) || (facts == 22 && compatible)
          Rules.fixes_key?(facts.bit(0) == 1, facts.bit(1) == 1, facts.bit(2) == 1, facts.bit(3) == 1,
            facts.bit(4) == 1, affinity, column).should eq(expected), "#{affinity} on #{column}: #{facts}"
        end
      end
    end
  end

  it Rules::LOOKUP do
    16_u8.times do |facts|
      Rules.lookup?(facts.bit(0) == 1, facts.bit(1) == 1, facts.bit(2) == 1, facts.bit(3) == 1).should eq(facts == 1), "paths: #{facts}"
    end
  end

  it Rules::RESTART do
    8_u8.times do |facts|
      Rules.reusable?(facts.bit(0) == 1, facts.bit(1) == 1, facts.bit(2) == 1).should eq(facts.in?(1, 7)), "restart: #{facts}"
    end
  end
end
