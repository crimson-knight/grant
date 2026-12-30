require "../../spec_helper"
require "./early_exit_note"

if CURRENT_ADAPTER == "sqlite"
  describe "rescuing a repeated equality UPDATE inside Model.transaction" do
    it "commits the earlier row only when the engine kept the transaction" do
      EarlyExitDatabase.prepare do
        EarlyExitNote.add("original").should be_true
        write = -> do
          EarlyExitNote.transaction do
            EarlyExitNote.add("earlier").should be_true
            error = expect_raises(Grant::SQLite3::Exception, "string or blob too big") do
              EarlyExitDatabase.send_raw("UPDATE early_exit_notes SET body=zeroblob(1000000001) WHERE id=1 OR id=1")
            end
            error.code.should eq(18)
          end
        end
        # C SQLite ends the whole transaction here since 3.55.0. Older
        # versions keep it open, as Grant's engine does.
        older_than_3_55 = EarlyExitDatabase.with_second_connection(&.query_one("SELECT sqlite_version() < '3.55'", as: Int64)) == 1
        if GRANT_SQLITE_ENGINE == :grant || older_than_3_55
          write.call
          EarlyExitDatabase.stored.should eq(["original", "earlier"])
        else
          expect_raises(Grant::StatementInvalid, "cannot commit - no transaction is active") { write.call }
          EarlyExitDatabase.stored.should eq(["original"])
        end
        EarlyExitDatabase.should_be_settled
      end
    end
  end
end
