require "spec"
require "../../../src/grant/sqlite_engine"

# The expected key is a list of numbered columns and their resolved
# collations. Build it separately from the identifiers the parser sees.
private module AutomaticIndexWalk
  alias Key = Grant::SQLiteEngine::SQL::AutomaticKey
  alias Action = Grant::SQLiteEngine::SQL::ConflictResolution
  alias Table = Grant::SQLiteEngine::TableDefinition
  DEFAULTS  = {"BINARY", "NOCASE", "RTRIM"}
  OVERRIDES = {nil, "BINARY", "NOCASE", "RTRIM"}
  ACTIONS   = {nil, Action::Rollback, Action::Abort, Action::Fail, Action::Ignore, Action::Replace}

  record Spelling, sql : String, list_of_terms : Array({String, String}), expected : String, directions : Array(Bool)

  def self.singles(column : String, ordinal : UInt8, declared : String) : Array(Spelling)
    list = [] of Spelling
    OVERRIDES.each do |explicit|
      {false, true}.each do |descending|
        sql = column
        sql += " COLLATE #{explicit}" if explicit
        sql += " DESC" if descending
        list << Spelling.new(sql, [Key.term(column, explicit, declared)], "#{ordinal}:#{explicit || declared}", [descending])
      end
    end
    list
  end

  def self.pairs(left : Array(Spelling), right : Array(Spelling)) : Array(Spelling)
    list = [] of Spelling
    left.each do |first|
      right.each do |second|
        list << Spelling.new("#{first.sql},#{second.sql}", first.list_of_terms + second.list_of_terms,
          "#{first.expected},#{second.expected}", first.directions + second.directions)
      end
    end
    list
  end

  def self.check_actions(first : Spelling, second : Spelling) : Nil
    same = first.expected == second.expected
    ACTIONS.each do |left|
      key = Key.new(first.list_of_terms, left)
      ACTIONS.each do |right|
        move = key.decision(Key.new(second.list_of_terms, right))
        if !same
          raise "distinct ordered keys require separate indexes" unless move.separate?
        elsif left && right && left != right
          raise "different explicit actions must be refused" unless move.refuse?
        else
          raise "equivalent keys must share despite direction" unless move.share?
        end
      end
    end
  end

  # Column constraints can precede table constraints. A table constraint
  # cannot be followed by another column definition.
  record Clause, suffix : String, effective : String, inline : Bool, descending : Bool

  def self.clauses(declared : String, primary : Bool) : Array(Clause)
    list = [Clause.new("", declared, true, false)]
    list << Clause.new(" DESC", declared, true, true) if primary
    OVERRIDES.each do |explicit|
      {false, true}.each do |descending|
        term = explicit ? "A COLLATE #{explicit}" : "A"
        term += " DESC" if descending
        list << Clause.new("(#{term})", explicit || declared, false, descending)
      end
    end
    list
  end

  def self.action_sql(action : Action?) : String
    action ? " ON CONFLICT #{action.to_s.upcase}" : ""
  end

  record Roles, declared : String, primary : Clause, unique : Clause, primary_first : Bool, integer : Bool, without_rowid : Bool do
    def statement(key_action : Action?, unique_action : Action?) : String
      pk = "#{primary.inline ? " " : ", "}PRIMARY KEY#{primary.suffix}#{AutomaticIndexWalk.action_sql(key_action)}"
      uk = "#{unique.inline ? " " : ", "}UNIQUE#{unique.suffix}#{AutomaticIndexWalk.action_sql(unique_action)}"
      sql = "CREATE TABLE p(a #{integer ? "INTEGER" : "TEXT"} COLLATE #{declared}#{primary_first ? pk + uk : uk + pk})"
      without_rowid ? sql + " WITHOUT ROWID" : sql
    end

    def expected_layout : {Bool, UInt8, UInt8?, Bool}
      alias_key = integer && !(primary.inline && primary.descending)
      return {false, 1_u8, nil, unique.descending} if alias_key && !without_rowid
      shared = (alias_key ? declared : primary.effective) == unique.effective
      first = primary_first && !alias_key
      {shared, shared ? 1_u8 : 2_u8, first || shared ? 1_u8 : 2_u8, first ? primary.descending : unique.descending}
    end

    def check_layout(sql : String, refused : Bool) : Nil
      _, expected, slot, descending = expected_layout
      definition = Table.parse(sql)
      raise "action accepted: #{sql}" if refused
      terms = definition.list_of_unique_constraint_terms
      raise "index count: #{sql}" unless terms.size == expected
      raise "key role: #{sql}" unless definition.primary_index_number == slot
      raise "key order: #{sql}" unless terms.first.first.descending == descending
    rescue error : Grant::SQLiteEngine::SchemaError
      raise error unless refused && error.message == "conflicting ON CONFLICT clauses specified"
    end

    def check_roles : UInt8
      shared = expected_layout[0]
      cases = 0_u8
      ACTIONS.each do |key_action|
        ACTIONS.each do |unique_action|
          refused = shared && !key_action.nil? && !unique_action.nil? && key_action != unique_action
          check_layout(statement(key_action, unique_action), refused)
          cases += 1
        end
      end
      cases
    end
  end

  def self.walk_roles : UInt32
    cases = 0_u32
    DEFAULTS.each do |declared|
      clauses(declared, true).each do |primary|
        clauses(declared, false).each do |unique|
          {false, true}.each do |primary_first|
            next if primary_first ? unique.inline && !primary.inline : primary.inline && !unique.inline
            {false, true}.each do |integer|
              {false, true}.each do |without_rowid|
                cases += Roles.new(declared, primary, unique, primary_first, integer, without_rowid).check_roles
              end
            end
          end
        end
      end
    end
    cases
  end

  def self.walk : UInt32
    cases = 0_u32
    DEFAULTS.each do |first_default|
      DEFAULTS.each do |second_default|
        left = singles("A", 0_u8, first_default)
        right = singles("b", 1_u8, second_default)
        list = left + right + pairs(left, right) + pairs(right, left)
        list.each do |first|
          list.each do |second|
            check_actions(first, second)
            sql = "CREATE TABLE p(a COLLATE #{first_default}, B COLLATE #{second_default}, UNIQUE(#{first.sql}), PRIMARY KEY(#{second.sql}))"
            definition = Table.parse(sql)
            expected = first.expected == second.expected ? 1_u32 : 2_u32
            terms = definition.list_of_unique_constraint_terms
            raise "primary slot: #{sql}" unless terms.size == expected && definition.primary_index_number == expected
            raise "first direction: #{sql}" unless terms.first.map(&.descending) == first.directions
            raise "second direction: #{sql}" if expected == 2 && terms.last.map(&.descending) != second.directions
            cases += 1
          end
        end
      end
    end
    cases
  end
