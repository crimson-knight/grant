require "spec"
require "../../../support/sqlite_engine/rowid_value_walk"

private alias RowidValue = Grant::SQLiteEngine::Query::RowidValue
private alias SQLError = Grant::SQLiteEngine::SQLError

describe Grant::SQLiteEngine::Query::RowidValue do
  it "takes every value for the row that C takes it for" do
    RowidValueWalk::CASES.size.should eq(52)
    RowidValueWalk.list_of_faults.should eq([] of String)
  end

  # A rule that is left out has to change an answer, or it proves nothing.
  RowidValue::Rules.values.each do |rule|
    it "gives a wrong row without the rule: #{rule.sentence}" do
      list_of_faults = RowidValueWalk.list_of_faults(without: rule)
      list_of_faults.should_not be_empty
      list_of_faults.each(&.should(start_with("Without \"#{rule.sentence}\" ")))
    end
  end

  describe ".sought" do
    it "finds the row of a whole number, as a number or as text" do
      [5_i64, 5.0, "5", "5.0"].each { |value| RowidValue.sought(value).should eq(5) }
    end

    context "at the boundary: the first and the last row a REAL can name" do
      it "names them" do
        RowidValue.sought(-9223372036854775808.0).should eq(Int64::MIN)
        RowidValue.sought("-9223372036854775808.0").should eq(Int64::MIN)
        RowidValue.sought(RowidValueWalk::LAST_REAL).should eq(RowidValueWalk::LAST_INTEGER)
      end
    end

    context "just past the boundary: the next REAL on each side" do
      it "names no row" do
        RowidValue.sought(-9223372036854777856.0).should be_nil
        RowidValue.sought(9223372036854775808.0).should be_nil
      end
    end
  end

  describe ".written" do
    it "takes a whole number, as a number or as text" do
      [5_i64, 5.0, "5", "5.0"].each { |value| RowidValue.written(value).should eq(5) }
    end

    context "at the boundary: -0.0 and the smallest integer as REAL" do
      it "takes both as their integer" do
        RowidValue.written(-0.0).should eq(0)
        RowidValue.written(-9223372036854775808.0).should eq(Int64::MIN)
      end
    end

    context "just past the boundary: the same two spelled in text" do
      it "takes neither, for a column stores both as REAL" do
        RowidValue.written("-0.0").should be_nil
        RowidValue.written("-9223372036854775808.0").should be_nil
      end
    end
  end

  describe ".written!" do
    it "gives the rowid" do
      RowidValue.written!("5").should eq(5)
    end

    context "at the boundary: -0.0" do
      it "gives row 0" do
        RowidValue.written!(-0.0).should eq(0)
      end
    end

    context "just past the boundary: a value that names no row" do
      it "fails with SQLite's message and code" do
        error = expect_raises(SQLError, "datatype mismatch") { RowidValue.written!("-0.0") }
        error.result_code.should eq(SQLError::MISMATCH)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::RowidValue::Rules do
  describe "#sentence" do
    it "says one rule in plain words" do
      RowidValue::Rules::TextIsRead.sentence.should eq("Text names the row of the number it spells.")
    end

    context "at the boundary: every single rule" do
      it "has a sentence of its own" do
        RowidValue::Rules.values.map(&.sentence).uniq!.size.should eq(RowidValue::Rules.values.size)
      end
    end

    context "just past the boundary: several rules at once" do
      it "gives their names" do
        RowidValue::Rules::All.sentence.should eq(RowidValue::Rules::All.to_s)
      end
    end
  end
end
