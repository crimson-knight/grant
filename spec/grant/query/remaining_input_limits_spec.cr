require "../../spec_helper"
require "../../../src/grant/regex/sqlite_regexp_function"

describe Grant::Querying do
  before_all { Review.migrator.drop_and_create }
  before_each do
    Review.clear
    Review.create!(upvotes: 1_i64)
  end

  describe "#count_by_sql" do
    it "converts a numeric string" do
      Review.count_by_sql("SELECT '42'").should eq(42_i64)
    end

    context "at the boundary: signed integer results and NULL" do
      it "reads both endpoints and defaults a null count to zero" do
        Review.count_by_sql("SELECT '-9223372036854775808'").should eq(Int64::MIN)
        Review.count_by_sql("SELECT '9223372036854775807'").should eq(Int64::MAX)
        Review.count_by_sql("SELECT NULL").should eq(0_i64)
      end
    end

    context "just past the boundary: nonnumeric and empty text" do
      it "rejects an empty value or one extra nonnumeric character" do
        expect_raises(ArgumentError, /\Acount_by_sql did not return a numeric value\z/) { Review.count_by_sql("SELECT ''") }
        expect_raises(ArgumentError, /\Acount_by_sql did not return a numeric value\z/) { Review.count_by_sql("SELECT '1x'") }
      end
    end
  end

  describe "#find_each" do
    it "accepts a single WHERE" do
      Review.find_each("WHERE upvotes = 1").to_a.size.should eq(1)
    end

    context "at the boundary: omitted and blank filters" do
      it "batches the full relation" do
        Review.find_each.to_a.size.should eq(1)
        Review.find_in_batches(" ").to_a.size.should eq(1)
      end
    end

    context "just past the boundary: an extra trailing clause" do
      it "requires pagination and ordering on the relation" do
        ["ORDER BY id", "LIMIT 1", "OFFSET 1"].each do |clause|
          expect_raises(ArgumentError, /\Afind_each\/find_in_batches accept only a WHERE clause; use order, limit and offset on the relation instead\z/) { Review.find_each(clause) }
          expect_raises(ArgumentError, /\Afind_each\/find_in_batches accept only a WHERE clause; use order, limit and offset on the relation instead\z/) { Review.find_in_batches(clause) }
        end
      end
    end
  end

  describe "#touch" do
    it "touches a specified time field" do
      Review.all.first!.touch(:created_at).should be_true
    end

    context "at the boundary: exactly one matching timestamp" do
      it "keeps the explicit time" do
        stamp = Time.utc(2025, 1, 1)
        Review.all.first!.touch(:created_at, time: stamp)
        Review.all.first!.created_at.should eq(stamp)
      end
    end

    context "just past the boundary: no update timestamp" do
      it "names the absent timestamp set" do
        expect_raises(ArgumentError, /\ANo timestamp columns are available to touch\z/) { Review.all.first!.touch }
      end
    end
  end
end

describe Grant::SQLite3::RegexpFunction do
  describe "#call" do
    it "matches a single character" do
      Grant::SQLite3::RegexpFunction.call(["a", "a"] of Grant::SQLite3::Engine::Value).should eq(1_i64)
    end

    context "at the boundary: two arguments, empty text or NULL" do
      it "distinguishes an empty pattern from a missing value" do
        Grant::SQLite3::RegexpFunction.call(["", ""] of Grant::SQLite3::Engine::Value).should eq(1_i64)
        Grant::SQLite3::RegexpFunction.call(["a", ""] of Grant::SQLite3::Engine::Value).should eq(0_i64)
        Grant::SQLite3::RegexpFunction.call(["a", nil] of Grant::SQLite3::Engine::Value).should be_nil
        Grant::SQLite3::RegexpFunction.call([nil, "a"] of Grant::SQLite3::Engine::Value).should be_nil
      end
    end

    context "just past the boundary: zero, one or three values and invalid UTF-8" do
      it "states the exact number of arguments" do
        expect_raises(ArgumentError, /\Aregexp expects 2 arguments, got 0\z/) { Grant::SQLite3::RegexpFunction.call([] of Grant::SQLite3::Engine::Value) }
        expect_raises(ArgumentError, /\Aregexp expects 2 arguments, got 1\z/) { Grant::SQLite3::RegexpFunction.call(["a"] of Grant::SQLite3::Engine::Value) }
        expect_raises(ArgumentError, /\Aregexp expects 2 arguments, got 3\z/) { Grant::SQLite3::RegexpFunction.call(["a", "a", "a"] of Grant::SQLite3::Engine::Value) }
      end

      it "requires valid UTF-8 on both sides" do
        expect_raises(ArgumentError, /\Aregexp: argument is not valid UTF-8\z/) { Grant::SQLite3::RegexpFunction.call([Bytes[0xff], "a"] of Grant::SQLite3::Engine::Value) }
        expect_raises(ArgumentError, /\Aregexp: argument is not valid UTF-8\z/) { Grant::SQLite3::RegexpFunction.call(["a", Bytes[0xff]] of Grant::SQLite3::Engine::Value) }
      end
    end
  end
end

describe Grant::SQLite3::Engine do
  describe "#named" do
    it "selects the configured backend" do
      Grant::SQLite3::Engine.named(GRANT_SQLITE_ENGINE).should be_a(Grant::SQLite3::Engine)
    end

    context "at the boundary: both compiled engines" do
      it "resolves each named engine independently" do
        Grant::SQLite3::Engine.named(:grant).should_not eq(Grant::SQLite3::Engine.named(:libsqlite3))
      end
    end

    context "just past the boundary: unsupported engine name" do
      it "names the two accepted symbols" do
        expect_raises(ArgumentError, /\Asqlite_engine must be :libsqlite3 or :grant \(got :other\)\z/) { Grant::SQLite3::Engine.named(:other) }
      end
    end
  end
end

describe Grant::Type do
  describe "#convert_type" do
    it "accepts a document with one scalar" do
      Grant::Type.convert_type("[1]", JSON::Any).to_json.should eq("[1]")
    end

    context "at the boundary: empty containers" do
      it "accepts an empty array and an empty object" do
        Grant::Type.convert_type("[]", JSON::Any).to_json.should eq("[]")
        Grant::Type.convert_type("{}", JSON::Any?).to_json.should eq("{}")
      end
    end

    context "just past the boundary: empty or truncated document and an unsupported condition" do
      it "refuses blank and truncated JSON" do
        expect_raises(ArgumentError, /\AInvalid JSON: [^\n]+\z/) { Grant::Type.convert_type("", JSON::Any) }
        expect_raises(ArgumentError, /\AInvalid JSON: [^\n]+\z/) { Grant::Type.convert_type("[", JSON::Any?) }
      end

      it "rejects an unsupported document value" do
        expect_raises(ArgumentError, /\AA Char cannot be part of a JSON document condition\z/) { Review.all.add_json_condition(:and, "name", {key: 'x'}) }
      end
    end
  end
end
