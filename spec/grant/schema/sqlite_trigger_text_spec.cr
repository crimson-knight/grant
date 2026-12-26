require "spec"
require "../../../src/grant/schema/sqlite_trigger_text"

describe Grant::Schema::SqliteTriggerText do
  text = Grant::Schema::SqliteTriggerText

  describe ".tokens" do
    it "splits comments, strings, names and words, and loses no character" do
      sql = %(a_1$ü -- "x" 'y'\n/* b ** ' */ 'it''s' "a""b" `c``d` [e "f] x'0A' /* open "g")
      list = text.tokens(sql)
      list.join.should eq sql
      list.should contain "a_1$ü"
      list.should contain %(-- "x" 'y')
      list.should contain "/* b ** ' */"
      list.should contain %("a""b")
      list.should contain "`c``d`"
      list.should contain %([e "f])
    end

    context "at the boundary: a quoted name with nothing in it" do
      it "is one token" do
        text.tokens(%("")).should eq [%("")]
      end
    end

    context "just past the boundary: no text" do
      it "has no token" do
        text.tokens("").should be_empty
      end
    end
  end

  describe ".header" do
    it "reads the event, the columns and the table" do
      insert = text.header("CREATE TRIGGER tr BEFORE INSERT ON p BEGIN SELECT 1; END").should_not be_nil
      {insert.event.insert?, insert.update_columns, insert.schema, insert.table}.should eq({true, [] of String, nil, "p"})
      update = text.header(%(CREATE TRIGGER "insert" instead of update of a, "b c",[on] on main . "p.q" when 1 BEGIN SELECT 1; END)).should_not be_nil
      {update.event.update?, update.update_columns, update.schema, update.table}.should eq({true, ["a", %("b c"), "[on]"], "main", %("p.q")})
    end

    context "at the boundary: only an event and a table" do
      it "reads them" do
        header = text.header("CREATE TRIGGER delete_x /* INSERT ON x */ DELETE ON p").should_not be_nil
        {header.event.delete?, header.table}.should eq({true, "p"})
      end
    end

    context "just past the boundary: a text that ends before the table" do
      it "is nil" do
        text.header("CREATE TRIGGER tr DELETE ON").should be_nil
        text.header("CREATE TRIGGER tr DELETE").should be_nil
        text.header("CREATE TRIGGER tr").should be_nil
      end
    end
  end

  describe ".create_in" do
    it "names the schema before the trigger or view" do
      text.create_in("CREATE TRIGGER tr AFTER INSERT ON p BEGIN SELECT 1; END", %(a"b)).should eq %(CREATE TRIGGER "a""b".tr AFTER INSERT ON p BEGIN SELECT 1; END)
      text.create_in("CREATE VIEW v AS SELECT 'CREATE VIEW x'", "temp").should eq "CREATE TEMP VIEW v AS SELECT 'CREATE VIEW x'"
    end
  end

  describe ".double_quoted and .with_strict_names" do
    it "find and rewrite the given names in double quotes only" do
      sql = %(SELECT "Gone", 'gone "gone"', gone, [gone], "a`b", "other" -- "gone")
      text.double_quoted(sql, ["gone", "a`b"]).should eq ["Gone", "a`b"]
      text.with_strict_names(sql, ["gone", "a`b"]).should eq %(SELECT `Gone`, 'gone "gone"', gone, [gone], `a``b`, "other" -- "gone")
    end

    it "keep É and é apart, as SQLite does" do
      text.double_quoted(%("É"), ["é"]).should be_empty
    end

    it "find nothing when no column is removed" do
      text.double_quoted(%("gone"), [] of String).should be_empty
    end
  end
end