end

describe Grant::SQLiteEngine::SQL::AutomaticKey do
  describe "#decision" do
    it "walks ordered pairs, both directions and all 36 action pairs for every spelling" do
      AutomaticIndexWalk.walk.should eq(186_624_u32)
    end

    context "at the boundary of compatible actions" do
      it "shares equal explicit actions" do
        key = AutomaticIndexWalk::Key.new([{"a", "binary"}], AutomaticIndexWalk::Action::Abort)
        key.decision(key).share?.should be_true
      end
    end

    context "just past the boundary of compatible actions" do
      it "refuses a different explicit action even for ABORT" do
        terms = [{"a", "binary"}]
        first = AutomaticIndexWalk::Key.new(terms, AutomaticIndexWalk::Action::Abort)
        second = AutomaticIndexWalk::Key.new(terms, AutomaticIndexWalk::Action::Rollback)
        first.decision(second).refuse?.should be_true
        first.decision(second).share?.should be_false
      end
    end
  end

  describe "#retain" do
    it "keeps the first explicit action through a default, a refusal and a separate key" do
      list = [] of AutomaticIndexWalk::Key
      terms = [{"é", "binary"}]
      implicit = AutomaticIndexWalk::Key.new(terms, nil)
      explicit = AutomaticIndexWalk::Key.new(terms, AutomaticIndexWalk::Action::Ignore)
      list.should be_empty
      implicit.retain(list).should eq(1_u32)
      list.should eq([implicit])
      explicit.retain(list).should eq(1_u32)
      implicit.retain(list).should eq(1_u32)
      list.should eq([explicit])
      AutomaticIndexWalk::Key.new(terms, AutomaticIndexWalk::Action::Fail).retain(list).should be_nil
      list.should eq([explicit])
      other = AutomaticIndexWalk::Key.new([{"É", "binary"}], nil)
      other.retain(list).should eq(2_u32)
      list.should eq([explicit, other])
    end

    context "at the boundary of a shared slot" do
      it "promotes the first slot after a separate second key" do
        definition = AutomaticIndexWalk::Table.parse("CREATE TABLE p(a UNIQUE, b UNIQUE, PRIMARY KEY(a DESC))")
        definition.primary_index_number.should eq(1_u32)
        definition.list_of_unique_constraints.should eq([["a"], ["b"]])
      end
    end

    context "just past the boundary of a shared slot" do
      it "refuses a third action that disagrees with the second" do
        sql = "CREATE TABLE p(a UNIQUE, UNIQUE(a) ON CONFLICT IGNORE, UNIQUE(a) ON CONFLICT FAIL)"
        expect_raises(Grant::SQLiteEngine::SchemaError, "conflicting ON CONFLICT clauses specified") do
          AutomaticIndexWalk::Table.parse(sql)
        end
      end
    end
  end

  describe ".term" do
    it "keeps a shared slot when the primary key is written first or last" do
      {"a UNIQUE COLLATE NOCASE, PRIMARY KEY(A COLLATE nocase DESC)",
       "a PRIMARY KEY COLLATE NOCASE, UNIQUE(A COLLATE nocase DESC)",
       "a COLLATE NOCASE UNIQUE PRIMARY KEY"}.each do |keys|
        {"", " WITHOUT ROWID"}.each do |mode|
          definition = AutomaticIndexWalk::Table.parse("CREATE TABLE p(#{keys}, UNIQUE(a COLLATE RTRIM))#{mode}")
          definition.list_of_unique_constraints.size.should eq(2)
          definition.primary_index_number.should eq(1_u32)
          definition.list_of_unique_constraint_terms.first.first.descending.should be_false
        end
      end
    end

    context "at the boundary of letter folding" do
      it "folds Z and inherits the column collation when COLLATE is missing" do
        AutomaticIndexWalk::Key.term("Z", nil, "NOCASE").should eq({"z", "nocase"})
      end
    end

    context "just past the boundary of letter folding" do
      it "keeps accented letters distinct and rejects a missing column" do
        AutomaticIndexWalk::Key.term("É", "RTRIM", "NOCASE").should eq({"É", "rtrim"})
        expect_raises(Grant::SQLiteEngine::SQL::ParseError, "no such column: É") do
          Grant::SQLiteEngine::SQL::Parser.parse("CREATE TABLE p(é, UNIQUE(É))")
        end
      end
    end
  end

  it "walks column and table spellings, integer aliases, both orders and both storage modes" do
    AutomaticIndexWalk.walk_roles.should eq(67_392_u32)
  end

  it "keeps the integer alias separate from UNIQUE and builds its tree last without rowid" do
    {"a INTEGER PRIMARY KEY, UNIQUE(a COLLATE NOCASE)",
     "a INTEGER, UNIQUE(a COLLATE NOCASE), PRIMARY KEY(a COLLATE NOCASE DESC)"}.each do |keys|
      table = AutomaticIndexWalk::Table.parse("CREATE TABLE p(#{keys})")
      table.rowid_alias_index.should eq(0)
      table.primary_index_number.should be_nil
      table.list_of_unique_constraints.size.should eq(1)
      stored = AutomaticIndexWalk::Table.parse("CREATE TABLE p(#{keys}) WITHOUT ROWID")
      stored.rowid_alias_index.should be_nil
      stored.primary_index_number.should eq(2_u32)
      stored.primary_key_collation(0).should eq("BINARY")
    end
    descending = AutomaticIndexWalk::Table.parse("CREATE TABLE p(a INTEGER PRIMARY KEY DESC, UNIQUE(a COLLATE NOCASE))")
    descending.rowid_alias_index.should be_nil
    descending.primary_index_number.should eq(1_u32)
    descending.list_of_unique_constraints.size.should eq(2)
  end

  it "refuses two different actions only on the same effective key in both parsers" do
    sql = "CREATE TABLE p(a UNIQUE ON CONFLICT IGNORE COLLATE NOCASE, UNIQUE(a COLLATE NOCASE) ON CONFLICT FAIL)"
    message = "conflicting ON CONFLICT clauses specified"
    expect_raises(Grant::SQLiteEngine::SchemaError, message) { AutomaticIndexWalk::Table.parse(sql) }
    expect_raises(Grant::SQLiteEngine::SQL::ParseError, message) { Grant::SQLiteEngine::SQL::Parser.parse(sql) }
  end

  it "keeps the primary column as a tail when a different collation is indexed" do
    sql = "CREATE TABLE p(a TEXT PRIMARY KEY, UNIQUE(a COLLATE NOCASE)) WITHOUT ROWID"
    table = Grant::SQLiteEngine::SchemaEntry.new("table", "p", "p", 2_u32, sql)
    index = Grant::SQLiteEngine::SchemaEntry.new("index", "sqlite_autoindex_p_2", "p", 3_u32, nil)
    schema = Grant::SQLiteEngine::Schema.new([table, index])
    schema.index_record_affinities(index).should eq([Grant::SQLiteEngine::Affinity::Text, Grant::SQLiteEngine::Affinity::Text])
  end

  it "bounds allocation for deciding an already resolved pair" do
    left = AutomaticIndexWalk::Key.new([{"a", "binary"}], nil)
    right = AutomaticIndexWalk::Key.new([{"a", "nocase"}], nil)
    before = GC.stats.total_bytes
    10_000_u16.times { raise "distinct keys" unless left.decision(right).separate? }
    (GC.stats.total_bytes - before).should be < 16_384_u64
  end
