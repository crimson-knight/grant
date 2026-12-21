require "../../../support/sqlite_engine/pragma_comparison"

describe "SQLite PRAGMA value dequoting" do
  it "reads brackets and backticks on flags, integer settings and header fields" do
    PragmaComparison.differences([
      {"CREATE TABLE t (x)", ""},
      {"PRAGMA secure_delete=[1]", "1"},
      {"PRAGMA secure_delete", "1"},
      {"PRAGMA secure_delete=0", "0"},
      {"PRAGMA secure_delete=`1`", "1"},
      {"PRAGMA secure_delete", "1"},
      {"PRAGMA user_version=[5]", ""},
      {"PRAGMA user_version", "5"},
      {"PRAGMA cache_size=[100]", ""},
      {"PRAGMA cache_size", "100"},
      {"PRAGMA cache_size(`-1`)", ""},
      {"PRAGMA cache_size", "-1"},
      {"PRAGMA cache_size=[]", ""},
      {"PRAGMA cache_size", "0"},
    ]).should be_empty
  end

  it "refuses the first write after enabling query_only and permits the first after clearing it" do
    PragmaComparison.differences([
      {"CREATE TABLE t (x)", ""},
      {"PRAGMA query_only", "0"},
      {"PRAGMA query_only=[1]", ""},
      {"PRAGMA query_only", "1"},
      {"INSERT INTO t VALUES (1)", "step 8 attempt to write a readonly database"},
      {"SELECT count(*) FROM t", "0"},
      {"PRAGMA query_only=`0`", ""},
      {"PRAGMA query_only", "0"},
      {"INSERT INTO t VALUES (2)", ""},
      {"SELECT x FROM t", "2"},
    ]).should be_empty
  end

  it "folds doubled delimiters once and preserves a literal backtick inside brackets" do
    PragmaComparison.differences([
      {"CREATE TABLE [a`b](x)", ""},
      {"PRAGMA table_info(`a``b`)", "0|x||0|NULL|0"},
      {"PRAGMA table_info([a`b])", "0|x||0|NULL|0"},
      {"PRAGMA table_info('a`b')", "0|x||0|NULL|0"},
      {"PRAGMA table_info", ""},
    ]).should be_empty
  end
end
