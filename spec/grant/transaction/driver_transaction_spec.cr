require "../../spec_helper"
require "./driver_transaction_note"

private alias Note = DriverTransactionNote
private alias NoteDatabase = DriverTransactionDatabase

# crystal-db's `transaction` and `begin_transaction` on a connection that Grant
# lent out are Grant transactions: models and raw statements share them.
describe Grant::Transaction::DriverTransaction do
  describe "a transaction block on the connection of with_connection" do
    it "stores nothing when the block fails, and the record is new again" do
      NoteDatabase.prepare do
        record = Note.new(body: "saved")
        Note.with_connection do |raw|
          expect_raises(Exception, "the block failed") do
            raw.transaction do
              NoteDatabase.write_raw(raw, "raw before")
              record.save!
              NoteDatabase.write_raw(raw, "raw after")
              raise "the block failed"
            end
          end

          NoteDatabase.stored.should be_empty
          Note.list_of_committed.should be_empty
          Note.list_of_rolled_back.should eq(["saved"])
          record.new_record?.should be_true
          record.id?.should be_nil
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    it "stores everything when the block ends, and after_commit runs once, after the end" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          raw.transaction do
            NoteDatabase.write_raw(raw, "raw before")
            Note.create!(body: "saved")
            NoteDatabase.write_raw(raw, "raw later")
            Note.list_of_committed.should be_empty
            NoteDatabase.stored.should be_empty
          end

          NoteDatabase.stored.should eq(["raw before", "raw later", "saved"])
          Note.list_of_committed.should eq(["saved"])
          Note.list_of_rolled_back.should be_empty
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end
  end

  describe "a transaction block inside Model.transaction" do
    it "is undone with the outer block" do
      NoteDatabase.prepare do
        expect_raises(Exception, "the outer block failed") do
          Note.transaction do
            Note.create!(body: "outer")
            Note.with_connection do |raw|
              raw.transaction do
                NoteDatabase.write_raw(raw, "inner raw")
                Note.create!(body: "inner")
              end
            end
            Note.list_of_committed.should be_empty
            raise "the outer block failed"
          end
        end

        NoteDatabase.stored.should be_empty
        Note.list_of_committed.should be_empty
        Note.list_of_rolled_back.sort.should eq(["inner", "outer"])
        Note.with_connection { |raw| NoteDatabase.should_take_new_work(raw) }
      end
    end

    it "undoes only its own work at a DB::Rollback" do
      NoteDatabase.prepare do
        Note.transaction do
          Note.create!(body: "outer")
          Note.with_connection do |raw|
            raw.transaction do
              NoteDatabase.write_raw(raw, "inner raw")
              Note.create!(body: "inner")
              raise DB::Rollback.new
            end
          end
          Note.create!(body: "outer later")
        end

        NoteDatabase.stored.should eq(["outer", "outer later"])
        Note.list_of_committed.should eq(["outer", "outer later"])
        Note.list_of_rolled_back.should eq(["inner"])
        Note.with_connection { |raw| NoteDatabase.should_take_new_work(raw) }
      end
    end
  end
end
