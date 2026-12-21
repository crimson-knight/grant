require "spec"
require "./reference_library"
require "./trigger_differential"

# Runs the statements on separate files and checks each result, error,
# change counter and final database against the pinned amalgamation (#232).
module ForeignKeyDifferential
  # Registers one differential example per scenario, including on hosts
  # whose system SQLite reports the reference version with another source ID.
  # *compares_counts* is `TriggerDifferential`'s.
  def self.check(description : String, list_of_statements : Array(String), compares_counts : Bool = true) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      report = TriggerReport.new
      work = File.join(Dir.tempdir, "grant-fk-#{Random::Secure.hex(6)}")
      begin
        TriggerDifferential.new(report, work, compares_counts).run(TriggerScenario.new(description, list_of_statements))
      ensure
        FileUtils.rm_rf(work)
      end
      report.list_of_unexpressed.should eq([] of String)
      report.list_of_differences.should eq([] of String)
    end
  end
end
