require "../../spec_helper"

describe Grant::NestedAttributes::Entry do
  describe "#mark_stored" do
    it "records one rollback action for a successful write" do
      entry = Grant::NestedAttributes::Entry.new(({"title" => "Lead"} of String => Grant::Columns::Type), 0_u32)
      Chat.transaction do
        state = Grant::Transaction.current_state_for?(Chat.transaction_adapter)
        raise "missing transaction" unless state
        before = state.list_of_record_rollback_actions.size.to_u32
        entry.stored?.should be_false
        entry.mark_stored(state)
        entry.stored?.should be_true
        state.list_of_record_rollback_actions.size.to_u32.should eq(before + 1_u32)
        raise Grant::Transaction::Rollback.new
      end
      entry.stored?.should be_false
      entry.position.should eq(0_u32)
    end

    context "at the boundary: the transaction commits" do
      it "keeps the mark after the transaction ends" do
        entry = Grant::NestedAttributes::Entry.new(({"title" => "Lead"} of String => Grant::Columns::Type), UInt32::MAX)
        Chat.transaction do
          entry.mark_stored(Grant::Transaction.current_state_for?(Chat.transaction_adapter))
        end
        entry.stored?.should be_true
        entry.position.should eq(UInt32::MAX)
      end
    end

    context "just past the boundary: position above UInt32::MAX" do
      it "rejects an overflowing position before any mark" do
        fields = {"title" => "Lead"} of String => Grant::Columns::Type
        expect_raises(OverflowError, "Arithmetic overflow") do
          Grant::NestedAttributes::Entry.new(fields, 4_294_967_296_i64.to_u32).mark_stored(nil)
        end
      end
    end
  end

  describe "#assignable" do
    it "copies byte storage on input, read and assignment" do
      buffer = Bytes[1_u8, 2_u8]
      fields = {"body" => buffer} of String => Grant::Columns::Type
      entry = Grant::NestedAttributes::Entry.new(fields, 0_u32)
      buffer[0] = 3_u8
      {entry.assignable, entry.pending_copy.should_not(be_nil)}.each do |copy|
        bytes = copy["body"].should be_a(Bytes)
        bytes[1] = 4_u8
      end
      entry.assignable["body"].should eq(Bytes[1_u8, 2_u8])
    end

    context "at the boundary of the submitted data" do
      it "keeps an empty array and a nil field" do
        fields = {"tags" => [] of String, "description" => nil} of String => Grant::Columns::Type
        Grant::NestedAttributes::Entry.new(fields, 0_u32).assignable.should eq(fields)
      end
    end

    context "just past the boundary of assignable fields" do
      it "keeps id and destroy only in the submission" do
        fields = {"id" => 1_i64, "_destroy" => true} of String => Grant::Columns::Type
        entry = Grant::NestedAttributes::Entry.new(fields, 0_u32)
        entry.assignable.should be_empty
        entry.pending_copy.should eq(fields)
      end
    end
  end

  describe "#pending_copy" do
    it "keeps edits to one copy out of the next" do
      fields = {"title" => "Lead"} of String => Grant::Columns::Type
      entry = Grant::NestedAttributes::Entry.new(fields, 0_u32)
      copy = entry.pending_copy.should_not be_nil
      copy["title"] = "Edited"
      entry.pending_copy.should eq({"title" => "Lead"})
    end

    context "at the boundary: an empty entry" do
      it "returns the pending empty hash" do
        entry = Grant::NestedAttributes::Entry.new(({} of String => Grant::Columns::Type), 0_u32)
        entry.pending_copy.should eq({} of String => Grant::Columns::Type)
      end
    end

    context "just past the boundary: a successful write" do
      it "omits a stored entry" do
        entry = Grant::NestedAttributes::Entry.new(({"title" => "Lead"} of String => Grant::Columns::Type), 0_u32)
        entry.mark_stored(nil)
        entry.pending_copy.should be_nil
      end
    end
  end
end
