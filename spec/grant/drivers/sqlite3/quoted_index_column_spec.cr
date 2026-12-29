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
    expect_raises(Grant::RecordNotUnique, "UNIQUE constraint failed") do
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

# Through 0.32.5 `add_index :users, "email COLLATE NOCASE"` wrote the column in
# parentheses. Grant's engine keeps reading that index as it wrote it, so a file
# an earlier release made still finds, updates and deletes its rows (#455).
describe "Models on a table with an index on (email COLLATE NOCASE)" do
  next unless GRANT_SQLITE_ENGINE == :grant

  before_each do
    statements = Grant::Schema::AdapterStatements.new(quoted_index_adapter)
    statements.drop_table(:quoted_index_column_users, if_exists: true)
    statements.create_table(:quoted_index_column_users) do |table|
      table.string :email, null: false
      table.string :name
    end
    quoted_index_adapter.open(&.exec("CREATE UNIQUE INDEX quoted_index_column_email ON quoted_index_column_users((email COLLATE NOCASE))"))
    quoted_index_adapter.reset_schema_caches!
    ["b@x", "A@x", "C@x", "a@x", "D@x"].each { |email| QuotedIndexColumnUser.create!(email: email, name: "N") }
  end

  after_all do
    quoted_index_adapter.open(&.exec("DROP TABLE IF EXISTS quoted_index_column_users"))
    quoted_index_adapter.reset_schema_caches!
  end

  it "finds, updates and deletes rows whose values differ in case" do
    find = ->(email : String) { QuotedIndexColumnUser.where("email = ? COLLATE NOCASE", email).map(&.email).sort! }
    find.call("a@x").should eq(["A@x", "a@x"])
    find.call("B@X").should eq(["b@x"])
    find.call("c@x").should eq(["C@x"])
    find.call("d@x").should eq(["D@x"])
    QuotedIndexColumnUser.find_by!(email: "C@x").update!(email: "e@x")
    QuotedIndexColumnUser.find_by!(email: "A@x").destroy!
    find.call("E@x").should eq(["e@x"])
    find.call("a@x").should eq(["a@x"])
    quoted_index_adapter.open(&.scalar("PRAGMA integrity_check")).should eq("ok")
  end

  it "dumps the index with its collation" do
    dumped = Grant::Schema::Dumper.new(quoted_index_adapter).snapshot.to_crystal
    dumped.should contain(%q(t.index ["\"email\" COLLATE NOCASE"], name: "quoted_index_column_email", unique: true))
  end
end

# `add_index :users, "email COLLATE NOCASE"` writes the column without
# parentheses, which every Grant release and SQLite read alike (#457).
describe "Models on a table with an index on email COLLATE NOCASE" do
  before_each do
    statements = Grant::Schema::AdapterStatements.new(quoted_index_adapter)
    statements.drop_table(:quoted_index_column_users, if_exists: true)
    statements.create_table(:quoted_index_column_users) do |table|
      table.string :email, null: false
      table.string :name
    end
    statements.add_index(:quoted_index_column_users, "email COLLATE NOCASE", unique: true, name: "quoted_index_column_email")
    quoted_index_adapter.reset_schema_caches!
    ["b@x", "A@x"].each { |email| QuotedIndexColumnUser.create!(email: email, name: "N") }
  end

  after_all do
    quoted_index_adapter.open(&.exec("DROP TABLE IF EXISTS quoted_index_column_users"))
    quoted_index_adapter.reset_schema_caches!
  end

  it "finds a value in any case, and refuses it twice" do
    find = ->(email : String) { QuotedIndexColumnUser.where("email = ? COLLATE NOCASE", email).map(&.email) }
    find.call("a@x").should eq(["A@x"])
    expect_raises(Grant::RecordNotSaved, "UNIQUE constraint failed") { QuotedIndexColumnUser.create!(email: "a@x", name: "N") }
    QuotedIndexColumnUser.find_by!(email: "A@x").destroy!
    QuotedIndexColumnUser.create!(email: "a@x", name: "N")
    find.call("A@x").should eq(["a@x"])
    quoted_index_adapter.open(&.scalar("PRAGMA integrity_check")).should eq("ok")
  end

  it "dumps the index with its collation" do
    dumped = Grant::Schema::Dumper.new(quoted_index_adapter).snapshot.to_crystal
    dumped.should contain(%q(t.index ["\"email\" COLLATE NOCASE"], name: "quoted_index_column_email", unique: true))
  end
end
