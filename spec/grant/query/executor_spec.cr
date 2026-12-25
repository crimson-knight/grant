require "../../spec_helper"

describe Grant::Query::Executor::List do
  before_each do
    Parent.clear
  end

  it "runs a list query and hydrates its records" do
    parent = Parent.create!(name: "Executor parent")
    executor = Parent.where(name: "Executor parent").assembler.select

    executor.should be_a(Grant::Query::Executor::List(Parent))
    records = executor.run

    records.size.should eq(1)
    records.first.id.should eq(parent.id)
    records.first.name.should eq("Executor parent")
  end
end

private def executor_pluck : Grant::Query::Executor::Pluck(Parent)
  Grant::Query::Executor::Pluck(Parent).new("SELECT name, id FROM parents ORDER BY id", fields: ["name", "id"])
end

describe Grant::Query::Executor::Pluck do
  before_each do
    Parent.clear
  end

  describe "#run_with_order_keys" do
    context "at the boundary: no key, one key, and every column a key" do
      it "splits the last columns off as keys, in row order" do
        first = Parent.create!(name: "a").id!
        second = Parent.create!(name: "b").id!
        plucked = [["a", first], ["b", second]]

        keys = [] of Array(Grant::Columns::Type)
        executor_pluck.run_with_order_keys(0_u32, keys).should eq(plucked)
        keys.should eq([[] of Grant::Columns::Type, [] of Grant::Columns::Type])

        keys = [] of Array(Grant::Columns::Type)
        executor_pluck.run_with_order_keys(1_u32, keys).should eq([["a"], ["b"]])
        keys.should eq([[first], [second]])

        keys = [] of Array(Grant::Columns::Type)
        executor_pluck.run_with_order_keys(2_u32, keys).map(&.size).should eq([0, 0])
        keys.should eq(plucked)
      end

      it "gives no rows and no keys for an empty table" do
        keys = [] of Array(Grant::Columns::Type)
        executor_pluck.run_with_order_keys(1_u32, keys).should be_empty
        keys.should be_empty
      end
    end

    context "just past the boundary: more keys than columns" do
      it "raises and leaves the keys as they were" do
        Parent.create!(name: "a")
        keys = [] of Array(Grant::Columns::Type)
        expect_raises(ArgumentError) { executor_pluck.run_with_order_keys(3_u32, keys) }
        keys.should be_empty
      end
    end

    it "writes a failing statement to the log" do
      backend = Log::MemoryBackend.new
      Log.builder.bind("grant.sql", :error, backend)
      begin
        keys = [] of Array(Grant::Columns::Type)
        expect_raises(Exception) { Grant::Query::Executor::Pluck(Parent).new("SELECT missing FROM parents", fields: ["missing"]).run_with_order_keys(0_u32, keys) }
        expect_raises(Exception) { Grant::Query::Executor::List(Parent).new("SELECT missing FROM parents").run_with_order_keys(0_u32, keys) }
      ensure
        Log.builder.unbind("grant.sql", :error, backend)
      end
      backend.entries.count(&.message.includes?("SELECT missing FROM parents")).should eq(2)
    end

    it "gives the same rows and keys again from the query cache" do
      id = Parent.create!(name: "a").id!
      Grant::QueryCache.cache do
        2.times do
          keys = [] of Array(Grant::Columns::Type)
          rows = executor_pluck.run_with_order_keys(1_u32, keys)
          rows.should eq([["a"]])
          keys.should eq([[id]])
          rows.first.clear
          keys.clear
        end
      end
    end
  end
end
