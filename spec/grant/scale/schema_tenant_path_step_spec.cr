require "../../spec_helper"

private alias Moment = Grant::SchemaTenant::PathMoment
private alias Facts = Grant::SchemaTenant::PathFacts
private alias Step = Grant::SchemaTenant::PathStep
private alias Decision = Proc(Moment, Facts, Step)

private DEFAULT            = "default"
private NESTED_BLOCKS      = 2_u8
private TRANSACTION_LEVELS = 3_u8

# The facts: one connection as PostgreSQL and Grant see it.
private record Situation,
  # The server's search_path now, and at each BEGIN and SAVEPOINT that is still
  # open. A rollback brings that one back.
  path : String = DEFAULT,
  list_of_saved_paths : Array(String) = [] of String,
  # The tenant blocks that use the connection, the outer one first.
  list_of_blocks : Array(String) = [] of String,
  # Who gives the connection back: `with_connection`, a transaction handle that
  # began outside every block, or otherwise the outer block.
  shared : Bool = false,
  owned_by_a_handle : Bool = false,
  marked : Bool = false,
  # SQL text began the transaction, so it has no handle.
  left_open : Bool = false,
  # The path at a `SAVEPOINT` sent as SQL text, and whether a `ROLLBACK TO` it sent
  # as text brought the path of now. Grant reads neither of them.
  path_at_a_text_savepoint : String? = nil,
  path_by_text : Bool = false,
  pooled : Bool = true,
  closed : Bool = false do
  def transaction_open? : Bool
    left_open || !list_of_saved_paths.empty?
  end

  def used_by_a_block? : Bool
    !list_of_blocks.empty?
  end
end

# The rules, for the situation before and after each move.
private RULES = {
  "A connection in the pool has no open transaction, and no block uses it." => ->(_before : Situation, after : Situation) : Bool {
    after.closed || !after.pooled || !(after.transaction_open? || after.used_by_a_block?)
  },
  "In a tenant's block the connection has the path of that block, unless SQL text took it back." => ->(_before : Situation, after : Situation) : Bool {
    after.closed || !after.used_by_a_block? || after.path_by_text || after.path == after.list_of_blocks.last
  },
  "Outside every block the connection has the default path, unless SQL text took it back." => ->(_before : Situation, after : Situation) : Bool {
    after.closed || after.used_by_a_block? || after.path_by_text || after.path == DEFAULT
  },
  "A connection in the pool has the default path." => ->(_before : Situation, after : Situation) : Bool {
    after.closed || !after.pooled || after.path == DEFAULT
  },
  "A transaction ends in every place but a block that would lose its connection." => ->(before : Situation, after : Situation) : Bool {
    before != after || (before.owned_by_a_handle && before.used_by_a_block?)
  },
  "A connection is closed only when SQL text left a transaction open on it." => ->(before : Situation, after : Situation) : Bool {
    !after.closed || before.left_open
  },
}

# A move broke a rule. The message has the rule and the road to it.
private class BrokenRule < Exception
end

