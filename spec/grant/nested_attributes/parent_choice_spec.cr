require "../../spec_helper"

describe Grant::NestedAttributes::ParentChoice do
  describe ".saved" do
    it "keeps a later stage across rollback and restores the link once" do
      original = Chat.new
      first = Chat.new
      second = Chat.new
      choice = Grant::NestedAttributes::ParentChoice(Chat).new(original)
      restored = [] of Chat
      Chat.transaction do
        state = Grant::Transaction.current_state_for?(Chat.transaction_adapter).should_not be_nil
        before = state.pending_callbacks.size.to_u32
        choice.stage(first)
        Grant::NestedAttributes::ParentChoice(Chat).saved(choice, first, state, state) { restored << first }
        state.pending_callbacks.size.to_u32.should eq(before + 1_u32)
        choice.stage(second)
        choice.target.should be(original)
        restored.should be_empty
        raise Grant::Transaction::Rollback.new
      end
      restored.size.should eq(1)
      restored.first.should be(first)
      choice.staged.should be(second)
      choice.cancel.should be(original)
      choice.staged.should be_nil
    end

    context "at the boundary of the parent commit" do
      it "promotes a released write only when its enclosing transaction commits" do
        choice = Grant::NestedAttributes::ParentChoice(Chat).new(nil)
        first = choice.stage(Chat.new)
        Chat.transaction do
          Chat.transaction(requires_new: true) do
            state = Grant::Transaction.current_state_for?(Chat.transaction_adapter).should_not be_nil
            Grant::NestedAttributes::ParentChoice(Chat).saved(choice, first, state, state) { }
          end
          choice.target.should be_nil
          choice.stage(Chat.new)
        end
        choice.cancel.should be(first)
      end
    end

    context "just past the boundary of the current submission" do
      it "leaves a superseded write and a missing parent out of the target" do
        choice = Grant::NestedAttributes::ParentChoice(Chat).new(nil)
        first = choice.stage(Chat.new)
        second = choice.stage(Chat.new)
        Grant::NestedAttributes::ParentChoice(Chat).saved(choice, first, nil, nil) { }
        Grant::NestedAttributes::ParentChoice(Chat).saved(choice, nil, nil, nil) { }
        choice.target.should be_nil
        choice.staged.should be(second)
        choice.cancel.should be_nil
      end
    end
  end
end
