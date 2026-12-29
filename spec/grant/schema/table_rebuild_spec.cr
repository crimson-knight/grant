require "log/spec"
require "../../spec_helper"

private alias Rebuild = Grant::Schema::TableRebuild

private def rebuild(body : String, indexes : Array(String) = [] of String) : Rebuild
  Rebuild.new("t", "CREATE TABLE t(#{body})", indexes)
end

# The texts of the columns and constraints of *rebuild*.
private def texts(rebuild : Rebuild) : Array(String)
  rebuild.items.map(&.text)
end

# The CREATE TABLE that *rebuild* runs.
private def create(rebuild : Rebuild) : String
  rebuild.statements[2]
end

describe Grant::Schema::TableRebuild do
  describe "#items" do
    it "reads the columns and constraints in order" do
      items = rebuild(%(id INTEGER, "check" TEXT, a DECIMAL(10, 2) DEFAULT ',', CONSTRAINT "one a" UNIQUE (a), CHECK (a > 0), foreign key (a) REFERENCES p, PRIMARY KEY (id))).items
      items.map { |item| {item.kind, item.name} }.should eq([
        {:column, "id"}, {:column, "check"}, {:column, "a"}, {:unique, "one a"}, {:check, nil}, {:foreign_key, nil}, {:primary_key, nil},
      ])
    end

    it "reads constraints without a comma between them, as SQLite does" do
      items = rebuild("a INT CHECK (a > 0) UNIQUE, CONSTRAINT x CONSTRAINT y CHECK (a > 1) UNIQUE (a) CONSTRAINT z").items
      items.map { |item| {item.kind, item.name, item.text} }.should eq([
        {:column, "a", "a INT CHECK (a > 0) UNIQUE"}, {:check, "y", "CONSTRAINT x CONSTRAINT y CHECK (a > 1)"}, {:unique, nil, "UNIQUE (a) CONSTRAINT z"},
      ])
    end

    context "at the boundary: one column" do
      it "reads it" { rebuild("a").items.map(&.name).should eq(["a"]) }
    end

    context "just past the boundary: a text without a closed list" do
      it "raises" do
        expect_raises(Grant::Schema::InvalidDefinition, "Cannot read the definition of 't'") { Rebuild.new("t", "CREATE TABLE t(a INT") }
        expect_raises(Grant::Schema::InvalidDefinition, "Cannot read the definition of 't'") { Rebuild.new("t", "CREATE TABLE t") }
      end
    end
  end

  describe "#add_column" do
    it "puts the column after the others and before the constraints" do
      change = rebuild("a INT, UNIQUE (a)")
      change.add_column("b INT")
      texts(change).should eq(["a INT", "b INT", "UNIQUE (a)"])
    end

    context "at the boundary: a name that differs from a column in the case of é" do
      it "takes it" do
        change = rebuild(%("é" INT))
        change.add_column(%("É" INT))
        change.column_names.should eq(["é", "É"])
      end
    end

    context "just past the boundary: a name that differs from a column in the case of A" do
      it "raises" do
        expect_raises(Grant::Schema::InvalidDefinition, "Column 'A' already exists in 't'") { rebuild("a INT").add_column("A INT") }
      end
    end
  end

  describe "#change_column" do
    it "gives the block the text of the column and keeps what it returns" do
      change = rebuild("a INT NOT NULL, b INT")
      change.change_column("A") { |old| old.sub("INT", "TEXT") }
      texts(change).should eq(["a TEXT NOT NULL", "b INT"])
    end

    context "at the boundary: the column É beside é" do
      it "changes É alone" do
        change = rebuild(%("é" INT, "É" INT))
        change.change_column("É") { %("É" TEXT) }
        texts(change).should eq([%("é" INT), %("É" TEXT)])
      end
    end

    context "just past the boundary: É where the table has é" do
      it "raises" do
        expect_raises(Grant::Schema::InvalidDefinition, "Column 'É' does not exist in 't'") { rebuild(%("é" INT)).change_column("É", &.itself) }
      end
    end
  end

  describe "#remove_column" do
    it "takes out the column and what names it, and nothing else" do
      change = rebuild("id INTEGER, email TEXT, channel TEXT, CHECK (channel <> 'email'), UNIQUE (email), UNIQUE (channel)", ["CREATE INDEX i ON t(email)", "CREATE INDEX j ON t(channel || 'email')"])
      change.remove_column("email")
      texts(change).should eq(["id INTEGER", "channel TEXT", "CHECK (channel <> 'email')", "UNIQUE (channel)"])
      change.statements.select(&.starts_with?("CREATE INDEX")).should eq(["CREATE INDEX j ON t(channel || 'email')"])
    end

    it "raises when the primary key names the column" do
      expect_raises(Grant::Schema::InvalidDefinition, "Cannot remove 'b': it is part of the primary key of 't'") { rebuild("a INT, b INT, PRIMARY KEY (a, b)").remove_column("b") }
    end

    it "changes nothing when it raises, and can take out another column afterward" do
      change = rebuild("a INT, b INT, c INT, UNIQUE (b), PRIMARY KEY (a, b), CHECK (b > 0)", ["CREATE INDEX i ON t(b)", "CREATE INDEX j ON t(c)"])
      expect_raises(Grant::Schema::InvalidDefinition, "Cannot remove 'b': it is part of the primary key of 't'") { change.remove_column("b") }
      texts(change).should eq(["a INT", "b INT", "c INT", "UNIQUE (b)", "PRIMARY KEY (a, b)", "CHECK (b > 0)"])
      change.removed_columns.should be_empty

      change.remove_column("c")
      statements = [] of String
      lines = [] of String
      Log.capture("grant", :warn) do |logs|
        statements = change.statements
        logs.@entries.each { |entry| lines << entry.message }
      end
      statements.select(&.starts_with?("CREATE INDEX")).should eq(["CREATE INDEX i ON t(b)"])
      lines.should eq(["Removing the column 'c' of 't' also removes the index 'j', which uses it"])
    end

    context "at the boundary: a constraint that names it by its last entry" do
      it "takes it out" do
        change = rebuild("a INT, b INT, UNIQUE (a, B)")
        change.remove_column("b")
        texts(change).should eq(["a INT"])
      end
    end

    context "just past the boundary: a constraint whose last entry has one letter more" do
      it "keeps it" do
        change = rebuild("a INT, b INT, bb INT, UNIQUE (a, bb)")
        change.remove_column("b")
        texts(change).should eq(["a INT", "bb INT", "UNIQUE (a, bb)"])
      end

      it "raises when no column has the name" do
        expect_raises(Grant::Schema::InvalidDefinition, "Column 'É' does not exist in 't'") { rebuild(%("é" TEXT, a INT)).remove_column("É") }
      end
    end
  end

  describe "#remove_foreign_key" do
    it "takes out the one with these columns or this name" do
      change = rebuild("a INT, b INT, CONSTRAINT x FOREIGN KEY (a, b) REFERENCES p, CONSTRAINT y FOREIGN KEY (b) REFERENCES p")
      change.remove_foreign_key(columns: ["A", "b"]).should eq(1)
      change.remove_foreign_key(name: "Y").should eq(1)
      change.remove_foreign_key(columns: ["a"]).should eq(0)
      texts(change).should eq(["a INT", "b INT"])
    end

    it "takes a REFERENCES off its column" do
      change = rebuild("a INT REFERENCES p(id) ON DELETE CASCADE, b INT REFERENCES p")
      change.remove_foreign_key(columns: ["A"]).should eq(1)
      texts(change).should eq(["a INT", "b INT REFERENCES p"])
    end

    context "at the boundary: the key of É beside the key of é" do
      it "takes out the one of É" do
        change = rebuild(%("é" INT, "É" INT, FOREIGN KEY ("é") REFERENCES p, FOREIGN KEY ("É") REFERENCES p))
        change.remove_foreign_key(columns: ["É"]).should eq(1)
        texts(change).last.should eq(%(FOREIGN KEY ("é") REFERENCES p))
      end
    end

    context "just past the boundary: one column more than the key has" do
      it "takes out nothing" do
        change = rebuild("a INT, b INT, FOREIGN KEY (a) REFERENCES p")
        change.remove_foreign_key(columns: ["a", "b"]).positive?.should be_false
        texts(change).size.should eq(3)
      end
    end
  end

  describe "#remove_check" do
    it "takes out the one with this condition or this name" do
      change = rebuild("a INT, CHECK (a <> 'X'), CHECK (a <> 'x'), CONSTRAINT y CHECK (a > 1)")
      change.remove_check(expression: "A<>'x'").should eq(1)
      change.remove_check(name: "Y").should eq(1)
      texts(change).should eq(["a INT", "CHECK (a <> 'X')"])
    end

    context "at the boundary: a condition with other spaces, letters and parentheses" do
      it "is the same condition" do
        rebuild("a INT, CHECK (a > 0 /* yes */)").remove_check(expression: "( A>0 )").should eq(1)
      end
    end

    context "just past the boundary: a condition with another number" do
      it "takes out nothing" do
        change = rebuild("a INT, CHECK (a > 0)")
        change.remove_check(expression: "a > 1").positive?.should be_false
        texts(change).size.should eq(2)
      end
    end
  end

  describe "#remove_unique" do
    it "takes out the one with these columns or this name" do
      change = rebuild("a INT, b INT, UNIQUE (a), UNIQUE (b), CONSTRAINT x UNIQUE (b, a)")
      change.remove_unique(columns: ["B"]).should eq(1)
      change.remove_unique(name: "X").should eq(1)
      texts(change).should eq(["a INT", "b INT", "UNIQUE (a)"])
    end

    context "at the boundary: every column in its order" do
      it "takes it out" { rebuild("a INT, b INT, UNIQUE (a, b)").remove_unique(columns: ["a", "b"]).should eq(1) }
    end

    context "just past the boundary: the columns in another order" do
      it "takes out nothing" do
        change = rebuild("a INT, b INT, UNIQUE (a, b)")
        change.remove_unique(columns: ["b", "a"]).positive?.should be_false
        texts(change).size.should eq(3)
      end
    end
  end

  describe "#statements" do
    it "keeps the comments, each beside its column or constraint" do
      change = rebuild("a INT, -- before b\n b INT /* the second */, c INT -- the third\n, UNIQUE (a) -- one, and (only one\n")
      change.remove_column("b")
      create(change).should eq(<<-SQL)
        CREATE TABLE "__grant_rebuild_t" (
          a INT,
          c INT
          -- the third
          ,
          UNIQUE (a)
          -- one, and (only one
        \x20\x20
        )
        SQL
    end

    it "writes a CHECK without the name of the table" do
      create(rebuild("a INT, CHECK (t.a > 0)")).should eq(%(CREATE TABLE "__grant_rebuild_t" (\n  a INT,\n  CHECK (a > 0)\n)))
    end

    it "keeps what follows the columns" do
      change = Rebuild.new("t", "CREATE TABLE t(a INT PRIMARY KEY) WITHOUT ROWID, STRICT")
      create(change).should end_with(") WITHOUT ROWID, STRICT")
    end

    it "copies the columns that were there before the change" do
      change = rebuild(%(a INT, "é" INT, "É" INT, b INT))
      change.remove_column("B")
      change.add_column("d INT")
      change.statements[3].should eq(%(INSERT INTO "__grant_rebuild_t" ("a", "é", "É") SELECT "a", "é", "É" FROM "t"))
    end

    it "logs one line about each constraint and index that went, and none about the others" do
      lines = [] of String
      Log.capture("grant", :warn) do |logs|
        change = rebuild("a INT, b INT, UNIQUE (a), CONSTRAINT x CHECK (a > b), CHECK (b > 0)", ["CREATE INDEX i ON t(b)", "CREATE INDEX j ON t(a)"])
        change.remove_column("a")
        change.statements
        logs.@entries.each { |entry| lines << entry.message }
      end
      lines.should eq([
        "Removing the column 'a' of 't' also removes the constraint UNIQUE (a), which uses it",
        "Removing the column 'a' of 't' also removes the constraint 'x', which uses it",
        "Removing the column 'a' of 't' also removes the index 'j', which uses it",
      ])
    end

    context "at the boundary: another column's definition with the name in a text" do
      it "removes the column" do
        change = rebuild("a INT, b INT CHECK (b <> 'a')")
        change.remove_column("a")
        create(change).should eq(%(CREATE TABLE "__grant_rebuild_t" (\n  b INT CHECK (b <> 'a')\n)))
      end
    end

    context "just past the boundary: another column's definition that names the column" do
      it "raises" do
        {"b INT CHECK (b > a)", "b INT AS (a + 1)", "b INT REFERENCES t(a)"}.each do |column|
          change = rebuild("a INT, #{column}")
          change.remove_column("a")
          expect_raises(Grant::Schema::InvalidDefinition, "Cannot remove 'a': the definition of the column 'b' of 't' uses it") { change.statements }
        end
      end
    end
  end
end
