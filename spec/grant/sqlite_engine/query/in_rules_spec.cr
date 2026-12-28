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

  it Rules::COROUTINE do
    8_u8.times do |facts|
      Rules.coroutine?(facts.bit(0) == 1, facts.bit(1) == 1, facts.bit(2) == 1).should eq(facts.in?(5, 6, 7)), "VALUES: #{facts}"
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

# Walk every ordered subset of the two registration events and two schema
# changes. Each branch starts with a new connection because registration
# lasts for the connection's lifetime. Compare the kept statement to a fresh
# prepare after each event, before continuing down the branch.
private def walk_registrations(list_of_events : Array(String), remaining : Array(String)) : UInt8
  pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
  database = Grant::SQLiteEngine::Database.new(pager)
  begin
    session = Grant::SQLiteEngine::Query::Session.new(database)
    session.prepare("CREATE TABLE t(k TEXT)").step.should be_false
    session.prepare("INSERT INTO t VALUES ('a'), ('A')").step.should be_false
    session.prepare("CREATE INDEX old_key ON t(k)").step.should be_false
    sql = "SELECT count(*), 'a' LIKE 'A' FROM t WHERE k IN (char(?1 + 0 * ('a' LIKE 'A')) COLLATE NOCASE)"
    saved = session.prepare(sql)
    saved.bind(1, 97_i64)
    ([""] + list_of_events).each do |event|
      session.prepare(event).step.should be_false unless event.empty?
      fresh = session.prepare(sql)
      fresh.bind(1, 97_i64)
      saved.step.should be_true
      fresh.step.should be_true
      saved.row.should eq(fresh.row), "#{Rules::RESTART} #{list_of_events}"
      saved.step.should be_false
      fresh.step.should be_false
      saved.reset
    end
  ensure
    database.close
  end
  visited = 1_u8
  remaining.each do |event|
    visited += walk_registrations(list_of_events + [event], remaining - [event])
  end
  visited
end

describe Rules do
  it "a kept membership agrees with a fresh prepare across every LIKE and index change order" do
    events = ["PRAGMA case_sensitive_like = ON", "PRAGMA case_sensitive_like = OFF", "CREATE INDEX new_key ON t(k)", "DROP INDEX old_key"]
    walk_registrations([] of String, events).should eq(65_u8)
  end
end
