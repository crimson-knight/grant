require "../../spec_helper"
require "./deadlock_rescue_note"

# InnoDB answers a deadlock by rolling back one whole transaction, savepoints
# included, and not only its last statement. The error is therefore rescued
# outside the outermost transaction, which then runs again from its start.
if CURRENT_ADAPTER == "mysql"
  describe "Grant::Deadlocked rescued outside the outermost transaction" do
    it "reports the rollback, and the transaction stores everything when it runs again" do
      DeadlockRescueDatabase.prepare do
        expect_raises(Grant::Deadlocked, "Deadlock found") do
          DeadlockRescueNote.transaction do
            DeadlockRescueNote.create!(body: "attempt 1")
            DeadlockRescueDatabase.run_into_deadlock
          end
        end
        DeadlockRescueDatabase.added.should be_empty
        DeadlockRescueNote.list_of_callbacks.should eq(["rollback attempt 1"])

        DeadlockRescueNote.transaction { DeadlockRescueNote.create!(body: "attempt 2") }
        DeadlockRescueNote.list_of_callbacks.should eq(["rollback attempt 1", "commit attempt 2"])
        DeadlockRescueDatabase.added.should eq(["attempt 2"])
        EarlyExitDatabase.should_be_settled
      end
    end
  end
end
