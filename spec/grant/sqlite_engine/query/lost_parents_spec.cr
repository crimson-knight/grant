require "spec"
require "../../../../src/grant/sqlite_engine"

private module LostParentsFixture
  alias Query = Grant::SQLiteEngine::Query

  # A session with a table c that has two foreign keys.
  def self.session : Query::Session
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    query = session.prepare("CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES p(a), y REFERENCES q(b))")
    while query.step
    end
    session
  end

  # Yields an empty list, a session, its table c and the foreign keys of x and y.
  def self.with_rows(& : Query::LostParents, Query::Session, Query::WriteTable, Query::ForeignKeyRule, Query::ForeignKeyRule ->) : Nil
    session = self.session
    table = session.write_table("c") || raise "no table c"
    x, y = table.list_of_foreign_keys
    yield Query::LostParents.new, session, table, x, y
  end

  # Row 1 waits, and row 2 is one no parent repairs.
  def self.key_rows : Query::LostParents::KeyRows
    rows = Query::LostParents::KeyRows.new
    rows.waiting << 1_i64
    rows.unrepaired << 2_i64
    rows
  end
end

describe Grant::SQLiteEngine::Query::LostParents do
  describe "#add" do
    it "remembers a row under its foreign key alone" do
      LostParentsFixture.with_rows do |lost, _, table, x|
        lost.add(table, x, 1_i64)
        lost.size.should eq(1)
        lost.includes?(table, x, 1_i64).should be_true
      end
    end

    context "at the boundary: the same row under both keys" do
      it "counts it for each" do
        LostParentsFixture.with_rows do |lost, _, table, x, y|
          lost.add(table, x, 1_i64)
          lost.add(table, y, 1_i64)
          lost.size.should eq(2)
        end
      end
    end

    context "just past the boundary: the same row under the same key again" do
      it "does not count it twice" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          2.times { lost.add(table, x, 1_i64) }
          lost.size.should_not eq(2)
        end
      end
    end
  end

  describe "#includes?" do
    it "compares the values of a PRIMARY KEY as numbers" do
      LostParentsFixture.with_rows do |lost, _, table, x|
        lost.add(table, x, [5_i64, "a"] of Grant::SQLiteEngine::Value)
        lost.includes?(table, x, [5.0, "a"] of Grant::SQLiteEngine::Value).should be_true
      end
    end

    context "at the boundary: a row that no parent repairs any more" do
      it "finds it too" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          lost.add(table, x, 1_i64)
          lost.leave_unrepaired(table, x)
          lost.includes?(table, x, 1_i64).should be_true
        end
      end
    end

    context "just past the boundary: text that differs in case, and another key" do
      it "does not find it" do
        LostParentsFixture.with_rows do |lost, _, table, x, y|
          lost.add(table, x, [5_i64, "a"] of Grant::SQLiteEngine::Value)
          lost.includes?(table, x, [5_i64, "A"] of Grant::SQLiteEngine::Value).should_not be_true
          lost.includes?(table, y, [5_i64, "a"] of Grant::SQLiteEngine::Value).should_not be_true
        end
      end
    end
  end

  describe "#remove" do
    it "forgets a row under one key" do
      LostParentsFixture.with_rows do |lost, _, table, x, y|
        lost.add(table, x, 1_i64)
        lost.add(table, y, 1_i64)
        lost.remove(table, x, 1_i64)
        lost.includes?(table, y, 1_i64).should be_true
        lost.size.should eq(1)
      end
    end

    context "at the boundary: a row that no parent repairs any more" do
      it "forgets it too" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          lost.add(table, x, 1_i64)
          lost.leave_unrepaired(table, x)
          lost.remove(table, x, 1_i64)
          lost.empty?.should be_true
        end
      end
    end

    context "just past the boundary: a row that is not remembered" do
      it "changes nothing" do
        LostParentsFixture.with_rows do |lost, _, table, x, y|
          lost.add(table, x, 1_i64)
          lost.add(table, y, 1_i64)
          lost.remove(table, x, 2_i64)
          lost.empty?.should_not be_true
        end
      end
    end
  end

  describe "#remove_row" do
    it "forgets a row under every key" do
      LostParentsFixture.with_rows do |lost, _, table, x, y|
        lost.add(table, x, 1_i64)
        lost.add(table, y, 1_i64)
        lost.remove_row(table, 1_i64)
        lost.empty?.should be_true
      end
    end

    context "at the boundary: nothing is remembered" do
      it "changes nothing" do
        LostParentsFixture.with_rows do |lost, _, table|
          lost.remove_row(table, 1_i64)
          lost.empty?.should be_true
        end
      end
    end

    context "just past the boundary: another row" do
      it "keeps this one" do
        LostParentsFixture.with_rows do |lost, _, table, x, y|
          lost.add(table, x, 1_i64)
          lost.add(table, y, 1_i64)
          lost.remove_row(table, 2_i64)
          lost.empty?.should_not be_true
        end
      end
    end
  end

  describe "#rename_row" do
    it "remembers the row by its new name under every key" do
      LostParentsFixture.with_rows do |lost, _, table, x, y|
        lost.add(table, x, 1_i64)
        lost.add(table, y, 1_i64)
        lost.rename_row(table, 1_i64, 5_i64)
        lost.includes?(table, x, 5_i64).should be_true
        lost.includes?(table, y, 5_i64).should be_true
        lost.size.should eq(2)
      end
    end

    context "at the boundary: a row under one key alone" do
      it "adds it to no other" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          lost.add(table, x, 1_i64)
          lost.rename_row(table, 1_i64, 5_i64)
          lost.size.should eq(1)
        end
      end
    end

    context "just past the boundary: a row that is not remembered" do
      it "does not add it" do
        LostParentsFixture.with_rows do |lost, _, table, x, y|
          lost.add(table, x, 1_i64)
          lost.add(table, y, 1_i64)
          lost.rename_row(table, 2_i64, 5_i64)
          lost.includes?(table, x, 5_i64).should_not be_true
        end
      end
    end
  end

  describe "#leave_unrepaired" do
    it "sets every waiting row of the key apart" do
      LostParentsFixture.with_rows do |lost, _, table, x, y|
        lost.add(table, x, 1_i64)
        lost.add(table, y, 1_i64)
        lost.leave_unrepaired(table, x)
        rows = [] of Int32
        lost.each_key { |_, _, _, keys| rows << keys.waiting.size << keys.unrepaired.size }
        rows.should eq([0, 1, 1, 0])
      end
    end

    context "at the boundary: a row that loses its parent again" do
      it "leaves it apart" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          lost.add(table, x, 1_i64)
          lost.leave_unrepaired(table, x)
          lost.add(table, x, 1_i64)
          lost.size.should eq(1)
        end
      end
    end

    context "just past the boundary: a row added afterward" do
      it "lets it wait" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          lost.leave_unrepaired(table, x)
          lost.add(table, x, 1_i64)
          rows = [] of Int32
          lost.each_key { |_, _, _, keys| rows << keys.waiting.size << keys.unrepaired.size }
          rows.should_not eq([0, 1])
        end
      end
    end
  end

  describe "#repair" do
    it "lets the row wait for a parent again" do
      LostParentsFixture.with_rows do |lost, _, table, x|
        lost.add(table, x, 1_i64)
        lost.leave_unrepaired(table, x)
        lost.repair(table, x, 1_i64)
        rows = [] of Int32
        lost.each_key { |_, _, _, keys| rows << keys.waiting.size << keys.unrepaired.size }
        rows.should eq([1, 0])
      end
    end

    context "at the boundary: a row that waits already" do
      it "leaves it as it is" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          lost.add(table, x, 1_i64)
          lost.repair(table, x, 1_i64)
          lost.size.should eq(1)
        end
      end
    end

    context "just past the boundary: a row that is not remembered" do
      it "does not add it" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          lost.repair(table, x, 1_i64)
          lost.includes?(table, x, 1_i64).should_not be_true
        end
      end
    end
  end

  describe "#unrepaired?" do
    it "finds a row that only a parent written later repairs" do
      LostParentsFixture.with_rows do |lost, _, table, x|
        lost.add(table, x, 1_i64)
        lost.leave_unrepaired(table, x)
        lost.unrepaired?.should be_true
      end
    end

    context "at the boundary: that parent is written" do
      it "finds none" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          lost.add(table, x, 1_i64)
          lost.leave_unrepaired(table, x)
          lost.repair(table, x, 1_i64)
          lost.unrepaired?.should be_false
        end
      end
    end

    context "just past the boundary: a row that any parent repairs" do
      it "is not one" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          lost.add(table, x, 1_i64)
          lost.unrepaired?.should_not be_true
        end
      end
    end
  end

  describe "#rename_table" do
    it "remembers the rows under the new name" do
      LostParentsFixture.with_rows do |lost, session, table, x, y|
        lost.add(table, x, 1_i64)
        lost.add(table, y, 1_i64)
        lost.rename_table(session.database, "C", "d")
        names = [] of String
        lost.each_key { |_, name, _, _| names << name }
        names.should eq(["d", "d"])
      end
    end

    context "at the boundary: a table without a row" do
      it "changes nothing" do
        LostParentsFixture.with_rows do |lost, session, table, x, y|
          lost.add(table, x, 1_i64)
          lost.add(table, y, 1_i64)
          lost.rename_table(session.database, "e", "d")
          names = [] of String
          lost.each_key { |_, name, _, _| names << name }
          names.should eq(["c", "c"])
        end
      end
    end

    context "just past the boundary: the same name in another database" do
      it "leaves it alone" do
        LostParentsFixture.with_rows do |lost, session, table, x, y|
          lost.add(table, x, 1_i64)
          lost.add(table, y, 1_i64)
          other = LostParentsFixture.session.database
          lost.rename_table(other, "c", "d")
          names = [] of String
          lost.each_key { |_, name, _, _| names << name }
          names.should_not contain("d")
        end
      end
    end
  end

  describe "#drop_table" do
    it "forgets the rows of the table" do
      LostParentsFixture.with_rows do |lost, session, table, x, y|
        lost.add(table, x, 1_i64)
        lost.add(table, y, 1_i64)
        lost.drop_table(session.database, "C")
        lost.empty?.should be_true
      end
    end

    context "at the boundary: a table without a row" do
      it "changes nothing" do
        LostParentsFixture.with_rows do |lost, session, table, x, y|
          lost.add(table, x, 1_i64)
          lost.add(table, y, 1_i64)
          lost.drop_table(session.database, "e")
          lost.size.should eq(2)
        end
      end
    end

    context "just past the boundary: the same name in another database" do
      it "keeps the rows" do
        LostParentsFixture.with_rows do |lost, session, table, x, y|
          lost.add(table, x, 1_i64)
          lost.add(table, y, 1_i64)
          lost.drop_table(LostParentsFixture.session.database, "c")
          lost.empty?.should_not be_true
        end
      end
    end
  end

  describe "#renumber" do
    it "moves the rows of a key to its new place" do
      LostParentsFixture.with_rows do |lost, session, table, x, y|
        lost.add(table, y, 2_i64)
        lost.renumber(session.database, "c", [nil, 0_u32] of UInt32?)
        lost.includes?(table, x, 2_i64).should be_true
        lost.size.should eq(1)
      end
    end

    context "at the boundary: a key moves behind a new one" do
      it "leaves the place between them empty" do
        LostParentsFixture.with_rows do |lost, session, table, x, y|
          lost.add(table, x, 1_i64)
          lost.renumber(session.database, "c", [1_u32] of UInt32?)
          lost.includes?(table, y, 1_i64).should be_true
          lost.size.should eq(1)
        end
      end
    end

    context "just past the boundary: a key that is gone" do
      it "forgets its rows" do
        LostParentsFixture.with_rows do |lost, session, table, x|
          lost.add(table, x, 1_i64)
          lost.renumber(session.database, "c", [nil, 0_u32] of UInt32?)
          lost.empty?.should_not be_false
        end
      end
    end
  end

  describe "#each_key" do
    it "yields the table, the ordinal and the rows of each key" do
      LostParentsFixture.with_rows do |lost, session, table, x, y|
        lost.add(table, x, 1_i64)
        lost.add(table, y, 1_i64)
        ordinals = [] of UInt32
        lost.each_key { |database, name, ordinal, _| ordinals << ordinal if database.same?(session.database) && name == "c" }
        ordinals.should eq([0, 1])
      end
    end

    context "at the boundary: a key without a row" do
      it "leaves it out" do
        LostParentsFixture.with_rows do |lost, _, table, _, y|
          lost.add(table, y, 1_i64)
          ordinals = [] of UInt32
          lost.each_key { |_, _, ordinal, _| ordinals << ordinal }
          ordinals.should eq([1])
        end
      end
    end

    context "just past the boundary: no row at all" do
      it "yields nothing" do
        LostParentsFixture.with_rows do |lost|
          lost.each_key { raise "a key without a row" }
          lost.empty?.should_not be_false
        end
      end
    end
  end

  describe "#add_all" do
    it "takes in the rows of another list" do
      LostParentsFixture.with_rows do |lost, _, table, x, y|
        other = Grant::SQLiteEngine::Query::LostParents.new
        other.add(table, x, 1_i64)
        other.add(table, y, 2_i64)
        lost.add_all(other)
        lost.size.should eq(2)
      end
    end

    context "at the boundary: a row that is in both" do
      it "keeps it once" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          other = Grant::SQLiteEngine::Query::LostParents.new
          {lost, other}.each(&.add(table, x, 1_i64))
          lost.add_all(other)
          lost.size.should eq(1)
        end
      end
    end

    context "just past the boundary: an empty list" do
      it "adds nothing" do
        LostParentsFixture.with_rows do |lost|
          other = Grant::SQLiteEngine::Query::LostParents.new
          lost.add_all(other)
          lost.empty?.should_not be_false
        end
      end
    end
  end

  describe "#mark" do
    it "is the point undo_to goes back to" do
      LostParentsFixture.with_rows do |lost, _, table, x|
        lost.add(table, x, 1_i64)
        mark = lost.mark
        lost.add(table, x, 2_i64)
        lost.undo_to(mark)
        lost.size.should eq(1)
      end
    end

    context "at the boundary: two marks with nothing between them" do
      it "is one point" do
        LostParentsFixture.with_rows do |lost|
          lost.mark.should eq(lost.mark)
        end
      end
    end

    context "just past the boundary: a change between them" do
      it "is another point" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          mark = lost.mark
          lost.add(table, x, 1_i64)
          lost.mark.should_not eq(mark)
        end
      end
    end
  end

  describe "#undo_to" do
    it "puts back rows that entered, left and got another name" do
      LostParentsFixture.with_rows do |lost, _, table, x, y|
        lost.add(table, y, 1_i64)
        lost.add(table, y, 2_i64)
        mark = lost.mark
        lost.add(table, x, 1_i64)
        lost.rename_row(table, 1_i64, 5_i64)
        lost.remove_row(table, 2_i64)
        lost.undo_to(mark)
        lost.size.should eq(2)
        {1_i64, 2_i64}.all? { |name| lost.includes?(table, y, name) }.should be_true
      end
    end

    context "at the boundary: a mark with nothing after it" do
      it "changes nothing" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          lost.add(table, x, 1_i64)
          lost.undo_to(lost.mark)
          lost.size.should eq(1)
        end
      end
    end

    context "just past the boundary: the table was dropped and made again" do
      it "brings back the rows of the first table alone" do
        LostParentsFixture.with_rows do |lost, session, table, x|
          lost.add(table, x, 1_i64)
          mark = lost.mark
          lost.drop_table(session.database, "c")
          lost.add(table, x, 2_i64)
          lost.undo_to(mark)
          lost.includes?(table, x, 1_i64).should be_true
          lost.includes?(table, x, 2_i64).should_not be_true
        end
      end
    end
  end

  describe "#forget_changes" do
    it "keeps the rows and starts the marks again" do
      LostParentsFixture.with_rows do |lost, _, table, x|
        lost.mark
        lost.add(table, x, 1_i64)
        lost.forget_changes
        lost.size.should eq(1)
        lost.mark.should eq(0)
      end
    end

    context "at the boundary: no mark was set" do
      it "changes nothing" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          lost.add(table, x, 1_i64)
          lost.forget_changes
          lost.size.should eq(1)
        end
      end
    end

    context "just past the boundary: a change after it" do
      it "is undone to the new mark alone" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          lost.mark
          lost.add(table, x, 1_i64)
          lost.forget_changes
          lost.undo_to(lost.mark)
          lost.empty?.should_not be_true
        end
      end
    end
  end

  describe "#clear" do
    it "forgets the rows and the changes" do
      LostParentsFixture.with_rows do |lost, _, table, x|
        lost.mark
        lost.add(table, x, 1_i64)
        lost.clear
        lost.empty?.should be_true
        lost.mark.should eq(0)
      end
    end

    context "at the boundary: nothing is remembered" do
      it "stays empty" do
        LostParentsFixture.with_rows do |lost|
          lost.clear
          lost.empty?.should be_true
        end
      end
    end

    context "just past the boundary: a row added afterward" do
      it "is remembered" do
        LostParentsFixture.with_rows do |lost, _, table, x|
          lost.clear
          lost.add(table, x, 1_i64)
          lost.empty?.should_not be_true
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::LostParents::KeyRows do
  describe "#each_set" do
    it "yields the waiting rows and those no parent repairs" do
      rows = LostParentsFixture.key_rows
      sizes = [] of Int32
      rows.each_set { |set| sizes << set.size }
      sizes.should eq([1, 1])
    end

    context "at the boundary: both sets are empty" do
      it "yields them" do
        sizes = [] of Int32
        Grant::SQLiteEngine::Query::LostParents::KeyRows.new.each_set { |set| sizes << set.size }
        sizes.should eq([0, 0])
      end
    end

    context "just past the boundary: a row in one set" do
      it "is not in the other" do
        rows = LostParentsFixture.key_rows
        shared = [] of Bool
        rows.each_set { |set| shared << (set.includes?(1_i64) && set.includes?(2_i64)) }
        shared.should_not contain(true)
      end
    end
  end

  describe "#includes?" do
    it "finds a waiting row" do
      rows = LostParentsFixture.key_rows
      rows.includes?(1_i64).should be_true
    end

    context "at the boundary: a row no parent repairs" do
      it "finds it" do
        rows = LostParentsFixture.key_rows
        rows.includes?(2_i64).should be_true
      end
    end

    context "just past the boundary: another row" do
      it "does not find it" do
        rows = LostParentsFixture.key_rows
        rows.includes?(3_i64).should_not be_true
      end
    end
  end
end
