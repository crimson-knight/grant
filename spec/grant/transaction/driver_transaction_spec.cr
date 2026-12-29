require "log/spec"
require "../../spec_helper"
require "./driver_transaction_note"

private alias Note = DriverTransactionNote
private alias NoteDatabase = DriverTransactionDatabase

private def return_from_block(raw : DB::Connection) : Symbol
  raw.transaction do
    NoteDatabase.write_raw(raw, "raw")
    Note.create!(body: "saved")
    return :left
  end
  :ended
end

# Commits a savepoint that the database will not release: on PostgreSQL because a
# statement in it failed, on the others because it is gone.
private def refuse_release(raw : DB::Connection) : Nil
  transaction = raw.begin_transaction
  if CURRENT_ADAPTER == "pg"
    Note.create!(body: "undone")
    expect_raises(Exception, /no_such_table/) { raw.exec("SELECT * FROM no_such_table") }
    expect_raises(Grant::StatementInvalid, /current transaction is aborted/) { transaction.commit }
    Note.list_of_rolled_back.should eq(["undone"])
  else
    name = Grant::Transaction.current_state?.try(&.manual_savepoints.last?).try(&.savepoint?).try(&.name)
    release = "RELEASE SAVEPOINT #{name}"
    # MySQL takes it only unprepared, and the SQLite driver has no such statements.
    CURRENT_ADAPTER == "mysql" ? raw.unprepared.exec(release) : raw.exec(release)
    expect_raises(Grant::StatementInvalid, /savepoint/i) { transaction.commit }
  end
  transaction.closed?.should be_true