# Makes every allowed move from every situation it reaches, the shortest roads
# first, and asks *decision* wherever Grant asks `path_step`. With
# *block_undoes* a block that holds the connection rolls the transaction back that
# is still open at its end, as Grant does.
private class Walk
  getter count_of_situations = 0_u16
  getter count_of_moves = 0_u16
  getter set_of_steps = Set(Step).new

  def initialize(@decision : Decision, @block_undoes : Bool = true)
    start = Situation.new
    seen = Set{start}
    waiting = Deque{ {start, [] of String} }
    while entry = waiting.shift?
      before, road = entry
      @count_of_situations += 1
      moves_from(before).each do |name, after|
        @count_of_moves += 1
        if rule = RULES.each_key.find { |text| !RULES[text].call(before, after) }
          raise BrokenRule.new("#{rule} Road: #{(road + [name]).join(", ")}.")
        end
        waiting << {after, road + [name]} if seen.add?(after)
      end
    end
  end

  # The allowed moves.
  private def moves_from(now : Situation) : Array(Tuple(String, Situation))
    moves = [] of Tuple(String, Situation)
    return moves if now.closed

    moves << {"with_connection", now.copy_with(shared: true, pooled: false)} if now.pooled
    # Without a transaction, a block in `with_connection` takes another connection.
    if now.list_of_blocks.size < NESTED_BLOCKS && (now.pooled || now.used_by_a_block? || !now.list_of_saved_paths.empty?)
      {"acme", "beta"}.each do |schema|
        moves << {"open #{schema}", now.copy_with(path: schema, list_of_blocks: now.list_of_blocks + [schema], marked: true, path_by_text: false, pooled: false)}
      end
    end
    if !now.left_open && now.path_at_a_text_savepoint.nil? && now.list_of_saved_paths.size < TRANSACTION_LEVELS
      moves << {"begin", now.copy_with(list_of_saved_paths: now.list_of_saved_paths + [now.path], owned_by_a_handle: now.owned_by_a_handle || now.pooled, pooled: false)}
    end
    unless now.list_of_saved_paths.empty?
      innermost = now.list_of_saved_paths.size.to_u8 - 1
      moves << {"commit", commit(now, innermost)} << {"roll back", roll_back(now, innermost)}
      moves << {"roll back the whole transaction", roll_back(now, 0_u8)} if innermost > 0
    end
    moves.concat(moves_with_sql_text_from(now))
    moves << {"leave the block", leave_block(now)} if now.used_by_a_block?
    moves << {"leave with_connection", give_back(without_what_is_left_open(now))} if now.shared && !now.used_by_a_block?
    moves
  end

  # A connection without a mark has no tenant's path to give back.
  private def moves_with_sql_text_from(now : Situation) : Array(Tuple(String, Situation))
    moves = [] of Tuple(String, Situation)
    if path = now.path_at_a_text_savepoint
      moves << {"roll back to the savepoint with SQL text", now.copy_with(path: path, path_by_text: true)} unless path == now.path
    elsif now.marked && !now.list_of_saved_paths.empty?
      moves << {"savepoint with SQL text", now.copy_with(path_at_a_text_savepoint: now.path)}
    end
    moves << {"begin with SQL text", now.copy_with(left_open: true)} if now.marked && !now.pooled && !now.transaction_open?
    moves
  end

  private def step(now : Situation, moment : Moment, goes_back : Bool) : Step
    facts = Facts.new(used_by_a_block: now.used_by_a_block?, marked: now.marked, transaction_open: now.transaction_open?, goes_back: goes_back)
    @decision.call(moment, facts).tap { |step| @set_of_steps << step }
  end

  private def take(step : Step, now : Situation) : Situation
    case step
    in .leave?, .refuse?      then now
    in .set_the_blocks_path?  then now.copy_with(path: now.list_of_blocks.last, path_by_text: false)
    in .set_the_default_path? then now.copy_with(path: DEFAULT, marked: now.transaction_open?, path_by_text: false)
    in .close?                then now.copy_with(closed: true)
    end
  end

  private def refused?(now : Situation, level : UInt8) : Bool
    level == 0 && step(now, Moment::BeforeAnEnd, now.owned_by_a_handle).refuse?
  end

  private def commit(now : Situation, level : UInt8) : Situation
    return now if refused?(now, level)

    ended(now.copy_with(list_of_saved_paths: now.list_of_saved_paths.first(level), path_at_a_text_savepoint: nil))
  end

  # Also the end of a COMMIT that the server refuses.
  private def roll_back(now : Situation, level : UInt8) : Situation
    return now if refused?(now, level)

    undone = now.copy_with(path: now.list_of_saved_paths[level], list_of_saved_paths: now.list_of_saved_paths.first(level), path_at_a_text_savepoint: nil, path_by_text: false)
    ended(take(step(undone, Moment::AfterARollback, level == 0 && now.owned_by_a_handle), undone))
  end

  private def ended(now : Situation) : Situation
    now.owned_by_a_handle && now.list_of_saved_paths.empty? ? give_back(now) : now
  end

  private def leave_block(now : Situation) : Situation
    outer = now.list_of_blocks[0...-1]
    return now.copy_with(path: outer.last, list_of_blocks: outer, path_by_text: false) unless outer.empty?

    holds_the_connection = !now.shared && !now.owned_by_a_handle
    now = without_what_is_left_open(now) if holds_the_connection && @block_undoes
    left = now.copy_with(path: DEFAULT, list_of_blocks: outer, marked: now.transaction_open?, path_by_text: false)
    return left.copy_with(closed: true) if left.left_open

    holds_the_connection ? give_back(left) : left
  end

  private def without_what_is_left_open(now : Situation) : Situation
    now.list_of_saved_paths.empty? ? now : roll_back(now, 0_u8)
  end

  private def give_back(now : Situation) : Situation
    take(step(now, Moment::BackToThePool, true), now).copy_with(shared: false, owned_by_a_handle: false, pooled: true)
  end
