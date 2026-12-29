require "spec"
require "../../../support/sqlite_engine/default_constant_walk"

private alias DefaultConstant = Grant::SQLiteEngine::Query::DefaultConstant
private alias Affinity = Grant::SQLiteEngine::Affinity
private alias Value = Grant::SQLiteEngine::Value

# What DEFAULT *sql* stands for in a column of *affinity*, or :none.
private def constant(sql : String, affinity : Affinity = Affinity::Blob) : Value | Symbol
  constant = DefaultConstant.of(Grant::SQLiteEngine::SQL::Parser.parse_default(sql).expression, affinity)
  constant ? constant.value : :none
end

private def column(sql : String) : Grant::SQLiteEngine::ColumnDefinition
  Grant::SQLiteEngine::TableDefinition.parse("CREATE TABLE t(#{sql})").list_of_columns.last
end

describe Grant::SQLiteEngine::Query::DefaultConstant do
  it "reads every sign, parenthesis, literal and column type as C does" do
    DefaultConstantWalk::CASES.size.should eq(1195)
    DefaultConstantWalk.default_count.should be > 5000
    DefaultConstantWalk.list_of_faults.first(12).should eq([] of String)
  end

  it "gives rows older than the column the same value through the stored schema" do
    DefaultConstantWalk.list_of_schema_faults.first(12).should eq([] of String)
  end

  # A rule that is left out has to change an answer, or it proves nothing.
  DefaultConstant::Rules.values.each do |rule|
    it "reads a default wrong without the rule: #{rule.sentence}" do
      list_of_faults = DefaultConstantWalk.list_of_faults(without: rule)
      list_of_faults.should_not be_empty
      list_of_faults.each(&.should(start_with("Without \"#{rule.sentence}\" ")))
    end
  end

  describe ".of" do
    it "reads a signed literal inside parentheses" do
      constant("(-(7))").should eq(-7_i64)
      constant("(-(7))", Affinity::Text).should eq("-7")
    end

    context "at the boundary: the smallest and the largest integer" do
      it "keeps both as integers" do
        constant("(-(9223372036854775808))").should eq(Int64::MIN)
        constant("9223372036854775807").should eq(Int64::MAX)
      end
    end

    context "just past the boundary: the next integer on each side" do
      it "reads a REAL, which a TEXT column keeps as digits" do
        constant("-9223372036854775809").should eq(-9223372036854775808.0)
        constant("9223372036854775808").should eq(9223372036854775808.0)
        constant("9223372036854775808", Affinity::Text).should eq("9223372036854775808")
      end
    end

    it "has no constant for a clause that SQLite runs for each row" do
      constant("(1 + 1)").should eq(:none)
      constant("CURRENT_TIMESTAMP").should eq(:none)
    end
  end
end

describe Grant::SQLiteEngine::Query::DefaultConstant::Rules do
  describe "#sentence" do
    it "says one rule in plain words" do
      DefaultConstant::Rules::PlusKeepsTheValue.sentence.should eq("A plus sign changes nothing.")
    end

    context "at the boundary: every single rule" do
      it "has a sentence of its own" do
        DefaultConstant::Rules.values.map(&.sentence).uniq!.size.should eq(DefaultConstant::Rules.values.size)
      end
    end

    context "just past the boundary: several rules at once" do
      it "gives their names" do
        DefaultConstant::Rules::All.sentence.should eq(DefaultConstant::Rules::All.to_s)
      end
    end
  end
end

describe Grant::SQLiteEngine::TableDefinition do
  describe ".parse" do
    it "keeps a default that is no constant as it was written" do
      column("a DEFAULT ( 1+1 ) NOT NULL").default_expression.should eq("( 1+1 )")
      column("a DEFAULT ( 1+1 ) NOT NULL").default_value.should be_nil
      column("a DEFAULT 'é' NOT NULL").default_value.should eq("é")
    end

    context "at the boundary: a STRICT table, whose options come after the default" do
      it "keeps the default of an ANY column as given" do
        table = Grant::SQLiteEngine::TableDefinition.parse("CREATE TABLE t(a ANY DEFAULT '7') STRICT")
        table.list_of_columns.last.default_value.should eq("7")
        column("a ANY DEFAULT '7'").default_value.should eq(7_i64)
      end
    end

    context "just past the boundary: a DEFAULT without a value" do
      it "calls the statement malformed" do
        expect_raises(Grant::SQLiteEngine::SchemaTokenizer::Malformed, "expected )") { column("a DEFAULT") }
        expect_raises(Grant::SQLiteEngine::SchemaTokenizer::Malformed, "syntax error") { column("a DEFAULT (1 +)") }
      end
    end
  end
end

describe Grant::SQLiteEngine::SQL::Parser do
  describe ".parse_default" do
    it "reads what follows the word DEFAULT" do
      Grant::SQLiteEngine::SQL::Parser.parse_default("(1 + 1)").to_sql.should eq("DEFAULT (1 + 1)")
    end

    context "at the boundary: one word" do
      it "takes it for text, and TRUE for a truth value" do
        constant("active").should eq("active")
        constant("true").should eq(1_i64)
        constant(%("true")).should eq("true")
      end
    end

    context "just past the boundary: a second word" do
      it "fails as SQLite does" do
        expect_raises(Grant::SQLiteEngine::SQL::ParseError, %(near "user": syntax error)) do
          Grant::SQLiteEngine::SQL::Parser.parse_default("active user")
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Affinity do
  describe ".from_cast_type" do
    it "reads a type name as a column does" do
      Affinity.from_cast_type("VARCHAR(20)").should eq(Affinity::Text)
    end

    context "at the boundary: the shortest names" do
      it "reads INT as an integer and one letter as a number" do
        Affinity.from_cast_type("INT").should eq(Affinity::Integer)
        Affinity.from_cast_type("x").should eq(Affinity::Numeric)
      end
    end

    context "just past the boundary: no name at all" do
      it "makes a number, where a column without a type keeps the value" do
        Affinity.from_cast_type("").should eq(Affinity::Numeric)
        Affinity.from_declared_type("").should eq(Affinity::Blob)
      end
    end
  end
end
