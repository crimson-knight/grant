require "../../spec_helper"

describe Grant::Query::SqlExpression do
  describe "#validate!" do
    it "allows quoted punctuation and doubled quotes" do
      Grant::Query::SqlExpression.validate!(" 'a'';--/*)b' ").should eq("'a'';--/*)b'")
    end

    context "at the boundary: one character and balanced nesting" do
      it "returns one term at depth zero and after a closing parenthesis" do
        Grant::Query::SqlExpression.validate!(" x ").should eq("x")
        Grant::Query::SqlExpression.validate!("((x))").should eq("((x))")
      end
    end

    context "just past the boundary: empty term or one unpaired delimiter" do
      it "rejects blank terms and a single separator" do
        expect_raises(ArgumentError, /\ASQL expression cannot be blank\z/) { Grant::Query::SqlExpression.validate!("") }
        expect_raises(ArgumentError, /\ASQL expression cannot be blank\z/) { Grant::Query::SqlExpression.validate!(" \n") }
        expect_raises(ArgumentError, /\ASQL expression cannot contain a statement separator: "x;"\z/) { Grant::Query::SqlExpression.validate!("x;") }
      end

      it "refuses either unbalanced direction and an open quote" do
        expect_raises(ArgumentError, /\ASQL expression has unbalanced parentheses: "x\)"\z/) { Grant::Query::SqlExpression.validate!("x)") }
        expect_raises(ArgumentError, /\ASQL expression has unbalanced parentheses: "\(x"\z/) { Grant::Query::SqlExpression.validate!("(x") }
        expect_raises(ArgumentError, /\ASQL expression has an unterminated quote: "'x"\z/) { Grant::Query::SqlExpression.validate!("'x") }
      end

      it "rejects each unquoted comment marker" do
        expect_raises(ArgumentError, /\ASQL expression cannot contain a comment marker: "x--"\z/) { Grant::Query::SqlExpression.validate!("x--") }
        expect_raises(ArgumentError, /\ASQL expression cannot contain a comment marker: "x\/\*"\z/) { Grant::Query::SqlExpression.validate!("x/*") }
        expect_raises(ArgumentError, /\ASQL expression cannot contain a comment marker: "x\*\/"\z/) { Grant::Query::SqlExpression.validate!("x*/") }
      end
    end
  end
end

describe Grant::Sanitization do
  describe "#sanitize_sql_array" do
    it "substitutes the only named bind" do
      Grant::Sanitization.sanitize_sql_array(["id = :id", {id: 3}]).should eq("id = 3")
    end

    context "at the boundary: one string with no slots and nullable binds" do
      it "keeps a single term, an empty string and a nil literal distinct" do
        Grant::Sanitization.sanitize_sql_array(["id"]).should eq("id")
        Grant::Sanitization.quote("").should eq("''")
        Grant::Sanitization.quote(nil).should eq("NULL")
      end
    end

    context "just past the boundary: no statement, missing name or unsupported value" do
      it "refuses empty input and missing binds" do
        expect_raises(ArgumentError, /\Asanitize_sql_array requires a non-empty array\z/) { Grant::Sanitization.sanitize_sql_array([] of String) }
        expect_raises(ArgumentError, /\AMissing value for named bind :id in: id = :id\z/) { Grant::Sanitization.sanitize_sql_array(["id = :id", {other: 1}]) }
      end

      it "refuses a list as a scalar literal" do
        expect_raises(ArgumentError, /\AGrant::Sanitization cannot quote value of type Array\(Int32\)\z/) { Grant::Sanitization.quote([1]) }
      end
    end
  end
end