end

describe Grant::SQLiteEngine::TableDefinition do
  describe "#automatic_index_terms" do
    it "reads the first slot" do
      table = AutomaticIndexWalk::Table.parse("CREATE TABLE p(a UNIQUE, b UNIQUE)")
      table.automatic_index_terms("sqlite_autoindex_p_1").should eq(table.list_of_unique_constraint_terms.first)
    end

    context "at the boundary of the automatic index slots" do
      it "reads the last slot" do
        table = AutomaticIndexWalk::Table.parse("CREATE TABLE p(a UNIQUE, b UNIQUE)")
        table.automatic_index_terms("sqlite_autoindex_p_2").should eq(table.list_of_unique_constraint_terms.last)
      end
    end

    context "just past the boundary of the automatic index slots" do
      it "refuses missing, zero, past-end and overflowing numbers" do
        table = AutomaticIndexWalk::Table.parse("CREATE TABLE p(a UNIQUE, b UNIQUE)")
        {"", "x", "-1", "0", "3", "2147483648", "4294967295", "4294967296"}.each do |suffix|
          table.automatic_index_terms("sqlite_autoindex_p_#{suffix}").should be_nil
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::IndexLayout do
  describe ".build" do
    it "reads a single automatic key" do
      table = AutomaticIndexWalk::Table.parse("CREATE TABLE p(a UNIQUE)")
      entry = Grant::SQLiteEngine::SchemaEntry.new("index", "sqlite_autoindex_p_1", "p", 3_u32, nil)
      Grant::SQLiteEngine::IndexLayout.build(entry, table, Grant::SQLiteEngine::TextEncoding::UTF8).list_of_key_positions.should eq([0])
    end

    context "at the boundary of the automatic key list" do
      it "selects the last key" do
        table = AutomaticIndexWalk::Table.parse("CREATE TABLE p(a UNIQUE, b UNIQUE)")
        entry = Grant::SQLiteEngine::SchemaEntry.new("index", "sqlite_autoindex_p_2", "p", 3_u32, nil)
        Grant::SQLiteEngine::IndexLayout.build(entry, table, Grant::SQLiteEngine::TextEncoding::UTF8).list_of_key_positions.should eq([1])
      end
    end

    context "just past the boundary of the automatic key list" do
      it "names the corrupt index before looking up its collation" do
        table = AutomaticIndexWalk::Table.parse("CREATE TABLE p(a UNIQUE, b UNIQUE)")
        {"", "x", "-1", "0", "3", "2147483648", "4294967295", "4294967296"}.each do |suffix|
          index_name = "sqlite_autoindex_p_#{suffix}"
          entry = Grant::SQLiteEngine::SchemaEntry.new("index", index_name, "p", 3_u32, nil)
          message = "database disk image is malformed: page 1: automatic index #{index_name} matches no constraint of p"
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, message) do
            Grant::SQLiteEngine::IndexLayout.build(entry, table, Grant::SQLiteEngine::TextEncoding::UTF8)
          end
        end
      end
    end
  end
end
