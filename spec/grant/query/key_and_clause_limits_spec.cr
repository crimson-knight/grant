require "../../spec_helper"

class NumberedLine < Grant::Base
  include Grant::CompositePrimaryKey
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table numbered_lines
  column page : Int64, primary: true, auto: false
  column position : Int64, primary: true, auto: false
  column label : String?
  composite_primary_key page, position
end

private def seed_line : NumberedLine
  NumberedLine.create!(page: 1_i64, position: 2_i64, label: "line")
end

describe Grant::Query::Builder do
  describe "#where_key" do
    before_all { NumberedLine.migrator.drop_and_create }
    before_each { NumberedLine.clear }

    it "matches one ordered pair" do
      seed_line
      NumberedLine.where_key({1_i64, 2_i64}).first!.label.should eq("line")
    end

    context "at the boundary: two key parts exactly" do
      it "resolves named parts independently of order and permits tuple lists on id" do
        seed_line
        NumberedLine.where_key({position: 2_i64, page: 1_i64}).count.should eq(1_i64)
        NumberedLine.where(id: {1_i64, 2_i64}).count.should eq(1_i64)
        NumberedLine.where(id: [{1_i64, 2_i64}]).count.should eq(1_i64)
      end

      it "accepts one direct update column" do
        line = seed_line
        line.update_columns(label: "changed").should be_true
        NumberedLine.where_key({1_i64, 2_i64}).first!.label.should eq("changed")
      end
    end

    context "just past the boundary: a missing or extra part, wrong name or scalar field" do
      it "refuses short and long positional keys" do
        expect_raises(ArgumentError, /\ANumberedLine is keyed by page, position; got 1 value\(s\)\z/) { NumberedLine.where_key({1_i64}) }
        expect_raises(ArgumentError, /\ANumberedLine is keyed by page, position; got 3 value\(s\)\z/) { NumberedLine.where_key({1_i64, 2_i64, 3_i64}) }
      end

      it "refuses short, long and misnamed key sets" do
        expect_raises(ArgumentError, /\ANumberedLine is keyed by page, position; got page\z/) { NumberedLine.where_key({page: 1_i64}) }
        expect_raises(ArgumentError, /\ANumberedLine is keyed by page, position; got page, position, extra\z/) { NumberedLine.where_key({page: 1_i64, position: 2_i64, extra: 3_i64}) }
        expect_raises(ArgumentError, /\AMissing key column position for NumberedLine\z/) { NumberedLine.where_key({page: 1_i64, other: 2_i64}) }
      end

      it "rejects key tuples on non-key fields and non-key list types" do
        expect_raises(ArgumentError, /\AA tuple value is only accepted for the composite primary key of NumberedLine \(where\(id: \{a, b\}\)\)\z/) { NumberedLine.where(label: {1_i64, 2_i64}) }
        expect_raises(ArgumentError, /\A"label" cannot be compared with key tuples on NumberedLine; only where\(id: \[\[a, b\], \.\.\.\]\) on a composite primary key is supported\z/) { NumberedLine.where(label: [{1_i64, 2_i64}]) }
        expect_raises(ArgumentError, /\ACannot build a key list from Float64 values\z/) { NumberedLine.all.where_tuples([:page], [{1.5}]) }
      end

      it "refuses no columns for a composite write" do
        line = seed_line
        expect_raises(ArgumentError, /\ANo columns given to update_columns\z/) { line.update_columns(Grant::ModelArgs.new) }
        NumberedLine.where_key({1_i64, 2_i64}).first!.label.should eq("line")
      end
    end
  end

  describe "#with_recursive" do
    it "accepts a top-level FROM in a guarded step" do
      Review.all.with_recursive(:walk, "SELECT 1 AS n", "SELECT n + 1 FROM walk").to_sql.should contain("grant_depth")
    end

    context "at the boundary: explicit opt-out and a nested ordering term" do
      it "requires explicit permission to omit the guard" do
        Review.all.with_recursive(:walk, "SELECT 1", unguarded: true).to_sql.should contain("SELECT 1")
        Grant::Query::CommonTableExpressions.guard_step("SELECT (SELECT id FROM reviews ORDER BY id LIMIT 1) FROM walk", 1).should contain("grant_depth")
      end
    end

    context "just past the boundary: absent FROM or a forbidden top-level keyword" do
      it "rejects an unguarded request and a missing FROM" do
        expect_raises(ArgumentError, /\Awith_recursive: pass unguarded: true to use a recursive CTE without the depth guard\z/) { Review.all.with_recursive(:walk, "SELECT 1", unguarded: false) }
        expect_raises(ArgumentError, /\Awith_recursive: the recursive term must be SELECT \.\.\. FROM <cte> \.\.\.\z/) { Grant::Query::CommonTableExpressions.guard_step("", 1) }
      end

      it "refuses each unsupported outer word" do
        %w[GROUP ORDER LIMIT OFFSET FETCH HAVING WINDOW UNION INTERSECT EXCEPT FOR].each do |word|
          expect_raises(ArgumentError, /\Awith_recursive: the recursive term cannot contain #{word} at its top level\z/) do
            Grant::Query::CommonTableExpressions.guard_step("SELECT n FROM walk #{word}", 1)
          end
        end
      end
    end
  end

  describe "#json_contains" do
    it "accepts one key on a declared field" do
      Review.all.json_contains(:name, {"a" => 1}).to_sql.should contain("name")
    end

    context "at the boundary: an empty key and one qualifier" do
      it "accepts an empty member name in a JSON document" do
        Review.all.json_contains("reviews.name", {"" => 1}).to_sql.should contain("name")
      end
    end

    context "just past the boundary: an invalid field or a quote in a key" do
      it "distinguishes a blank field, missing column and unknown table" do
        expect_raises(ArgumentError, /\AInvalid query field ""\z/) { Review.all.json_contains("", {"a" => 1}) }
        expect_raises(ArgumentError, /\AUnknown query field "missing" for Review\z/) { Review.all.json_contains(:missing, {"a" => 1}) }
        expect_raises(ArgumentError, /\AUnknown query table "other" for Review\z/) { Review.all.json_contains("other.name", {"a" => 1}) }
      end

      if CURRENT_ADAPTER == "sqlite"
        it "rejects an embedded double quote in a SQLite key" do
          expect_raises(ArgumentError, /\AInvalid JSON key "a\\"b"\z/) { Review.all.json_contains(:name, {"a\"b" => 1}) }
        end

        it "reports the SQLite array capability before checking the operator" do
          expect_raises(Grant::Schema::UnsupportedOperation, /\Aarray_length need PostgreSQL array columns; SQLITE has no array type\z/) { Review.all.array_length(:name, 1, :missing) }
        end
      end
    end
  end
end
