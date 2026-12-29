require "../../spec_helper"

private alias Use = Grant::Schema::SqliteColumnUse
private alias Outcome = Grant::Schema::SqliteColumnUse::Outcome

# What becomes of *text* in the table `t` when the column *name* goes.
private def of(text : String, name : String = "email") : Outcome
  Use.of_item(text, "t", name, "the constraint 'c'")
end

describe Grant::Schema::SqliteColumnUse do
  describe "RULES" do
    it "decide about a clause at every place" do
      # Place => what becomes of a clause that names the column
      expected = {
        Use::Place::UniqueKey       => Outcome::Goes,
        Use::Place::PrimaryKey      => Outcome::Stops,
        Use::Place::ForeignKey      => Outcome::Goes,
        Use::Place::ParentKey       => Outcome::Goes,
        Use::Place::TableCheck      => Outcome::Goes,
        Use::Place::Index           => Outcome::Goes,
        Use::Place::ColumnCheck     => Outcome::Stops,
        Use::Place::ColumnValue     => Outcome::Stops,
        Use::Place::ColumnParentKey => Outcome::Stops,
      }
      expected.keys.should eq(Use::Place.values)
      expected.each do |place, outcome|
        Use.outcome(place, named: true).should eq(outcome), place.to_s
        Use.outcome(place, named: false).should eq(Outcome::Stays), place.to_s
      end
      Use::RULES.keys.to_a.should eq(Outcome.values)
    end
  end

  describe ".of_item" do
    it "takes a constraint that names the column out" do
      of("CHECK (email <> '')").should eq(Outcome::Goes)
    end

    it "finds the column in every clause that can name one" do
      {
        "UNIQUE (kind, email)"                                         => Outcome::Goes,
        "CONSTRAINT c UNIQUE (email) ON CONFLICT IGNORE"               => Outcome::Goes,
        "CONSTRAINT a CONSTRAINT b CHECK (email > 0)"                  => Outcome::Goes,
        "FOREIGN KEY (email) REFERENCES p (id)"                        => Outcome::Goes,
        "FOREIGN KEY (a, b) REFERENCES T (kind, email)"                => Outcome::Goes,
        "FOREIGN KEY (a) REFERENCES [t](email) ON DELETE CASCADE"      => Outcome::Goes,
        "PRIMARY KEY (kind, email)"                                    => Outcome::Stops,
        "PRIMARY KEY (email AUTOINCREMENT)"                            => Outcome::Stops,
        "size INTEGER CHECK (size > length(email))"                    => Outcome::Stops,
        "size INTEGER GENERATED ALWAYS AS (length(email)) STORED"      => Outcome::Stops,
        "size INTEGER AS (length(email))"                              => Outcome::Stops,
        "boss TEXT REFERENCES t(email)"                                => Outcome::Stops,
        "size INTEGER NOT NULL CHECK (size > 0) CHECK (size <> email)" => Outcome::Stops,
        %(boss TEXT DEFAULT (1) CONSTRAINT x REFERENCES "t" ("EMAIL")) => Outcome::Stops,
      }.each { |text, outcome| of(text).should eq(outcome), text }
    end

    it "keeps a clause where the letters are something else" do
      {
        "CHECK (channel IN ('email', 'sms'))",
        "CHECK (channel <> 'email' /* email */)",
        "CHECK (channel > 0 -- email\n)",
        "CHECK (email_confirmed > work_email)",
        "CHECK (émail > 0)",
        "CHECK (email(channel) > 0)",
        "CHECK (channel <> 'the email')",
        "CONSTRAINT email CHECK (channel > 0)",
        "UNIQUE (kind) -- email",
        "FOREIGN KEY (a) REFERENCES p (email)",
        "FOREIGN KEY (a) REFERENCES email (id)",
        "FOREIGN KEY (a) REFERENCES t",
        "boss TEXT REFERENCES p(email)",
        "size DECIMAL(10, 2) DEFAULT 'email'",
        "size TEXT DEFAULT (lower('email'))",
        "size TEXT COLLATE email",
      }.each { |text| of(text).should eq(Outcome::Stays), text }
    end

    it "takes a word in single quotes for a name only as a whole key entry" do
      of("UNIQUE ('email')").should eq(Outcome::Goes)
      of("UNIQUE (kind, 'email' COLLATE NOCASE)").should eq(Outcome::Goes)
      of("CHECK ('email' <> '')").should eq(Outcome::Stays)
    end

    it "compares names by the case of A to Z alone" do
      of("UNIQUE (EMAIL)").should eq(Outcome::Goes)
      of(%(UNIQUE ("É")), "é").should eq(Outcome::Stays)
      of(%(UNIQUE ("É")), "É").should eq(Outcome::Goes)
      of(%(CHECK ("éA" > 0)), "éa").should eq(Outcome::Goes)
    end

    it "keeps a clause with nothing in its parentheses, and a text without a clause" do
      {"CHECK ()", "email TEXT", ""}.each { |text| of(text).should eq(Outcome::Stays), text }
    end

    context "at the boundary: a name of one letter, and a name that needs quotes" do
      it "finds them" do
        of("CHECK (a > 0)", "a").should eq(Outcome::Goes)
        of(%q{CHECK ("a ""b"", (c" > 0)}, %q{a "b", (c}).should eq(Outcome::Goes)
      end
    end

    context "just past the boundary: a text SQLite cannot read" do
      it "raises when the column's name is in it, and stays otherwise" do
        expect_raises(Grant::Schema::InvalidDefinition, "Cannot read the constraint 'c', which may use 'email': ") { of("CHECK (email <=> <=> 1)") }
        of("CHECK (kind <=> <=> 1)").should eq(Outcome::Stays)
      end
    end
  end

  describe ".of_index" do
    it "takes an index that names the column out" do
      Use.of_index("CREATE INDEX i ON t(email)", "email").should eq(Outcome::Goes)
    end

    it "finds the column in the entries and in the condition, and nowhere else" do
      {
        "CREATE UNIQUE INDEX i ON t(kind, lower(email) DESC)"      => Outcome::Goes,
        "CREATE INDEX i ON t(kind) WHERE t.email IS NOT NULL"      => Outcome::Goes,
        "CREATE INDEX i ON t('email' COLLATE NOCASE)"              => Outcome::Goes,
        "CREATE INDEX part ON t(channel) WHERE channel <> 'email'" => Outcome::Stays,
        "CREATE INDEX ex ON t(channel || 'email')"                 => Outcome::Stays,
        "CREATE INDEX email ON t(channel /* email */)"             => Outcome::Stays,
        "CREATE INDEX i ON email(channel)"                         => Outcome::Stays,
        "CREATE INDEX i ON t(email_confirmed)"                     => Outcome::Stays,
      }.each { |sql, outcome| Use.of_index(sql, "email").should eq(outcome), sql }
    end

    context "at the boundary: the last word of the condition" do
      it "finds the column there" do
        Use.of_index("CREATE INDEX i ON t(kind) WHERE kind > email", "email").should eq(Outcome::Goes)
      end
    end

    context "just past the boundary: an index SQLite cannot read" do
      it "raises when the column's name is in it" do
        expect_raises(Grant::Schema::InvalidDefinition, "Cannot read the index 'i', which may use 'email': ") { Use.of_index("CREATE INDEX i ON t(email <=> <=> 1)", "email") }
      end
    end
  end
end

describe Grant::Schema::SqliteStoredSql do
  describe ".without_qualifiers" do
    it "writes the column alone where an expression has the table before it" do
      {
        "CHECK (t.a > 0)"                               => "CHECK (a > 0)",
        "CHECK (main.t.a > 0 AND T . b < [t].[c d])"    => "CHECK (a > 0 AND b < [c d])",
        "CHECK (t.'a' > 't.a')"                         => %(CHECK ("a" > 't.a')),
        "size INT CHECK (t.size > 1.5) CHECK (t.b > 0)" => "size INT CHECK (size > 1.5) CHECK (b > 0)",
        "size INT AS (length(t.é) + 1)"                 => "size INT AS (length(é) + 1)",
        "size INT DEFAULT ('t.a')"                      => "size INT DEFAULT ('t.a')",
        "CHECK (a > 0 /* t.a */)"                       => "CHECK (a > 0 /* t.a */)",
        "UNIQUE (a)"                                    => "UNIQUE (a)",
      }.each { |text, expected| Grant::Schema::SqliteStoredSql.without_qualifiers(text, "t", "the constraint 'c'").should eq(expected) }
    end

    context "at the boundary: a name of one letter before a name of one letter" do
      it "leaves the second" do
        Grant::Schema::SqliteStoredSql.without_qualifiers("CHECK (t.t)", "t", "the constraint 'c'").should eq("CHECK (t)")
      end
    end

    context "just past the boundary: an expression SQLite cannot read" do
      it "raises when the table's name is in it" do
        expect_raises(Grant::Schema::InvalidDefinition, "Cannot read the constraint 'c', which may use 't': ") do
          Grant::Schema::SqliteStoredSql.without_qualifiers("CHECK (t.a <=> <=> 1)", "t", "the constraint 'c'")
        end
      end
    end
  end
end
