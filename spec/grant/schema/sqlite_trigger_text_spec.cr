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
      list.should contain "'it''s'"
      list.should contain %("a""b")
      list.should contain "`c``d`"
      list.should contain %([e "f])
    end

    it "reads a text with doubled quotes as one token" do
      text.tokens("'it''s'").should eq ["'it''s'"]
      text.tokens("''''").should eq ["''''"]
      text.tokens("'a''''b' 'c'").should eq ["'a''''b'", " ", "'c'"]
      text.tokens("'on''p'''on").should eq ["'on''p'''", "on"]
    end

    context "at the boundary: a quoted name or text with nothing in it" do
      it "is one token" do
        text.tokens(%("")).should eq [%("")]
        text.tokens("''").should eq ["''"]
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

    context "at the boundary: TEMP in another letter case" do
      it "is the temporary schema" do
        text.create_in("CREATE TRIGGER tr DELETE ON p", "TEMP").should eq "CREATE TEMP TRIGGER tr DELETE ON p"
      end
    end

    context "just past the boundary: a text that creates something else" do
      it "is left alone" do
        text.create_in("CREATE TABLE tr(a)", "side").should_not contain "side"
      end
    end
  end

  describe ".double_quoted" do
    it "finds the given names in double quotes only" do
      sql = %(SELECT "Gone", 'gone "gone"', gone, [gone], "a`b", "other" -- "gone")
      text.double_quoted(sql, ["gone", "a`b"]).should eq ["Gone", "a`b"]
    end

    context "at the boundary: one name that differs in the case of A to Z" do
      it "is found" do
        text.double_quoted(%("GONé"), ["goné"]).should eq ["GONé"]
      end
    end

    context "just past the boundary: a name that differs in the case of another letter" do
      it "is not found, as SQLite keeps É and é apart" do
        text.double_quoted(%("É"), ["é"]).should be_empty
        text.double_quoted(%("gone"), [] of String).should be_empty
      end
    end
  end

  describe ".unquote" do
    it "gives the name in each kind of quotes" do
      [%("a""b]"), %(`a"b]`), %('a"b]')].each { |token| Grant::Schema::SqliteTriggerText.unquote(token).should eq %(a"b]) }
      Grant::Schema::SqliteTriggerText.unquote("[a``b]").should eq "a``b"
    end

    context "at the boundary: quotes with nothing in them" do
      it "gives an empty name" do
        Grant::Schema::SqliteTriggerText.unquote(%("")).should eq ""
      end
    end

    context "just past the boundary: no text and no quotes" do
      it "leaves the text alone" do
        Grant::Schema::SqliteTriggerText.unquote("").should be_empty
        Grant::Schema::SqliteTriggerText.unquote("größe").should eq "größe"
      end
    end
  end

  describe ".with_strict_names" do
    it "puts the given names in backquotes" do
      sql = %(SELECT "Gone", 'gone "gone"', gone, [gone], "other" -- "gone")
      text.with_strict_names(sql, ["gone"]).should eq %(SELECT `Gone`, 'gone "gone"', gone, [gone], "other" -- "gone")
    end

    context "at the boundary: a name with quotes and a backquote in it" do
      it "keeps every character" do
        text.with_strict_names(%("a`""b"), [%(a`"b)]).should eq %(`a``"b`)
      end
    end

    context "just past the boundary: no such name" do
      it "leaves the text alone" do
        text.with_strict_names(%("other"), ["gone"]).should eq %("other")
        text.with_strict_names(%("gone"), [] of String).should_not contain "`"
      end
    end
  end
end