end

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

  describe "blocks inside each other" do
    it "stores what every block around it kept" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          raw.transaction do |transaction|
            NoteDatabase.write_raw(raw, "1 raw")
            transaction.transaction do
              Note.create!(body: "2 save")
              raw.transaction do
                Note.transaction do
                  Note.create!(body: "3 save")
                  Note.transaction(requires_new: true) do
                    raw.transaction { NoteDatabase.write_raw(raw, "undone raw") }
                    Note.create!(body: "undone save")
                    raise Grant::Transaction::Rollback.new
                  end
                  Note.transaction(requires_new: true) { Note.create!(body: "4 save") }
                end
              end
            end
            Note.create!(body: "5 save")
            Note.list_of_committed.should be_empty
          end

          NoteDatabase.stored.should eq(["1 raw", "2 save", "3 save", "4 save", "5 save"])
          Note.list_of_committed.should eq(["2 save", "3 save", "4 save", "5 save"])
          Note.list_of_rolled_back.should eq(["undone save"])
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    it "lets a Model.transaction join it, whose Rollback undoes nothing" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          raw.transaction do
            Note.transaction do
              Note.create!(body: "kept")
              raise Grant::Transaction::Rollback.new
            end
          end

          NoteDatabase.stored.should eq(["kept"])
          Note.list_of_committed.should eq(["kept"])
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    it "stays open while with_connection blocks inside it end" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          expect_raises(Exception, "the block failed") do
            raw.transaction do |transaction|
              Note.with_connection do
                Note.with_connection { Note.create!(body: "undone") }
              end
              transaction.closed?.should be_false
              raise "the block failed"
            end
          end

          NoteDatabase.stored.should be_empty
          Note.list_of_committed.should be_empty
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    it "keeps the joining rule of the transaction around it" do
      NoteDatabase.prepare do
        Note.transaction(joinable: false) do
          Note.with_connection do |raw|
            raw.transaction do
              Note.create!(body: "inner")
              Note.list_of_committed.should be_empty
            end
            raw.transaction { raise DB::Rollback.new }
          end
          Note.list_of_committed.should eq(["inner"])
          Note.transaction do
            Note.create!(body: "undone")
            raise Grant::Transaction::Rollback.new
          end
        end

        NoteDatabase.stored.should eq(["inner"])
        Note.list_of_rolled_back.should eq(["undone"])
        Note.with_connection { |raw| NoteDatabase.should_take_new_work(raw) }
      end
    end
  end

  describe "an error in the block" do
    it "reaches the caller as it is, and the next transaction works" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          error = IndexError.new("the caller's own")
          rescued = expect_raises(IndexError, "the caller's own") do
            raw.transaction do
              Note.create!(body: "undone")
              raise error
            end
          end

          rescued.should be(error)
          NoteDatabase.stored.should be_empty
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    it "undoes the block and is an error when it is Grant's Rollback" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          expect_raises(Grant::Transaction::Rollback, "Grant's own") do
            raw.transaction do
              Note.create!(body: "undone")
              raise Grant::Transaction::Rollback.new("Grant's own")
            end
          end

          NoteDatabase.stored.should be_empty
          Note.list_of_rolled_back.should eq(["undone"])
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end
  end

  describe "an after_commit that saves again" do
    it "stores both rows and runs each callback once" do
      NoteDatabase.prepare do
        Note.on_commit = ->(body : String) do
          Note.create!(body: "from the callback") if body == "saved"
          nil
        end
        Note.with_connection do |raw|
          raw.transaction { Note.create!(body: "saved") }

          NoteDatabase.stored.should eq(["from the callback", "saved"])
          Note.list_of_committed.should eq(["saved", "from the callback"])
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end
  end

  describe "a block that is left early" do
    it "commits at a return" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          return_from_block(raw).should eq(:left)

          NoteDatabase.stored.should eq(["raw", "saved"])
          Note.list_of_committed.should eq(["saved"])
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    it "commits at a break" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          answer = raw.transaction do
            Note.create!(body: "saved")
            break :left
          end

          answer.should eq(:left)
          NoteDatabase.stored.should eq(["saved"])
          Note.list_of_committed.should eq(["saved"])
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end
  end

  describe "a block that ends its transaction itself" do
    it "keeps that end, and what follows in the block is stored at once" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          raw.transaction do |transaction|
            Note.create!(body: "saved")
            transaction.commit
            NoteDatabase.write_raw(raw, "raw later")
            NoteDatabase.stored.should eq(["raw later", "saved"])
          end
          raw.transaction do |transaction|
            Note.create!(body: "undone")
            transaction.rollback
          end

          NoteDatabase.stored.should eq(["raw later", "saved"])
          Note.list_of_committed.should eq(["saved"])
          Note.list_of_rolled_back.should eq(["undone"])
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end
  end

  describe "#commit" do
    it "stores the rows and closes the transaction" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          transaction = raw.begin_transaction
          transaction.should be_a(Grant::Transaction::DriverTransaction)
          transaction.connection.should be(raw)
          Note.create!(body: "saved")
          transaction.closed?.should be_false
          Note.list_of_committed.should be_empty

          transaction.commit

          transaction.closed?.should be_true
          NoteDatabase.stored.should eq(["saved"])
          Note.list_of_committed.should eq(["saved"])
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    context "at the boundary: the first commit, of a savepoint that the database refuses to release" do
      it "undoes the savepoint, raises that error and leaves the outer transaction usable" do
        NoteDatabase.prepare do
          Note.with_connection do |raw|
            raw.transaction do
              Note.create!(body: "outer")
              refuse_release(raw)
              Note.create!(body: "outer later")
            end

            NoteDatabase.stored.should eq(["outer", "outer later"])
            Note.list_of_committed.should eq(["outer", "outer later"])
            NoteDatabase.should_take_new_work(raw)
          end
        end
      end
    end

    context "just past the boundary: a second commit" do
      it "raises crystal-db's error and keeps the rows" do
        NoteDatabase.prepare do
          Note.with_connection do |raw|
            transaction = raw.begin_transaction
            Note.create!(body: "saved")
            transaction.commit

            expect_raises(DB::Error, "Transaction already closed") { transaction.commit }
            expect_raises(DB::Error, "Transaction already closed") { transaction.rollback }

            NoteDatabase.stored.should eq(["saved"])
            Note.list_of_committed.should eq(["saved"])
            NoteDatabase.should_take_new_work(raw)
          end
        end
      end
    end

    if CURRENT_ADAPTER != "mysql"
      it "stores nothing and is closed when the database refuses the COMMIT" do
        NoteDatabase.prepare do
          NoteDatabase.with_deferred_key do
            Note.with_connection do |raw|
              transaction = raw.begin_transaction
              record = Note.create!(body: "undone")
              NoteDatabase.write_row_without_owner(raw)

              Log.capture("grant", :warn) do |logs|
                expect_raises(Grant::InvalidForeignKey, /foreign key/i) { transaction.commit }
                logs.empty
              end

              transaction.closed?.should be_true
              NoteDatabase.stored.should be_empty
              Note.list_of_committed.should be_empty
              Note.list_of_rolled_back.should eq(["undone"])
              record.new_record?.should be_true
              NoteDatabase.should_take_new_work(raw)
            end
          end
        end
      end

      it "stores nothing when the database refuses the COMMIT of a block" do
        NoteDatabase.prepare do
          NoteDatabase.with_deferred_key do
            Note.with_connection do |raw|
              expect_raises(Grant::InvalidForeignKey, /foreign key/i) do
                raw.transaction do
                  Note.create!(body: "undone")
                  NoteDatabase.write_row_without_owner(raw)
                end
              end

              NoteDatabase.stored.should be_empty
              Note.list_of_rolled_back.should eq(["undone"])
              NoteDatabase.should_take_new_work(raw)
            end
          end
        end
      end
    end
  end

  describe "#rollback" do
    it "undoes the rows and closes the transaction" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          transaction = raw.begin_transaction
          NoteDatabase.write_raw(raw, "raw")
          record = Note.create!(body: "undone")

          transaction.rollback

          transaction.closed?.should be_true
          NoteDatabase.stored.should be_empty
          Note.list_of_rolled_back.should eq(["undone"])
          record.new_record?.should be_true
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    context "at the boundary: the first end, by close" do
      it "rolls back, and a second close does nothing" do
        NoteDatabase.prepare do
          Note.with_connection do |raw|
            transaction = raw.begin_transaction
            Note.create!(body: "undone")

            transaction.close
            transaction.close

            transaction.closed?.should be_true
            NoteDatabase.stored.should be_empty
            Note.list_of_rolled_back.should eq(["undone"])
            NoteDatabase.should_take_new_work(raw)
          end
        end
      end
    end

    context "just past the boundary: a second rollback" do
      it "raises crystal-db's error" do
        NoteDatabase.prepare do
          Note.with_connection do |raw|
            transaction = raw.begin_transaction
            transaction.rollback

            expect_raises(DB::Error, "Transaction already closed") { transaction.rollback }

            NoteDatabase.should_take_new_work(raw)
          end
        end
      end
    end
  end

  describe "#closed?" do
    it "is false until the transaction ends" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          transaction = raw.begin_transaction
          transaction.closed?.should be_false
          transaction.commit
          transaction.closed?.should be_true
        end
      end
    end

    context "at the boundary: the transaction around it is still open" do
      it "is false" do
        NoteDatabase.prepare do
          Note.with_connection do |raw|
            outer = raw.begin_transaction
            inner = outer.begin_transaction
            inner.closed?.should be_false
            inner.commit
            outer.closed?.should be_false
            outer.commit
            NoteDatabase.should_take_new_work(raw)
          end
        end
      end
    end

    context "just past the boundary: the transaction around it has ended" do
      it "is true, and an end raises crystal-db's error" do
        NoteDatabase.prepare do
          Note.with_connection do |raw|
            outer = raw.begin_transaction
            inner = outer.begin_transaction
            outer.commit

            inner.closed?.should be_true
            expect_raises(DB::Error, "Transaction already closed") { inner.commit }
            inner.close
            NoteDatabase.should_take_new_work(raw)
          end
        end
      end
    end
  end

  describe "#begin_transaction" do
    it "opens a savepoint" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          outer = raw.begin_transaction
          Note.create!(body: "outer")
          inner = outer.begin_transaction
          Note.create!(body: "undone")
          inner.rollback
          outer.commit

          NoteDatabase.stored.should eq(["outer"])
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    context "at the boundary: a second one after the first has ended" do
      it "opens another savepoint" do
        NoteDatabase.prepare do
          Note.with_connection do |raw|
            outer = raw.begin_transaction
            outer.begin_transaction.commit
            inner = outer.begin_transaction
            Note.create!(body: "saved")
            inner.commit
            outer.commit

            NoteDatabase.stored.should eq(["saved"])
            NoteDatabase.should_take_new_work(raw)
          end
        end
      end
    end

    context "just past the boundary: after the end of its own transaction" do
      it "raises crystal-db's error and opens nothing" do
        NoteDatabase.prepare do
          Note.with_connection do |raw|
            transaction = raw.begin_transaction
            transaction.commit

            expect_raises(DB::Error, "Transaction already closed") { transaction.begin_transaction }

            NoteDatabase.should_take_new_work(raw)
          end
        end
      end
    end
  end
end
