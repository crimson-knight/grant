require "../../../support/sqlite_engine/pragma_comparison"

describe "PRAGMA cache_size by schema" do
  it "changes only main by default and leaves old and new attachments independent" do
    PragmaComparison.differences([
      {"ATTACH ':memory:' AS aux", ""},
      {"PRAGMA cache_size", "-2000"},
      {"PRAGMA aux.cache_size", "-2000"},
      {"PRAGMA cache_size=10", ""},
      {"PRAGMA main.cache_size", "10"},
      {"PRAGMA aux.cache_size", "-2000"},
      {"PRAGMA temp.cache_size", "0"},
      {"PRAGMA temp.cache_spill", "483"},
      {"PRAGMA temp.cache_size=20", ""},
      {"PRAGMA AUX.cache_size=30", ""},
      {"PRAGMA aux.cache_size", "30"},
      {"PRAGMA temp.cache_size", "20"},
      {"PRAGMA cache_size", "10"},
      {"PRAGMA missing.cache_size=7", "prepare 1 unknown database missing"},
      {"PRAGMA missing.cache_size", "prepare 1 unknown database missing"},
      {"PRAGMA cache_size", "10"},
      {"PRAGMA temp.cache_size", "20"},
      {"PRAGMA aux.cache_size", "30"},
      {"ATTACH ':memory:' AS late", ""},
      {"PRAGMA late.cache_size", "-2000"},
      {"DETACH aux", ""},
      {"PRAGMA aux.cache_size", "prepare 1 unknown database aux"},
      {"ATTACH ':memory:' AS aux", ""},
      {"PRAGMA aux.cache_size", "-2000"},
      {"PRAGMA cache_size", "10"},
      {"PRAGMA temp.cache_size", "20"},
    ]).should be_empty
  end

  it "updates the selected pager's spill floor and keeps an explicit zero" do
    PragmaComparison.differences([
      {"ATTACH ':memory:' AS aux", ""},
      {"PRAGMA aux.cache_size=31", ""},
      {"PRAGMA aux.cache_spill", "31"},
      {"PRAGMA aux.cache_spill=40", ""},
      {"PRAGMA aux.cache_spill", "40"},
      {"PRAGMA cache_spill=OFF", ""},
      {"PRAGMA aux.cache_spill", "0"},
      {"PRAGMA temp.cache_spill", "0"},
      {"ATTACH ':memory:' AS late", ""},
      {"PRAGMA late.cache_spill", "0"},
      {"PRAGMA aux.cache_spill=ON", ""},
      {"PRAGMA aux.cache_spill", "40"},
      {"PRAGMA late.cache_spill", "483"},
      {"PRAGMA cache_spill", "483"},
      {"PRAGMA temp.cache_size=0", ""},
      {"PRAGMA temp.cache_spill", "1"},
      {"PRAGMA temp.cache_size", "0"},
      {"PRAGMA aux.cache_spill=1", ""},
      {"PRAGMA aux.cache_size=0", ""},
      {"PRAGMA aux.cache_spill", "1"},
      {"PRAGMA main.cache_size", "-2000"},
    ]).should be_empty
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#temp_database!" do
    it "keeps temp at zero when main has an explicit cache size" do
      PragmaComparison.differences([
        {"PRAGMA cache_size=12", ""},
        {"PRAGMA temp.cache_size", "0"},
      ]).should be_empty
    end

    context "at the boundary" do
      it "remembers an explicit zero across the first temp table" do
        PragmaComparison.differences([
          {"PRAGMA temp.cache_size=0", ""},
          {"CREATE TEMP TABLE t (x)", ""},
          {"PRAGMA temp.cache_size", "0"},
          {"PRAGMA temp.cache_spill", "1"},
        ]).should be_empty
      end
    end

    context "just past the boundary" do
      it "rejects a different schema and preserves temp" do
        PragmaComparison.differences([
          {"PRAGMA temp.cache_size=1", ""},
          {"PRAGMA temp1.cache_size=2", "prepare 1 unknown database temp1"},
          {"PRAGMA temp.cache_size", "1"},
        ]).should be_empty
      end
    end
  end
end
