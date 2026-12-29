require "../../spec_helper"

private alias Scanner = Grant::Schema::TableRebuild::Scanner

describe Grant::Schema::TableRebuild::Scanner do
  describe ".fk_columns" do
    it "gives the columns of the first list" do
      Scanner.fk_columns("CONSTRAINT c FOREIGN KEY (author_id, kind) REFERENCES a (id, kind)").should eq(["author_id", "kind"])
    end

    it "reads names as SQLite does, with A to Z in lowercase" do
      Scanner.fk_columns(%q[UNIQUE ("Author", `B c`, [D,e], 'f' COLLATE NOCASE DESC, "É") -- (x)]).should eq(["author", "b c", "d,e", "'f' collate nocase desc", "É"])
      Scanner.fk_columns("FOREIGN KEY /* (x) */ (a) REFERENCES t").should eq(["a"])
    end

    context "at the boundary: one column" do
      it "gives it" { Scanner.fk_columns("UNIQUE (a)").should eq(["a"]) }
    end

    context "just past the boundary: no column" do
      it "gives none" { Scanner.fk_columns("UNIQUE ()").should be_empty }
    end
  end

  describe "the condition of a CHECK" do
    it "is the text inside the first parentheses that are not in a comment or a name" do
      {
        "CONSTRAINT c CHECK (a > 0 AND (b < ')'))"   => "a > 0 AND (b < ')')",
        %q{CONSTRAINT "c (1)" /* ( */ CHECK (a > 0)} => "a > 0",
        "CHECK ()"                                   => "",
        "a > 0"                                      => "a > 0",
      }.each { |text, expected| Scanner.check_expression(text).should eq(expected), text }
    end
  end

  describe ".normalize" do
    it "gives one form to two spellings of a condition" do
      Scanner.normalize("( Price>0\n AND /* always */ kind = 'A' )").should eq(Scanner.normalize("price > 0 and kind='A'"))
    end

    it "keeps texts, and letters outside A to Z, as they are" do
      Scanner.normalize("kind = 'A'").should_not eq(Scanner.normalize("kind = 'a'"))
      Scanner.normalize("kind = 'a  b'").should_not eq(Scanner.normalize("kind = 'a b'"))
      Scanner.normalize("É > 0").should_not eq(Scanner.normalize("é > 0"))
    end

    context "at the boundary: one word" do
      it "gives the word" { Scanner.normalize("((A))").should eq("a") }
    end

    context "just past the boundary: no word" do
      it "is empty" { Scanner.normalize(" -- a").should be_empty }
    end
  end
end
