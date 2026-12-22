require "spec"
require "../../../../src/grant/sqlite_engine/query"

private module LostParentsFixture
  alias Query = Grant::SQLiteEngine::Query

  # Yields an empty list of rows, a session, and its table c with two foreign keys.
  def self.with_rows(& : Query::LostParents, Query::Session, Query::WriteTable ->) : Nil
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    query = session.prepare("CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES p(a), y REFERENCES q(b))")
    while query.step
    end
    yield Query::LostParents.new, session, session.write_table("c") || raise("no table c")
  end
end

describe Grant::SQLiteEngine::Query::LostParents do
  describe "#undo_to" do
    it "puts back rows that entered, left and got another name" do
      LostParentsFixture.with_rows do |lost, _, table|
        rule = table.list_of_foreign_keys[1]
        lost.add(table, rule, 1_i64)
        lost.add(table, rule, 2_i64)
        mark = lost.mark
        lost.add(table, table.list_of_foreign_keys[0], 1_i64)
        lost.rename_row(table, 1_i64, 5_i64)
        lost.remove_row(table, 2_i64)
        lost.size.should eq(2)
        lost.undo_to(mark)
        lost.size.should eq(2)
        {1_i64 => true, 2_i64 => true, 5_i64 => false}.each { |name, there| lost.includes?(table, rule, name).should eq(there) }
      end
    end

    context "at the boundary: a mark with nothing after it" do
      it "changes nothing" do
        LostParentsFixture.with_rows do |lost, _, table|
          lost.add(table, table.list_of_foreign_keys[0], 1_i64)
          lost.undo_to(lost.mark)
          lost.size.should eq(1)
        end
      end
    end

    context "just past the boundary: the table was dropped and made again" do
      it "brings back the rows of the first table alone" do
        LostParentsFixture.with_rows do |lost, session, table|
          rule = table.list_of_foreign_keys[0]
          lost.add(table, rule, 1_i64)
          mark = lost.mark
          lost.drop_table(session.database, "C")
          lost.empty?.should be_true
          lost.add(table, rule, 2_i64)
          lost.undo_to(mark)
          lost.size.should eq(1)
          lost.includes?(table, rule, 1_i64).should be_true
        end
      end
    end
  end

  describe "#renumber" do
    it "moves the rows of a key to its new place, and forgets those of a key that is gone" do
      LostParentsFixture.with_rows do |lost, session, table|
        first, second = table.list_of_foreign_keys
        lost.add(table, first, 1_i64)
        lost.add(table, second, 2_i64)
        lost.renumber(session.database, "c", [nil, 0_u32] of UInt32?)
        lost.size.should eq(1)
        lost.includes?(table, first, 2_i64).should be_true
        lost.includes?(table, second, 2_i64).should be_false
      end
    end
  end

  describe "#includes?" do
    it "compares the values of a PRIMARY KEY as numbers" do
      LostParentsFixture.with_rows do |lost, _, table|
        rule = table.list_of_foreign_keys[0]
        lost.add(table, rule, [5_i64, "a"] of Grant::SQLiteEngine::Value)
        lost.includes?(table, rule, [5.0, "a"] of Grant::SQLiteEngine::Value).should be_true
        lost.includes?(table, rule, [5_i64, "A"] of Grant::SQLiteEngine::Value).should be_false
      end
    end
  end

  describe "#clear" do
    it "forgets the rows and the changes" do
      LostParentsFixture.with_rows do |lost, _, table|
        lost.mark
        lost.add(table, table.list_of_foreign_keys[0], 1_i64)
        lost.clear
        lost.empty?.should be_true
        lost.mark.should eq(0)
      end
    end
  end
end
