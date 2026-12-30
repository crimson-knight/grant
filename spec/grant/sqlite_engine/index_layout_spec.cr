require "spec"
require "../../../src/grant/sqlite_engine"

# How the engine lays out the entries of an index, over table and index
# definitions in memory.
module IndexLayouts
  alias Core = Grant::SQLiteEngine

  TABLE = "CREATE TABLE g (id INTEGER PRIMARY KEY, s TEXT COLLATE NOCASE, v TEXT AS (lower(s)) VIRTUAL, k TEXT AS (lower(s)) STORED, UNIQUE (s))"

  def self.of(sql : String?, name : String = "g_index") : Core::IndexLayout
    entry = Core::SchemaEntry.new("index", name, "g", 3_u32, sql)
    Core::IndexLayout.build(entry, Core::TableDefinition.parse(TABLE), Core::TextEncoding::UTF8)
  end

  # An entry of an index on s and lower(s), with the row's key.
  def self.entry(name : String, computed : String, rowid : Int64) : Array(Core::Value)
    [name, computed, rowid] of Core::Value
  end
end

describe Grant::SQLiteEngine::IndexLayout do
  describe ".build" do
    it "names the terms SQL computes: an expression and a VIRTUAL column, but no STORED one" do
      IndexLayouts.of("CREATE INDEX g_index ON g (s, lower(s), v, k)").list_of_computed_terms.should eq([1, 2])
    end

    {2000_u16, 2001_u16, UInt16::MAX}.each do |position|
      it "keeps the computed term at position #{position} distinct from the rowid" do
        layout = IndexLayouts.of("CREATE INDEX g_index ON g (#{"s," * position}lower(s))")
        layout.key_count.should eq(position.to_u32 + 1)
        layout.list_of_computed_terms.should eq([position])
        values = Array(Grant::SQLiteEngine::Value).new(layout.key_count, "a") << 7_i64
        other = values.dup
        other[position] = "b"
        layout.same_beside_computed_terms?(values, other).should be_true
        other[layout.key_count] = 8_i64
        layout.same_beside_computed_terms?(values, other).should be_false
      end
    end

    it "refuses the first computed position outside the mask's range" do
      expect_raises(Grant::SQLiteEngine::SchemaError, "index g_index computed term position 65536 exceeds 65535") do
        IndexLayouts.of("CREATE INDEX g_index ON g (#{"s," * 65_536_u32}v)")
      end
    end

    context "at the boundary: a PRIMARY KEY or UNIQUE constraint's own index, which has no computed term" do
      it "names none" do
        IndexLayouts.of(nil, "sqlite_autoindex_g_1").list_of_computed_terms.should be_empty
      end
    end

    context "just past the boundary: an automatic index the table has no constraint for" do
      it "raises for a damaged database" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, "automatic index sqlite_autoindex_g_2 matches no constraint of g") do
          IndexLayouts.of(nil, "sqlite_autoindex_g_2")
        end
      end
    end
  end

  describe "#same_beside_computed_terms?" do
    it "passes over a computed term that differs" do
      layout = IndexLayouts.of("CREATE INDEX g_index ON g (s, lower(s))")
      layout.same_beside_computed_terms?(IndexLayouts.entry("Ada", "ada", 7_i64), IndexLayouts.entry("Ada", "ADA", 7_i64)).should be_true
    end

    context "at the boundary: the last of 2,000 terms, C's most, is the computed one" do
      it "passes over that term and no other" do
        layout = IndexLayouts.of("CREATE INDEX g_index ON g (#{"s, " * 1999}lower(s))")
        layout.list_of_computed_terms.should eq([1999_u16])
        entry = Array(Grant::SQLiteEngine::Value).new(2000, "ada") << 7_i64
        layout.same_beside_computed_terms?(entry, entry.dup.tap(&.[]=(1999, "eve"))).should be_true
        layout.same_beside_computed_terms?(entry, entry.dup.tap(&.[]=(1998, "eve"))).should be_false
        layout.same_beside_computed_terms?(entry, entry.dup.tap(&.[]=(2000, 8_i64))).should be_false
      end
    end

    context "at the boundary: another field with other bytes, equal under its collation" do
      it "is true" do
        layout = IndexLayouts.of("CREATE INDEX g_index ON g (s, lower(s))")
        layout.same_beside_computed_terms?(IndexLayouts.entry("Ada", "ada", 7_i64), IndexLayouts.entry("ADA", "ada", 7_i64)).should be_true
      end
    end

    context "just past the boundary: another field differs, or one is missing" do
      it "is false" do
        layout = IndexLayouts.of("CREATE INDEX g_index ON g (s, lower(s))")
        entry = IndexLayouts.entry("Ada", "ada", 7_i64)
        layout.same_beside_computed_terms?(entry, IndexLayouts.entry("Ada", "ada", 8_i64)).should be_false
        layout.same_beside_computed_terms?(entry, IndexLayouts.entry("Eve", "ada", 7_i64)).should be_false
        layout.same_beside_computed_terms?(entry, entry[0, 2]).should be_false
      end
    end
  end
end
