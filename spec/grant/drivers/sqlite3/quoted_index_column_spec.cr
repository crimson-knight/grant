{% skip_file unless (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}

require "../../../spec_helper"

# A model whose unique index an app wrote as `ON table('email')` (#428).
class QuotedIndexColumnUser < Grant::Base
  connection sqlite
  table quoted_index_column_users

  column id : Int64, primary: true
  column email : String
  column name : String?
end

private def quoted_index_adapter : Grant::Adapter::Base
  QuotedIndexColumnUser.adapter
end

describe "Models on a table with an index on a column in single quotes" do
  before_each do
    quoted_index_adapter.open do |db|
      db.exec "DROP TABLE IF EXISTS quoted_index_column_users"
      db.exec "CREATE TABLE quoted_index_column_users (id INTEGER PRIMARY KEY AUTOINCREMENT, email TEXT NOT NULL, name TEXT)"
      db.exec "CREATE UNIQUE INDEX quoted_index_column_email ON quoted_index_column_users('email')"
    end
    quoted_index_adapter.reset_schema_caches!
    QuotedIndexColumnUser.create!(email: "a@x", name: "A")
    QuotedIndexColumnUser.create!(email: "b@x", name: "B")
  end

  after_all do
    quoted_index_adapter.open(&.exec("DROP TABLE IF EXISTS quoted_index_column_users"))
    quoted_index_adapter.reset_schema_caches!
  end

  it "raises RecordNotUnique for a duplicate and finds, updates and deletes rows" do
    expect_raises(Grant::RecordNotUnique) do
      QuotedIndexColumnUser.insert!({"email" => "b@x", "name" => "C"})
    end
    user = QuotedIndexColumnUser.find_by!(email: "b@x")
    user.update!(email: "c@x")
    QuotedIndexColumnUser.find_by(email: "b@x").should be_nil
    QuotedIndexColumnUser.find_by!(email: "c@x").destroy!
    QuotedIndexColumnUser.count.should eq(1)
    quoted_index_adapter.open(&.scalar("PRAGMA integrity_check")).should eq("ok")
  end

  it "upserts by the column" do
    QuotedIndexColumnUser.upsert_all([{"email" => "a@x", "name" => "Z"}], unique_by: [:email])
    QuotedIndexColumnUser.find_by!(email: "a@x").name.should eq("Z")
    QuotedIndexColumnUser.count.should eq(2)
  end

  it "reads the index as one on the column" do
    index = quoted_index_adapter.catalog_indexes("quoted_index_column_users").first
    index.columns.should eq(["email"])
    index.unique?.should be_true
    index.expression?.should be_false
    dumped = Grant::Schema::Dumper.new(quoted_index_adapter).snapshot.to_crystal
    dumped.should contain(%(t.index ["email"], name: "quoted_index_column_email", unique: true))
  end
end

# `add_index :users, "email COLLATE NOCASE"` writes the column in parentheses,
# which C SQLite and Grant's engine read as the column sorted by NOCASE (#455).
describe "Models on a table with an index on (email COLLATE NOCASE)" do
  before_each do
    statements = Grant::Schema::AdapterStatements.new(quoted_index_adapter)
    statements.drop_table(:quoted_index_column_users, if_exists: true)
    statements.create_table(:quoted_index_column_users) do |t|
      t.string :email, null: false
      t.string :name
    end
    statements.add_index(:quoted_index_column_users, "email COLLATE NOCASE", unique: true, name: "quoted_index_column_email")
    quoted_index_adapter.reset_schema_caches!
    ["b@x", "A@x", "C@x", "D@x"].each { |email| QuotedIndexColumnUser.create!(email: email, name: "N") }
  end

  after_all do
    quoted_index_adapter.open(&.exec("DROP TABLE IF EXISTS quoted_index_column_users"))
    quoted_index_adapter.reset_schema_caches!
  end

  it "finds, updates and deletes rows whatever their case, and refuses a value that differs only in case" do
    find = ->(email : String) { QuotedIndexColumnUser.where("email = ? COLLATE NOCASE", email).map(&.email).sort! }
    find.call("a@x").should eq(["A@x"])
    find.call("c@x").should eq(["C@x"])
    expect_raises(Grant::RecordNotUnique) { QuotedIndexColumnUser.insert!({"email" => "a@x", "name" => "N"}) }
    QuotedIndexColumnUser.find_by!(email: "C@x").update!(email: "e@x")
    QuotedIndexColumnUser.find_by!(email: "A@x").destroy!
    find.call("E@x").should eq(["e@x"])
    find.call("a@x").should eq([] of String)
    quoted_index_adapter.open(&.scalar("PRAGMA integrity_check")).should eq("ok")
  end
end
