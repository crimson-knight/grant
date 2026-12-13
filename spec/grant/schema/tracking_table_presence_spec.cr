require "../../support/m03_fixture"

describe "Grant tracking table visibility across adapters" do
  before_each { M03Fixture.reset! }
  after_each { M03Fixture.reset! }

  describe "#create_table" do
    it "creates an empty version table" do
      tracker = Grant::Schema::SchemaMigration.new(M03Fixture.adapter)
      tracker.create_table
      tracker.versions.should be_empty
      tracker.table_exists?.should be_true
    end

    context "at the boundary" do
      it "retains the first version when asked twice" do
        tracker = Grant::Schema::SchemaMigration.new(M03Fixture.adapter)
        tracker.record(1_i64)
        tracker.create_table
        tracker.versions.to_a.should eq([1_i64])
      end
    end

    context "just past the boundary" do
      it "forgets a prior creation after the catalog reports a drop" do
        tracker = Grant::Schema::SchemaMigration.new(M03Fixture.adapter)
        tracker.record(1_i64)
        M03Fixture.reset!
        tracker.table_exists?.should be_false
        tracker.create_table
        tracker.versions.should be_empty
      end
    end
  end

  describe "#table_exists?" do
    it "sees the table from a fresh tracker" do
      Grant::Schema::SchemaMigration.new(M03Fixture.adapter).create_table
      Grant::Schema::SchemaMigration.new(M03Fixture.adapter).table_exists?.should be_true
    end

    context "at the boundary" do
      it "sees a newly created table on the same tracker" do
        tracker = Grant::Schema::SchemaMigration.new(M03Fixture.adapter)
        tracker.table_exists?.should be_false
        tracker.create_table
        tracker.table_exists?.should be_true
      end
    end

    context "just past the boundary" do
      it "reports a dropped table as absent" do
        tracker = Grant::Schema::SchemaMigration.new(M03Fixture.adapter)
        tracker.create_table
        tracker.table_exists?.should be_true
        M03Fixture.reset!
        tracker.table_exists?.should be_false
        tracker.create_table
        tracker.table_exists?.should be_true
      end
    end
  end

  describe "#[]" do
    it "reads the value through a fresh metadata object" do
      metadata = Grant::Schema::InternalMetadata.new(M03Fixture.adapter)
      metadata["perf03"] = "one"
      Grant::Schema::InternalMetadata.new(M03Fixture.adapter)["perf03"].should eq("one")
    end

    context "at the boundary" do
      it "distinguishes a missing key from an empty value" do
        metadata = Grant::Schema::InternalMetadata.new(M03Fixture.adapter)
        metadata["perf03"] = ""
        metadata["perf03"].should eq("")
        metadata["absent"].should be_nil
      end
    end

    context "just past the boundary" do
      it "returns nil before the metadata table exists" do
        Grant::Schema::InternalMetadata.new(M03Fixture.adapter)["perf03"].should be_nil
      end
    end
  end
end
