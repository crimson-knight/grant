require "../../spec_helper"
require "../../support/relation_sql_capture"

# Which lists and which columns PostgreSQL gets as one array (#552): each of the
# five types, over a column that holds one such value. The rows are those of the
# short list on every database; how the list travels is asserted on PostgreSQL.
enum OneArrayShelf
  Upper
  Middle
  Lower
  Hidden
end

class OneArrayOwner < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table one_array_owners
  column token : UUID, primary: true, auto: false
  column number : Int64?
  column label : String?
  has_many :one_array_items, class_name: OneArrayItem, foreign_key: :owner_token, primary_key: :token
  has_many :items_by_code, -> { order("lower(code)") }, class_name: OneArrayItem, foreign_key: :owner_token, primary_key: :token
  has_many :numbered_items, class_name: OneArrayItem, foreign_key: :owner_number, primary_key: :number
end

class OneArrayItem < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table one_array_items
  column id : Int64, primary: true, auto: false
  column rank : Int16?
  column amount : Int64?
  column token : UUID?
  column token_text : UUID?, converter: Grant::Converters::Uuid(String), column_type: "VARCHAR(36)"
  column code : String?, limit: 20
  column shelf : OneArrayShelf?, converter: Grant::Converters::Enum(OneArrayShelf, String)
  column seen_at : Time?
  column owner_number : Int64?
  belongs_to :one_array_owner, class_name: OneArrayOwner, foreign_key: owner_token : UUID?, primary_key: :token, optional: true
end

private alias ItemQuery = Grant::Query::Builder(OneArrayItem)

private MOMENT = Time.utc(2026, 12, 22, 19, 30, 0)

# *count* distinct values of each type.
private def ranks(count : UInt32) : Array(Int16)
  Array(Int16).new(count.to_i32, &.to_i16)
end

private def amounts(count : UInt32) : Array(Int32)
  Array(Int32).new(count.to_i32, &.itself)
end

private def tokens(count : UInt32) : Array(UUID)
  Array(UUID).new(count.to_i32) { |position| UUID.new("00000000-0000-4000-8000-%012x" % position) }
end

private def codes(count : UInt32) : Array(String)
  Array(String).new(count.to_i32) { |position| "code-#{position}" }
end

# The rows 1, 2 and 3 hold the first, the second and the last of *count* values.
# Row 1 was seen last; 2 and 3 were seen at the same moment. No list names the
# values of row 4.
private def seed_items(count : UInt32) : Nil
  {0_u32 => 1.hour, 1_u32 => 0.seconds, count - 1 => 0.seconds}.each_with_index(1) do |(position, later), id|
    token = tokens(count)[position]
    OneArrayItem.create!(id: id.to_i64, rank: ranks(count)[position], amount: position.to_i64, token: token, token_text: token,
      code: codes(count)[position], shelf: OneArrayShelf.values[id - 1], seen_at: MOMENT + later)
  end
  other = UUID.new("ffffffff-0000-4000-8000-000000000000")
  OneArrayItem.create!(id: 4_i64, rank: -1_i16, amount: Int64::MAX, token: other, token_text: other,
    code: "nobody", shelf: OneArrayShelf::Hidden, seen_at: MOMENT)
end

# For each type a list of *count* values, *copies* times over, on a column that
# holds one such value, in the order of time. That order keeps the integer lists
# in one statement as well.
private def queries(count : UInt32, copies : UInt8 = 1_u8) : Hash(String, ItemQuery)
  {
    "Int16 over smallint" => OneArrayItem.where(rank: ranks(count) * copies),
    "Int32 over bigint"   => OneArrayItem.where(amount: amounts(count) * copies),
    "UUID over uuid"      => OneArrayItem.where(token: tokens(count) * copies),
    "String over uuid"    => OneArrayItem.where(token: tokens(count).map(&.to_s) * copies),
    "UUID over varchar"   => OneArrayItem.where(token_text: tokens(count) * copies),
    "String over varchar" => OneArrayItem.where(code: codes(count) * copies),
  }.transform_values(&.order(seen_at: :asc).order(id: :asc))
end

# The ids *query* reads. It takes one statement; on PostgreSQL that statement
# has one bind, the array.
private def ids_in_one_statement(query : ItemQuery) : Array(Int64)
  ids = [] of Int64
  statements = capture_sql { ids = query.map(&.id!) }
  statements.size.should eq(1)
  if query.db_type.pg?
    statements.first.should contain(" = ANY($1)")
    statements.first.should_not contain("$2")
  end
  ids
end

# Two owners with a UUID and a number each. The first owns the items 1 and 2, the
# second the items 3 and 4, by both keys.
private def seed_owners : Nil
  tokens(2_u32).each_with_index(1) do |token, number|
    OneArrayOwner.create!(token: token, number: number.to_i64, label: "owner #{number}")
  end
  {"a" => 1_i64, "other" => 1_i64, "another" => 2_i64, "B" => 2_i64}.each_with_index(1) do |(code, number), id|
    OneArrayItem.create!(id: id.to_i64, code: code, owner_token: tokens(2_u32)[number - 1], owner_number: number)
  end
