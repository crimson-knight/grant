require "../../spec_helper"

describe Grant::NestedAttributes::Entry do
  describe ".submission" do
    context "at the boundary of an empty replacement" do
      it "replaces all entries with none" do
        Grant::NestedAttributes::Entry.submission([] of Hash(String, Grant::Columns::Type)).should be_empty
      end
    end

    context "just past the boundary of the last field" do
      it "assigns consecutive positions only to the given fields" do
        fields = {"id" => 1_i64} of String => Grant::Columns::Type
        list = Grant::NestedAttributes::Entry.submission([fields, fields])
        list.map(&.position).should eq([0_u32, 1_u32])
        list[2]?.should be_nil
      end
    end

    it "matches a fresh submission for every ordered subset of four IDs and replacement" do
      ids = [1_i64, 2_i64, 3_i64, 4_i64]
      forms = [] of Array(Hash(String, Grant::Columns::Type))
      (0_u8..4_u8).each do |length|
        # The iterator decrements its index past zero, even for the empty form.
        ids.each_permutation(length.to_i) do |order|
          forms << order.map { |id| {"id" => id, "title" => "Title #{id}"} of String => Grant::Columns::Type }
        end
      end
      forms.size.should eq(65)
      forms.each do |before|
        forms.each do |after|
          undo = [] of Proc(Nil)
          old = Grant::NestedAttributes::Entry.submission(before)
          old.map(&.pending_copy).should eq(before)
          old.each(&.mark_stored(undo))
          old.compact_map(&.pending_copy).should be_empty
          current = Grant::NestedAttributes::Entry.submission(after)
          current.map(&.pending_copy).should eq(after)
          undo.reverse_each(&.call)
          old.map(&.pending_copy).should eq(before)
          current.map(&.pending_copy).should eq(after)
        end
      end
    end

    it "replaces the id while an old write can still roll back" do
      actions = [] of Proc(Nil)
      first = Grant::NestedAttributes::Entry.submission([{"id" => 1_i64} of String => Grant::Columns::Type])
      first.first.mark_stored(actions)
      second = Grant::NestedAttributes::Entry.submission([{"id" => 2_i64} of String => Grant::Columns::Type])
      second.first.stored?.should be_false
      second.first.mark_stored(nil)
      actions.reverse_each(&.call)
      first.first.stored?.should be_false
      second.first.stored?.should be_true
      second.first.attributes["id"].should eq(2_i64)
    end
  end

  describe ".continued" do
    # The entries of *lists of fields*, each stored under the key given for it.
    stored = ->(rows : Array(String?), undo : Array(Proc(Nil))) do
      fields = rows.map { |row| {"title" => "Old #{row}", "page" => 1_i64} of String => Grant::Columns::Type }
      Grant::NestedAttributes::Entry.submission(fields).each_with_index do |entry, position|
        entry.row = rows[position]
        entry.mark_stored(undo)
      end
    end
    edits = ->(ids : Array(Grant::Columns::Type)) do
      list = Grant::NestedAttributes::Entry.submission(ids.map { |id| {"id" => id, "title" => "New"} of String => Grant::Columns::Type })
      list.each(&.aim(update_only: false, one_child: false))
    end

    it "gives nil when the newer list is empty or edits no child of the stored one" do
      list = stored.call(["1", nil], [] of Proc(Nil))
      {[] of Grant::Columns::Type, [2_i64] of Grant::Columns::Type, [nil, ""] of Grant::Columns::Type}.each do |ids|
        Grant::NestedAttributes::Entry.continued(list, edits.call(ids)).should be_nil
      end
      Grant::NestedAttributes::Entry.continued([] of Grant::NestedAttributes::Entry, edits.call([1_i64] of Grant::Columns::Type)).should be_nil
    end

    it "puts an edit in the place of its child, a new child last, and numbers them anew" do
      undo = [] of Proc(Nil)
      newer = edits.call([nil, "2"] of Grant::Columns::Type)
      list = Grant::NestedAttributes::Entry.continued(stored.call(["1", "2"], undo), newer).should_not be_nil
      list.map(&.position).should eq([0_u32, 1_u32, 2_u32])
      # The marks go after the lists are joined, and the fields follow them.
      list[1].continues?.should be_false
      list[1].attributes.should eq({"id" => "2", "title" => "New"})
      undo.reverse_each(&.call)
      list[1].continues?.should be_true
      list.map(&.attributes).should eq([{"title" => "Old 1", "page" => 1_i64}, {"title" => "New", "page" => 1_i64}, {"id" => nil, "title" => "New"}])
    end

    it "leaves an edit as it is while the row of its child stays" do
      list = Grant::NestedAttributes::Entry.continued(stored.call(["1"], [] of Proc(Nil)), edits.call([1_i64] of Grant::Columns::Type)).should_not be_nil
      list.map(&.pending_copy).should eq([{"id" => 1_i64, "title" => "New"}])
      list.first.continues?.should be_false
    end
  end

  describe ".finished?" do
    context "at the boundary of an empty association" do
      it "has nothing to write" do
        Grant::NestedAttributes::Entry.finished?({"articles" => [] of Grant::NestedAttributes::Entry}).should be_true
      end
    end

    context "just past the boundary of a complete submission" do
      it "keeps a single replacement pending" do
        fields = [{"title" => "Lead"} of String => Grant::Columns::Type]
        submission = {"articles" => Grant::NestedAttributes::Entry.submission(fields)}
        submission["articles"].first.mark_stored(nil)
        Grant::NestedAttributes::Entry.finished?(submission).should be_true
        submission["articles"] = Grant::NestedAttributes::Entry.submission(fields)
        Grant::NestedAttributes::Entry.finished?(submission).should be_false
      end
    end

    it "finishes at the last write and reopens only the rolled back entry" do
      actions = [] of Proc(Nil)
      submission = {} of String => Array(Grant::NestedAttributes::Entry)
      Grant::NestedAttributes::Entry.finished?(submission).should be_true
      fields = [{"title" => "Lead"} of String => Grant::Columns::Type]
      submission["articles"] = Grant::NestedAttributes::Entry.submission(fields)
      submission["cover"] = Grant::NestedAttributes::Entry.submission(fields)
      submission["articles"].first.mark_stored(nil)
      Grant::NestedAttributes::Entry.finished?(submission).should be_false
      submission["cover"].first.mark_stored(actions)
      Grant::NestedAttributes::Entry.finished?(submission).should be_true
      actions.reverse_each(&.call)
      Grant::NestedAttributes::Entry.finished?(submission).should be_false
      submission["articles"].first.stored?.should be_true
      submission["cover"].first.stored?.should be_false
    end
  end

  describe "#mark_stored" do
    it "records one rollback action for a successful write" do
      entry = Grant::NestedAttributes::Entry.new(({"title" => "Lead"} of String => Grant::Columns::Type), 0_u32)
      Chat.transaction do
        state = Grant::Transaction.current_state_for?(Chat.transaction_adapter)
        raise "missing transaction" unless state
        before = state.list_of_record_rollback_actions.size.to_u32
        entry.stored?.should be_false
        entry.mark_stored(state.list_of_record_rollback_actions)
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
          entry.mark_stored(Grant::Transaction.current_state_for?(Chat.transaction_adapter).try(&.list_of_record_rollback_actions))
        end
        entry.stored?.should be_true
        entry.position.should eq(UInt32::MAX)
      end
    end

    context "just past the boundary: position above UInt32::MAX" do
      it "rejects an overflowing position before any mark" do
        fields = {"title" => "Lead"} of String => Grant::Columns::Type
        error = expect_raises(OverflowError, "Arithmetic overflow") do
          Grant::NestedAttributes::Entry.new(fields, 4_294_967_296_i64.to_u32).mark_stored(nil)
        end
        error.message.should eq("Arithmetic overflow")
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
