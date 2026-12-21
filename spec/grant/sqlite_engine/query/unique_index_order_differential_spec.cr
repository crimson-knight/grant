require "../../../support/sqlite_engine/foreign_key_differential"

# sqlite3CreateIndex gives constraints with the same columns and collations
# one index, with the ON CONFLICT any of them writes, and keeps the REPLACE
# indexes at the end of the table's list. The list decides the key a foreign
# key uses and the order an INSERT resolves conflicts in.
describe "The order and conflict actions of a table's unique indexes against C SQLite" do
  {
    "PRIMARY KEY(a, b) older than UNIQUE(a, a), both REPLACE"         => "PRIMARY KEY(a, b) ON CONFLICT REPLACE, UNIQUE(a, a) ON CONFLICT REPLACE",
    "UNIQUE(a, a) older than PRIMARY KEY(a, b), both REPLACE"         => "UNIQUE(a, a) ON CONFLICT REPLACE, PRIMARY KEY(a, b) ON CONFLICT REPLACE",
    "UNIQUE(a, a) that a later constraint makes REPLACE"              => "UNIQUE(a, a), PRIMARY KEY(a, b) ON CONFLICT REPLACE, UNIQUE(a, a) ON CONFLICT REPLACE",
    "PRIMARY KEY(a, b) that a later constraint makes REPLACE"         => "PRIMARY KEY(a, b), UNIQUE(a, a) ON CONFLICT REPLACE, UNIQUE(a, b) ON CONFLICT REPLACE",
    "UNIQUE(b, a) IGNORE before a PRIMARY KEY(a, b) with no clause"   => "UNIQUE(b, a) ON CONFLICT IGNORE, PRIMARY KEY(a, b)",
    "UNIQUE(b, a) REPLACE before a PRIMARY KEY(a, b) with no clause"  => "UNIQUE(b, a) ON CONFLICT REPLACE, PRIMARY KEY(a, b)",
    "UNIQUE(b, a) with no clause before a PRIMARY KEY(a, b) REPLACE"  => "UNIQUE(b, a), PRIMARY KEY(a, b) ON CONFLICT REPLACE",
    "UNIQUE(a, b) IGNORE after a PRIMARY KEY(a, b) with no clause"    => "PRIMARY KEY(a, b), UNIQUE(a, b) ON CONFLICT IGNORE",
    "UNIQUE(a, b) IGNORE before a PRIMARY KEY(a, b) with no clause"   => "UNIQUE(a, b) ON CONFLICT IGNORE, PRIMARY KEY(a, b)",
    "UNIQUE('a', b) IGNORE, a column named by a string"               => "PRIMARY KEY(b, a), UNIQUE('a', b) ON CONFLICT IGNORE",
    "a PRIMARY KEY(a, b, a) IGNORE next to a UNIQUE(a, b)"            => "PRIMARY KEY(a, b, a) ON CONFLICT IGNORE, UNIQUE(a, b)",
    "a PRIMARY KEY(a, b) IGNORE next to a UNIQUE(a, b COLLATE RTRIM)" => "PRIMARY KEY(a, b) ON CONFLICT IGNORE, UNIQUE(b, a COLLATE RTRIM)",
  }.each do |description, keys|
    ["", " WITHOUT ROWID"].each do |without_rowid|
      ForeignKeyDifferential.check("#{description}#{without_rowid}", [
        "CREATE TABLE p(a, b, c, #{keys})#{without_rowid}",
        "CREATE TABLE c(x, y, FOREIGN KEY(x, y) REFERENCES p(a, b))",
        "PRAGMA foreign_keys = ON",
        "PRAGMA index_list(p)",
        "INSERT INTO p VALUES (1, 9, 'first')",
        "INSERT INTO c VALUES (1, 2)",
        "SELECT * FROM c",
        "DELETE FROM c",
        "INSERT INTO p VALUES (1, 9, 'second')",
        "SELECT changes(), total_changes()",
        "SELECT * FROM p",
        "INSERT INTO p VALUES (3, 4, 'third'), (1, 9, 'fourth'), (5, 6, 'fifth')",
        "SELECT changes(), total_changes()",
        "SELECT * FROM p ORDER BY a",
      ])
    end
  end

  # An INTEGER PRIMARY KEY makes no index of its own until the table turns
  # out to be WITHOUT ROWID, after every UNIQUE constraint.
  {
    "with REPLACE and a UNIQUE(id) with no clause" => "id INTEGER PRIMARY KEY ON CONFLICT REPLACE, b, UNIQUE(id), UNIQUE(b) ON CONFLICT REPLACE",
    "with no clause and a UNIQUE(id) IGNORE"       => "id INTEGER PRIMARY KEY, b, UNIQUE(id) ON CONFLICT IGNORE, UNIQUE(b) ON CONFLICT REPLACE",
    "with REPLACE and a UNIQUE(b) REPLACE"         => "id INTEGER PRIMARY KEY ON CONFLICT REPLACE, b UNIQUE ON CONFLICT REPLACE",
  }.each do |description, columns|
    ["", " WITHOUT ROWID"].each do |without_rowid|
      ForeignKeyDifferential.check("an INTEGER PRIMARY KEY #{description}#{without_rowid}", [
        "CREATE TABLE p(#{columns})#{without_rowid}",
        "SELECT seq, name FROM pragma_index_list('p')",
        "INSERT INTO p VALUES (1, 9), (2, 8)",
        "INSERT INTO p VALUES (1, 7)",
        "SELECT changes(), total_changes()",
        "SELECT * FROM p ORDER BY 1",
        "INSERT INTO p VALUES (2, 9)",
        "SELECT changes(), total_changes()",
        "SELECT * FROM p ORDER BY 1",
      ])
    end
  end

  ForeignKeyDifferential.check("two constraints on the same columns with different clauses", [
    "CREATE TABLE p(a, b, UNIQUE(a, b) ON CONFLICT REPLACE, UNIQUE(a, b) ON CONFLICT IGNORE)",
    "CREATE TABLE q(a, b, UNIQUE(a, b) ON CONFLICT REPLACE, UNIQUE(b, a) ON CONFLICT IGNORE)",
    "SELECT name FROM sqlite_schema ORDER BY name",
  ])
end