end

# `path_step` with another answer wherever *wrong* gives one.
private def walk_with_wrong_answer(&wrong : Moment, Facts -> Step?) : Walk
  Walk.new(Decision.new { |moment, facts| wrong.call(moment, facts) || Grant::SchemaTenant.path_step(moment, facts) })
end

describe Grant::SchemaTenant do
  describe ".path_step" do
    it "keeps every rule in every situation" do
      walk = Walk.new(Decision.new { |moment, facts| Grant::SchemaTenant.path_step(moment, facts) })
      walk.set_of_steps.should eq(Step.values.to_set)
      {walk.count_of_situations, walk.count_of_moves}.should eq({3051_u16, 16317_u16})
    end

    context "at the boundary, a transaction that owns the connection of a block" do
      it "refuses the end in the block and no other end" do
        { {true, true}, {true, false}, {false, true}, {false, false} }.each do |used_by_a_block, goes_back|
          facts = Facts.new(used_by_a_block: used_by_a_block, marked: true, transaction_open: true, goes_back: goes_back)
          expected = used_by_a_block && goes_back ? Step::Refuse : Step::Leave
          Grant::SchemaTenant.path_step(Moment::BeforeAnEnd, facts).should eq(expected)
        end
      end
    end

    context "just past the boundary, with one wrong answer" do
      it "is caught when a rollback leaves the path alone" do
        expect_raises(BrokenRule, "In a tenant's block the connection has the path of that block, unless SQL text took it back. Road: with_connection, begin, open acme, roll back.") do
          walk_with_wrong_answer { |moment, _facts| Step::Leave if moment.after_a_rollback? }
        end
      end

      it "is caught when a connection goes back to the pool with its path" do
        expect_raises(BrokenRule, "A connection in the pool has the default path. Road: begin, open acme, savepoint with SQL text, leave the block, roll back to the savepoint with SQL text, commit.") do
          walk_with_wrong_answer { |moment, _facts| Step::Leave if moment.back_to_the_pool? }
        end
      end

      it "is caught when a transaction gives the connection of a block back" do
        expect_raises(BrokenRule, "A connection in the pool has no open transaction, and no block uses it. Road: begin, open acme, commit.") do
          walk_with_wrong_answer { |moment, _facts| Step::Leave if moment.before_an_end? }
        end
      end

      it "is caught when it refuses every end in a block" do
        expect_raises(BrokenRule, "A transaction ends in every place but a block that would lose its connection. Road: open acme, begin, commit.") do
          walk_with_wrong_answer { |moment, facts| Step::Refuse if moment.before_an_end? && facts.used_by_a_block }
        end
      end

      it "is caught when it closes every connection of a block" do
        expect_raises(BrokenRule, "A connection is closed only when SQL text left a transaction open on it. Road: begin, open acme, leave the block, commit.") do
          walk_with_wrong_answer { |moment, facts| Step::Close if moment.back_to_the_pool? && facts.marked }
        end
      end

      it "is caught when it keeps a connection on which SQL text left a transaction open" do
        expect_raises(BrokenRule, "A connection in the pool has no open transaction, and no block uses it. Road: with_connection, begin, open acme, leave the block, commit, begin with SQL text, leave with_connection.") do
          walk_with_wrong_answer { |moment, facts| Step::SetTheDefaultPath if moment.back_to_the_pool? && facts.transaction_open }
        end
      end
    end

    context "just past the boundary, when the block does not undo what is left open" do
      it "is caught at the first block that ends before its transaction" do
        expect_raises(BrokenRule, "A connection is closed only when SQL text left a transaction open on it. Road: open acme, begin, leave the block.") do
          Walk.new(Decision.new { |moment, facts| Grant::SchemaTenant.path_step(moment, facts) }, block_undoes: false)
        end
      end
    end
  end
end
