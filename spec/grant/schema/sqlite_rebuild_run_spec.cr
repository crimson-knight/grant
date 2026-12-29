require "../../spec_helper"

describe Grant::Schema::SqliteRebuildRun do
  rebuild = Grant::Schema::SqliteRebuildRun

  describe ".rebuild?" do
    it "is true for the list of every rebuild, and false for a change in place" do
      create = "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT, gone TEXT)"
      ["p", "side.p", %(si"de.p "q")].each do |table|
        recorder = Grant::Schema::RecordingStatements.new(Grant::Schema::Dialect::Sqlite)
        recorder.sqlite_tables[table] = {create, [] of String}
        rebuild.rebuild?(recorder.remove_column_statements(table, "gone")).should be_true
        rebuild.rebuild?(recorder.change_column_null_statements(table, "v", false, default: "x")).should be_true
        rebuild.rebuild?(recorder.rename_column_statements(table, "v", "w")).should be_false
      end
    end

    context "at the boundary: a BEGIN, the CREATE TABLE of the scratch table and a COMMIT" do
      it "is true" do
        rebuild.rebuild?(["BEGIN", %(CREATE TABLE "__grant_rebuild_p" (id)), "COMMIT"]).should be_true
      end
    end

    context "just past the boundary: one of the three missing, in another order or twice" do
      it "is false" do
        create = %(CREATE TABLE "__grant_rebuild_p" (id))
        [
          [] of String,
          ["BEGIN"],
          ["COMMIT"],
          ["COMMIT", "BEGIN"],
          ["BEGIN", "COMMIT"],
          [create, "COMMIT"],
          ["BEGIN", create],
          ["COMMIT", create, "BEGIN"],
          [create, "BEGIN", "COMMIT"],
          ["BEGIN", "COMMIT", create],
          ["BEGIN", create, "COMMIT", "BEGIN", create, "COMMIT"],
          ["BEGIN", %(CREATE TABLE "my__grant_rebuild_p" (id)), "COMMIT"],
          ["BEGIN", %(CREATE TABLE "__grant_rebuild_"."p" (id)), "COMMIT"],
          ["BEGIN", %(INSERT INTO "__grant_rebuild_p" (id) SELECT 1), "COMMIT"],
        ].each { |list| rebuild.rebuild?(list).should be_false, failure_message: list.join("; ") }
      end
    end
  end
end