end

# Runs the block with an IN limit of one value, so that a preload, which has no
# `in_chunks` of its own, meets it with two keys.
private def with_in_limit_of_one(& : ->) : Nil
  previous = Grant.settings.in_clause_limit
  begin
    Grant.settings.in_clause_limit = 1
    yield
  ensure
    Grant.settings.in_clause_limit = previous
  end
end

describe "A long list for a column that holds one value" do
  before_all do
    OneArrayOwner.migrator.drop_and_create
    OneArrayItem.migrator.drop_and_create
  end

  before_each do
    OneArrayItem.clear
    OneArrayOwner.clear
  end

  describe "each type a list can hold" do
    it "reads the rows of a short list of each type, in pages too, when the list stays in one statement" do
      seed_items(5_u32)
      queries(5_u32).each do |name, query|
        {name, query.map(&.id!)}.should eq({name, [2_i64, 3_i64, 1_i64]})
        chunked = query.in_chunks(of: 1_u32)
        {name, ids_in_one_statement(chunked)}.should eq({name, [2_i64, 3_i64, 1_i64]})
        {name, ids_in_one_statement(chunked.offset(1).limit(1))}.should eq({name, [3_i64]})
      end
    end

    it "reads and counts a row once for a value the list repeats" do
      seed_items(5_u32)
      queries(5_u32, copies: 2_u8).each do |name, query|
        {name, ids_in_one_statement(query.in_chunks(of: 1_u32))}.should eq({name, [2_i64, 3_i64, 1_i64]})
        {name, query.in_chunks(of: 1_u32).count}.should eq({name, 3_i64})
      end
    end

    it "reads the rows of a list of names over an enum stored as text" do
      seed_items(5_u32)
      query = OneArrayItem.where(shelf: ["Upper", "Lower", "Upper"]).order(:id)
      query.map(&.id!).should eq([1_i64, 3_i64])
      ids_in_one_statement(query.in_chunks(of: 1_u32)).should eq([1_i64, 3_i64])
    end

    {% if env("CURRENT_ADAPTER") == "pg" %}
      context "at the boundary of the bind ceiling, with as many values of each type" do
        it "reads the rows of the whole list, in pages too, from one bind" do
          count = OneArrayItem.adapter.bulk_bind_limit.to_u32
          count.should eq(32_767_u32)
          seed_items(count)
          queries(count).each do |name, query|
            {name, ids_in_one_statement(query)}.should eq({name, [2_i64, 3_i64, 1_i64]})
            {name, ids_in_one_statement(query.offset(1).limit(1))}.should eq({name, [3_i64]})
          end
        end
      end

      context "just past the boundary of the bind ceiling, by one value of each type" do
        it "reads the rows of the whole list, in pages too, from one bind" do
          count = OneArrayItem.adapter.bulk_bind_limit.to_u32 + 1
          seed_items(count)
          queries(count).each do |name, query|
            {name, ids_in_one_statement(query)}.should eq({name, [2_i64, 3_i64, 1_i64]})
            {name, ids_in_one_statement(query.offset(1).limit(1))}.should eq({name, [3_i64]})
          end
        end
      end
    {% end %}
  end

  describe "a column of a joined table" do
    it "sends one array for a column of a joined table whose model Grant knows, and one bind for each value otherwise" do
      seed_items(5_u32)
      owner = OneArrayOwner.create!(token: UUID.random, label: "owner")
      OneArrayItem.where(id: [1_i64, 3_i64]).update_all(owner_token: owner.token)
      list = ["code-0", "code-1", "code-4"]
      known = OneArrayOwner.joins(:one_array_items).where(one_array_items: {code: list})
      raw = OneArrayOwner.joins("INNER JOIN one_array_items AS parts ON parts.owner_token = one_array_owners.token").where("parts.code": list)
      { {known, known.db_type.pg?}, {raw, false} }.each do |query, one_array|
        query.map(&.label).should eq(["owner", "owner"])
        statements = capture_sql { query.in_chunks(of: 1_u32).map(&.label).should eq(["owner", "owner"]) }
        statements.size.should eq(1)
        statements.first.includes?("= ANY($1)").should eq(one_array)
      end
    end
  end

  describe "a filter on an eager-loaded association" do
    it "loads the rows in the order of the association's scope, an expression, as for a short list" do
      seed_owners
      query = OneArrayOwner.eager_load(:items_by_code).where(number: 2_i64, one_array_items: {id: [3_i64, 4_i64]})
      query.all.map(&.items_by_code.map(&.code)).should eq([["another", "B"]])
      with_in_limit_of_one do
        query.all.map(&.items_by_code.map(&.code)).should eq([["another", "B"]])
      end
    end

    it "loads the owners of the items with one statement, also beside a list of numbers" do
      seed_owners
      with_in_limit_of_one do
        statements = capture_sql do
          items = OneArrayItem.eager_load(:one_array_owner).where(one_array_owners: {number: [1_i64, 2_i64]}).order(:id).to_a
          items.map(&.one_array_owner.try(&.label)).should eq(["owner 1", "owner 1", "owner 2", "owner 2"])
        end
        statements.size.should eq(2)
      end
    end

    {% if env("CURRENT_ADAPTER") == "pg" %}
      it "splits the owners' keys as it does without the filter: numbers in parts, UUIDs as one array" do
        seed_owners
        filter = {code: ["a", "B"]}
        with_in_limit_of_one do
          statements = capture_sql do
            read = OneArrayOwner.eager_load(:numbered_items).where(one_array_items: filter).order(:label).to_a
            read.map(&.numbered_items.map(&.code)).should eq([["a"], ["B"]])
          end
          statements.size.should eq(3)
          statements.last(2).each(&.should(contain(%("code" = ANY($1) AND "owner_number" IN ($2)))))

          statements = capture_sql do
            read = OneArrayOwner.eager_load(:one_array_items).where(one_array_items: filter).order(:label).to_a
            read.map(&.one_array_items.map(&.code)).should eq([["a"], ["B"]])
          end
          statements.size.should eq(2)
          statements.last.should contain(%("code" = ANY($1) AND "owner_token" = ANY($2)))
        end
      end
    {% end %}
  end

  describe "a preload by UUID keys" do
    it "preloads both sides of a UUID key, each with one statement" do
      owners = tokens(3_u32).map_with_index { |token, position| OneArrayOwner.create!(token: token, label: "owner #{position}") }
      OneArrayItem.create!(id: 1_i64, code: "first", owner_token: owners[0].token)
      OneArrayItem.create!(id: 2_i64, code: "last", owner_token: owners[2].token)
      with_in_limit_of_one do
        statements = capture_sql do
          read = OneArrayOwner.order(:label).includes(:one_array_items).to_a
          read.map(&.one_array_items.map(&.code)).should eq([["first"], [] of String?, ["last"]])
        end
        statements.size.should eq(2)
        statements.last.includes?("= ANY($1)").should eq(OneArrayOwner.where(label: "x").db_type.pg?)

        statements = capture_sql do
          read = OneArrayItem.order(:id).includes(:one_array_owner).to_a
          read.map(&.one_array_owner.try(&.label)).should eq(["owner 0", "owner 2"])
        end
        statements.size.should eq(2)
        statements.last.includes?("= ANY($1)").should eq(OneArrayOwner.where(label: "x").db_type.pg?)
      end
    end

    {% if env("CURRENT_ADAPTER") == "pg" %}
      context "just past the boundary of the bind ceiling, by one UUID key" do
        it "preloads the items of every owner" do
          keys = tokens(OneArrayOwner.adapter.bulk_bind_limit.to_u32 + 1)
          rows = keys.map_with_index do |token, position|
            {"token" => token, "label" => "owner %05d" % position} of String => Grant::Columns::Type
          end
          OneArrayOwner.insert_all(rows, returning: [] of Symbol)
          OneArrayItem.create!(id: 1_i64, code: "first", owner_token: keys.first)
          OneArrayItem.create!(id: 2_i64, code: "last", owner_token: keys.last)
          owners = OneArrayOwner.order(:label).includes(:one_array_items).to_a
          owners.size.should eq(keys.size)
          owners.first.one_array_items.map(&.code).should eq(["first"])
          owners.last.one_array_items.map(&.code).should eq(["last"])
        end
      end
    {% end %}
  end
end

{% if env("CURRENT_ADAPTER") == "pg" %}
  # PostgreSQL's citext compares without letter case.
  class OneArrayContact < Grant::Base
    connection pg
    table one_array_contacts
    column id : Int64, primary: true
    column email : String, column_type: "CITEXT"
  end

  describe "a list of texts for a citext column" do
    # The schema specs dump the installed extensions, so this one leaves again.
    after_all do
      OneArrayContact.migrator.drop
      OneArrayContact.adapter.open { |database| database.exec("DROP EXTENSION IF EXISTS citext") }
    end

    it "matches without letter case, past the bind ceiling as in a short list" do
      available = OneArrayContact.adapter.open do |database|
        database.query_one("SELECT EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'citext')", as: Bool)
      end
      pending!("this PostgreSQL was built without citext") unless available
      OneArrayContact.adapter.open { |database| database.exec("CREATE EXTENSION IF NOT EXISTS citext WITH SCHEMA public") }
      OneArrayContact.migrator.drop_and_create
      ["Ada@Example.com", "BOB@example.com", "eve@example.com"].each { |email| OneArrayContact.create!(email: email) }

      list = ["ada@example.com", "bob@EXAMPLE.com"]
      found = ["Ada@Example.com", "BOB@example.com"]
      OneArrayContact.where(email: list).order(:id).map(&.email).should eq(found)
      long_list = Array(String).new(OneArrayContact.adapter.bulk_bind_limit) { |position| "user-#{position}@example.com" } + list
      statements = capture_sql { OneArrayContact.where(email: long_list).order(:id).map(&.email).should eq(found) }
      statements.size.should eq(1)
      statements.first.should contain(%("email" = ANY($1)))
    end
  end
{% end %}
