require "../../../support/sqlite_engine/foreign_key_differential"
require "../../../support/sqlite_engine/replace_differential"

# sqlite3FkLocateIndex decides two things for every reader of a foreign key:
# which key of the parent it uses, and which child column each term of that
# key pairs with. These scenarios cross the parent's keys with the ways a
# child can refer to them, and compare every statement with C SQLite.
module ForeignKeyParentKeys
  ON       = "PRAGMA foreign_keys = ON"
  OFF      = "PRAGMA foreign_keys = OFF"
  DEFERRED = " DEFERRABLE INITIALLY DEFERRED"
  MODES    = ["", DEFERRED]

  # The parent's keys: the end of its CREATE TABLE after `p(a, b`, then the
  # indexes made after it.
  LAYOUTS = {
    "UNIQUE(a, b)"                                                      => [", UNIQUE(a, b))"],
    "UNIQUE(b, a)"                                                      => [", UNIQUE(b, a))"],
    "UNIQUE(a, a)"                                                      => [", UNIQUE(a, a))"],
    "UNIQUE(a, a), then (a, b)"                                         => [", UNIQUE(a, a), UNIQUE(a, b))"],
    "UNIQUE(a, b), then (a, a)"                                         => [", UNIQUE(a, b), UNIQUE(a, a))"],
    "UNIQUE(a, b), then (b, a)"                                         => [", UNIQUE(a, b), UNIQUE(b, a))"],
    "UNIQUE(b, a), then (a, b)"                                         => [", UNIQUE(b, a), UNIQUE(a, b))"],
    "indexes (a, a), then (a, b)"                                       => [")", "UNIQUE INDEX i1 ON p(a, a)", "UNIQUE INDEX i2 ON p(a, b)"],
    "indexes (a, b), then (a, a)"                                       => [")", "UNIQUE INDEX i1 ON p(a, b)", "UNIQUE INDEX i2 ON p(a, a)"],
    "UNIQUE(a, b), then an index (a, a)"                                => [", UNIQUE(a, b))", "UNIQUE INDEX i1 ON p(a, a)"],
    "UNIQUE(a, b), then unusable newer indexes"                         => [", UNIQUE(a, b))", "INDEX i1 ON p(a, a)", "UNIQUE INDEX i2 ON p(a, a) WHERE a > 0", "UNIQUE INDEX i3 ON p(a, b + 0)", "UNIQUE INDEX i4 ON p(a, a COLLATE NOCASE)"],
    "UNIQUE(a, a), then (a, b) REPLACE"                                 => [", UNIQUE(a, a), UNIQUE(a, b) ON CONFLICT REPLACE)"],
    "UNIQUE(a, b), then (a, a) REPLACE"                                 => [", UNIQUE(a, b), UNIQUE(a, a) ON CONFLICT REPLACE)"],
    "UNIQUE(a, a) REPLACE, then (a, b) REPLACE"                         => [", UNIQUE(a, a) ON CONFLICT REPLACE, UNIQUE(a, b) ON CONFLICT REPLACE)"],
    "UNIQUE(a, a), then (a, b) REPLACE, then (a, a) again as REPLACE"   => [", UNIQUE(a, a), UNIQUE(a, b) ON CONFLICT REPLACE, UNIQUE(a, a) ON CONFLICT REPLACE)"],
    "PRIMARY KEY(a, a)"                                                 => [", PRIMARY KEY(a, a))"],
    "PRIMARY KEY(a, a) WITHOUT ROWID"                                   => [", PRIMARY KEY(a, a)) WITHOUT ROWID"],
    "PRIMARY KEY(a, b, a) WITHOUT ROWID"                                => [", PRIMARY KEY(a, b, a)) WITHOUT ROWID"],
    "PRIMARY KEY(a, a), then UNIQUE(a, b)"                              => [", PRIMARY KEY(a, a), UNIQUE(a, b))"],
    "PRIMARY KEY(a, b), then UNIQUE(a, a) WITHOUT ROWID"                => [", PRIMARY KEY(a, b), UNIQUE(a, a)) WITHOUT ROWID"],
    "UNIQUE(a, a), then PRIMARY KEY(a, b) WITHOUT ROWID"                => [", UNIQUE(a, a), PRIMARY KEY(a, b)) WITHOUT ROWID"],
    "PRIMARY KEY(a, b), then UNIQUE(a, a), both REPLACE, WITHOUT ROWID" => [", PRIMARY KEY(a, b) ON CONFLICT REPLACE, UNIQUE(a, a) ON CONFLICT REPLACE) WITHOUT ROWID"],
    "UNIQUE(a, a), then PRIMARY KEY(a, b), both REPLACE, WITHOUT ROWID" => [", UNIQUE(a, a) ON CONFLICT REPLACE, PRIMARY KEY(a, b) ON CONFLICT REPLACE) WITHOUT ROWID"],
    "PRIMARY KEY(a, a COLLATE NOCASE) WITHOUT ROWID"                    => [", PRIMARY KEY(a, a COLLATE NOCASE)) WITHOUT ROWID"],
  }

  # Keys of a self-reference whose first usable index holds the column a alone.
  # C then counts the row an UPDATE of b changes as a child that finds its
  # parent again, and refuses it or hides another orphan (#382).
  KEYS_OF_ONE_COLUMN = ["UNIQUE(a, a)", "UNIQUE(a, b), UNIQUE(a, a)", "PRIMARY KEY(a, a)"]

  # Registers one example that runs each script beside C, where every
  # difference is that count's.
  def self.check_beside_c(description : String, list_of_scripts : Array(Array(String))) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      results = list_of_scripts.map { |script| ReplaceDifferential.run(script.reject(&.includes?("total_changes()"))) }
      results.compact_map(&.difference).should eq([] of String)
      list_of_named = results.flat_map(&.list_of_named).uniq
      list_of_named.should_not be_empty
      (list_of_named - [ReplaceDifferential::Named::CRefusedAValidKey, ReplaceDifferential::Named::CKeptAnOrphan]).should be_empty
    end
  end

  # What the child names: its own columns and the parent's.
  REFERENCES = [{"x, y", "(a, b)"}, {"x, y", "(b, a)"}, {"x, y", "(b, b)"}, {"x, y", "(a, nosuch)"}, {"x, y", ""},
                {"x, x", "(a, b)"}, {"x, x", "(b, a)"}]

  CHILD_ROWS = ["(1, 2)", "(1, 9)", "(9, 1)", "(1, 1)", "(1, NULL)", "(NULL, 1)", "(5, NULL)"]

  def self.create(layout : Array(String)) : Array(String)
    ["CREATE TABLE p(a, b#{layout[0]}"] + layout[1..].map { |index| "CREATE #{index}" }
  end

  # The rows of each table in *tables*, in an order of their own.
  def self.rows(tables : Array(String)) : Array(String)
    tables.map { |table| "SELECT * FROM #{table} ORDER BY 1, 2" }
  end

  # COMMIT and then ROLLBACK, which ends the transaction a refused COMMIT
  # leaves open, reading every table after both.
  def self.transaction(statements : Array(String), tables : Array(String) = ["p", "c"]) : Array(String)
    ["BEGIN"] + statements + ["SELECT changes(), total_changes()", "COMMIT"] + rows(tables) + ["ROLLBACK"] + rows(tables)
  end

  # The scripts of one parent and child: child writes, parent updates,
  # deletes with and without a repair, and DROP with stored children.
  def self.scripts(parent : Array(String), child : String, list_of_child_rows : Array(String) = CHILD_ROWS) : Array(Array(String))
    parent_rows = "INSERT INTO p VALUES (1, 9), (2, 8)"
    stored = parent + [child, parent_rows, "INSERT INTO c VALUES #{list_of_child_rows.join(", ")}", ON]
    [
      parent + [child, ON, parent_rows] + list_of_child_rows.flat_map { |row| transaction(["INSERT INTO c VALUES #{row}"]) },
      stored + ["PRAGMA foreign_key_check"] + transaction(["UPDATE p SET b = 7 WHERE a = 1"]) + transaction(["UPDATE p SET a = 5 WHERE a = 1"]),
      stored + transaction(["DELETE FROM p WHERE a = 1", "INSERT INTO p VALUES (1, 9)"]) + transaction(["DELETE FROM p WHERE a = 1"]),
      stored + ["DROP TABLE p", "SELECT changes(), total_changes()", "SELECT name FROM sqlite_schema ORDER BY name", "SELECT * FROM c ORDER BY 1, 2"],
    ]
  end
end

describe "The parent key a foreign key uses against C SQLite (#274, #350)" do
  ForeignKeyParentKeys::LAYOUTS.each do |layout, parent|
    ForeignKeyParentKeys::REFERENCES.each do |columns, reference|
      scripts = ForeignKeyParentKeys::MODES.flat_map do |mode|
        ForeignKeyParentKeys.scripts(ForeignKeyParentKeys.create(parent),
          "CREATE TABLE c(x, y, FOREIGN KEY(#{columns}) REFERENCES p#{reference}#{mode})")
      end
      ForeignKeyDifferential.check_each("#{layout}: (#{columns}) REFERENCES p#{reference}", scripts)
    end
  end

  ["", " WITHOUT ROWID"].each do |without_rowid|
    ["(a, b, a)", "(a, a, b)", "(b, a, a)", "(a, b, b)", ""].each do |reference|
      ["x, y, z", "x, y, x"].each do |columns|
        scripts = ForeignKeyParentKeys::MODES.flat_map do |mode|
          ForeignKeyParentKeys.scripts(["CREATE TABLE p(a, b, PRIMARY KEY(a, b, a))#{without_rowid}"],
            "CREATE TABLE c(x, y, z, FOREIGN KEY(#{columns}) REFERENCES p#{reference}#{mode})",
            ["(1, 9, 1)", "(1, 9, 3)", "(1, 1, 9)", "(9, 1, 1)", "(1, 9, NULL)", "(NULL, 9, 1)"])
        end
        ForeignKeyDifferential.check_each("PRIMARY KEY(a, b, a)#{without_rowid}: (#{columns}) REFERENCES p#{reference}", scripts)
      end
    end
  end

  # Two keys, so the action's SET list and the rows it changes tell which
  # one was taken. Only the scripts that change a parent row run an action.
  ForeignKeyParentKeys::LAYOUTS.each do |layout, parent|
    next unless layout.includes?("then")
    ["(a, b)", "(b, a)"].each do |reference|
      scripts = ["ON DELETE SET NULL ON UPDATE CASCADE", "ON DELETE CASCADE ON UPDATE SET NULL"].flat_map do |actions|
        ForeignKeyParentKeys.scripts(ForeignKeyParentKeys.create(parent),
          "CREATE TABLE c(x, y, FOREIGN KEY(x, y) REFERENCES p#{reference} #{actions})")[1..2]
      end
      ForeignKeyDifferential.check_each("#{layout}: the actions of REFERENCES p#{reference}", scripts)
    end
  end

  # A row that is its own parent pairs its own columns.
  ["UNIQUE(a, b)", "UNIQUE(a, a)", "UNIQUE(a, a), UNIQUE(a, b)", "UNIQUE(a, b), UNIQUE(a, a)", "PRIMARY KEY(a, a)"].each do |key|
    ["", " WITHOUT ROWID"].each do |without_rowid|
      next unless without_rowid.empty? || key.starts_with?("PRIMARY")
      ["(a, b)", "(b, a)", ""].each do |reference|
        scripts = ForeignKeyParentKeys::MODES.map do |mode|
          ["CREATE TABLE s(a, b, x, y, #{key}, FOREIGN KEY(x, y) REFERENCES s#{reference}#{mode})#{without_rowid}", ForeignKeyParentKeys::ON] +
            ["(1, 2, 1, 2)", "(3, 4, 3, 5)", "(5, 5, 5, 5)", "(6, 7, 6, NULL)", "(8, 1, 1, 8)"].flat_map do |row|
              ForeignKeyParentKeys.transaction(["INSERT INTO s VALUES #{row}"], ["s"])
            end +
            ForeignKeyParentKeys.transaction(["UPDATE s SET b = 9 WHERE a = 1"], ["s"]) +
            ForeignKeyParentKeys.transaction(["UPDATE s SET a = 9 WHERE a = 5"], ["s"]) +
            ForeignKeyParentKeys.transaction(["INSERT INTO s VALUES (10, 10, 11, 11)", "UPDATE s SET b = 12 WHERE a = 5"], ["s"]) +
            ForeignKeyParentKeys.transaction(["DELETE FROM s WHERE a = 5"], ["s"])
        end
        if ForeignKeyParentKeys::KEYS_OF_ONE_COLUMN.includes?(key) && !without_rowid.presence && !reference.empty?
          ForeignKeyParentKeys.check_beside_c("#{key}: a self-reference to s#{reference}", scripts)
        else
          ForeignKeyDifferential.check_each("#{key}#{without_rowid}: a self-reference to s#{reference}", scripts)
        end
      end
    end
  end
end

# The layouts that three rounds of review of these foreign keys turned on,
# each with the statements that decide it.
describe "The layouts that decide a foreign key's parent key against C SQLite" do
  on = ForeignKeyParentKeys::ON
  off = ForeignKeyParentKeys::OFF
  tables = ["p", "c"]

  context "with REFERENCES p(b, b), which leaves out a column of UNIQUE(a, b)" do
    [", UNIQUE(a, b))", ", PRIMARY KEY(a, b)) WITHOUT ROWID", ", UNIQUE(a, b), UNIQUE(a, a))"].each do |keys|
      ForeignKeyDifferential.check("skips the generated column's action in DROP and enforces the sibling key for p(a, b#{keys}", [
        "CREATE TABLE p(a, b#{keys}",
        "CREATE UNIQUE INDEX pa ON p(a)",
        "CREATE TABLE c(x, g AS (x), FOREIGN KEY(g, x) REFERENCES p(b, b) ON DELETE SET NULL)",
        "CREATE TABLE d(x REFERENCES p(a))",
        "INSERT INTO p VALUES (1, 2)",
        "INSERT INTO c VALUES (2)",
        "INSERT INTO d VALUES (1)",
        on,
        "DELETE FROM p",
        "DROP TABLE p",
        "SELECT * FROM p",
        "DELETE FROM d",
        "DROP TABLE p",
        "SELECT changes(), total_changes()",
        "SELECT name FROM sqlite_schema ORDER BY name",
        "SELECT * FROM c",
        "SELECT * FROM d",
      ])
    end
  end

  context "with UNIQUE(a, a) and REFERENCES p(a, b)" do
    ForeignKeyDifferential.check("sets only the paired child column to NULL and leaves the other column's malformed key alone", [
      "CREATE TABLE p(a, b, UNIQUE(a, a))",
      "CREATE TABLE c(x REFERENCES p(b), y, FOREIGN KEY(y, x) REFERENCES p(a, b) ON DELETE SET NULL)",
      "INSERT INTO p VALUES (1, 9), (2, 9)",
      "INSERT INTO c VALUES (9, 1), (9, 2)",
      on,
      "DELETE FROM p WHERE a = 1",
      "DROP TABLE p",
      "SELECT changes(), total_changes()",
      "SELECT name FROM sqlite_schema ORDER BY name",
      "SELECT * FROM c ORDER BY 1, 2",
    ])

    ForeignKeyDifferential.check("keeps a second deferred orphan after the first, with an unpaired NULL, is repaired", [
      "CREATE TABLE p(a, b, UNIQUE(a, a))",
      "CREATE TABLE c(x, y, FOREIGN KEY(y, x) REFERENCES p(a, b) DEFERRABLE INITIALLY DEFERRED)",
      on,
    ] + ForeignKeyParentKeys.transaction(["INSERT INTO c VALUES (NULL, 5)", "INSERT INTO c VALUES (3, 6)", "INSERT INTO p VALUES (5, 9)"]) +
                                                                                                                       ForeignKeyParentKeys.transaction(["INSERT INTO p VALUES (1, 9)", "INSERT INTO c VALUES (NULL, 1)"]) +
                                                                                                                       ForeignKeyParentKeys.transaction(["DELETE FROM p", "DELETE FROM c"]))
  end

  context "with two usable keys, one of which repeats a column" do
    ["UNIQUE(a, a), UNIQUE(a, b)", "UNIQUE(a, b), UNIQUE(a, a)", "UNIQUE(a, a), UNIQUE(a, b) ON CONFLICT REPLACE",
     "UNIQUE(a, b) ON CONFLICT REPLACE, UNIQUE(a, a)"].each do |keys|
      ForeignKeyParentKeys::MODES.each do |mode|
        ForeignKeyDifferential.check("checks orphans, NULLs and a parent UPDATE against #{keys}#{mode}", [
          "CREATE TABLE p(a, b, #{keys})",
          "CREATE TABLE c(x, y, FOREIGN KEY(x, y) REFERENCES p(a, b)#{mode})",
          on,
          "INSERT INTO p VALUES (1, 9)",
        ] + ["(1, 2)", "(5, NULL)", "(NULL, 5)", "(1, 9)"].flat_map { |row| ForeignKeyParentKeys.transaction(["INSERT INTO c VALUES #{row}"]) } +
                                                                                                         ForeignKeyParentKeys.transaction(["UPDATE p SET b = 8"]) +
                                                                                                         ForeignKeyParentKeys.transaction(["UPDATE p SET a = 8"]))
      end
    end
  end

  context "with PRIMARY KEY(a, a) and no parent columns named" do
    ForeignKeyParentKeys::MODES.each do |mode|
      parent = ["CREATE TABLE p(a, b, PRIMARY KEY(a, a))", "INSERT INTO p VALUES (1, 9), (2, 9)"]
      child = "CREATE TABLE c(x, y, FOREIGN KEY(x, y) REFERENCES p#{mode})"
      rows = ["(1, 1)", "(5, NULL)", "(NULL, 5)", "(1, 2)", "(2, 1)"]
      ForeignKeyDifferential.check("asks for both child values, whichever row holds one of them#{mode}",
        parent + [child, on] + rows.flat_map { |row| ForeignKeyParentKeys.transaction(["INSERT INTO c VALUES #{row}"]) })
      stored = parent + [child, off, "INSERT INTO c VALUES #{rows.join(", ")}", on, "PRAGMA foreign_key_check"]
      ForeignKeyDifferential.check("counts the children a DELETE and DROP leave without that parent#{mode}",
        stored + ForeignKeyParentKeys.transaction(["DELETE FROM p WHERE a = 2"]) + ["DROP TABLE p"] + ForeignKeyParentKeys.rows(tables) +
        ["DELETE FROM c WHERE x = 1 AND y = 1", "DROP TABLE p", "SELECT name FROM sqlite_schema ORDER BY name"] + ForeignKeyParentKeys.rows(["c"]))
    end
  end

  # fkParentIsModified reads the names in REFERENCES: an UPDATE of b looks
  # for children although no term of UNIQUE(a, a) holds b. It then finds the
  # row that is its own parent, which C counts only when the new key is added,
  # and the engine not at all (#382).
  context "with an UPDATE of a named parent column the key has no term for" do
    ReplaceDifferential.check_named("accepts it for a row that is its own parent under an immediate key", ReplaceDifferential::Named::CRefusedAValidKey, [
      "CREATE TABLE s(a, b, x, y, UNIQUE(a, a), FOREIGN KEY(x, y) REFERENCES s(a, b))",
      on,
      "INSERT INTO s VALUES (1, 2, 1, 2), (3, 4, 1, 2)",
      "UPDATE s SET b = 9 WHERE a = 3",
      "UPDATE s SET b = 9 WHERE a = 1",
    ])

    ReplaceDifferential.check_named("refuses the COMMIT that leaves another deferred orphan beside it", ReplaceDifferential::Named::CKeptAnOrphan, [
      "CREATE TABLE s(a, b, x, y, UNIQUE(a, a), FOREIGN KEY(x, y) REFERENCES s(a, b) DEFERRABLE INITIALLY DEFERRED)",
      on,
      "INSERT INTO s VALUES (5, 5, 5, 5)",
    ] + ForeignKeyParentKeys.transaction(["INSERT INTO s VALUES (10, 10, 11, 11)", "UPDATE s SET b = 12 WHERE a = 5"], ["s"]))
  end

  # convertToWithoutRowidTable drops a repeated term, so the key an implied
  # reference takes has one column here.
  context "with a WITHOUT ROWID PRIMARY KEY that repeats a column" do
    ForeignKeyParentKeys::MODES.each do |mode|
      ForeignKeyDifferential.check("takes PRIMARY KEY(a, a) as a key of one column#{mode}", [
        "CREATE TABLE p(a, b, PRIMARY KEY(a, a)) WITHOUT ROWID",
        "CREATE TABLE c(x, y REFERENCES p#{mode})",
        on,
        "INSERT INTO p VALUES (1, 9)",
      ] + ["(7, 1)", "(1, 7)", "(7, NULL)"].flat_map { |row| ForeignKeyParentKeys.transaction(["INSERT INTO c VALUES #{row}"]) } +
                                                                                            ForeignKeyParentKeys.transaction(["DELETE FROM p"]))
      ForeignKeyDifferential.check("takes PRIMARY KEY(a, b, a) as a key of two columns#{mode}", [
        "CREATE TABLE p(a, b, PRIMARY KEY(a, b, a)) WITHOUT ROWID",
        "CREATE TABLE c(x, y, FOREIGN KEY(x, y) REFERENCES p#{mode})",
        on,
        "INSERT INTO p VALUES (1, 2)",
      ] + ["(1, 2)", "(2, 1)", "(1, NULL)"].flat_map { |row| ForeignKeyParentKeys.transaction(["INSERT INTO c VALUES #{row}"]) } +
                                                                                                ForeignKeyParentKeys.transaction(["DELETE FROM p"]))
      ForeignKeyDifferential.check("keeps both terms of PRIMARY KEY(a, a COLLATE NOCASE)#{mode}", [
        "CREATE TABLE p(a, b, PRIMARY KEY(a, a COLLATE NOCASE)) WITHOUT ROWID",
        "CREATE TABLE c(x, y, FOREIGN KEY(x, y) REFERENCES p#{mode})",
        on,
        "INSERT INTO p VALUES ('a', 9)",
      ] + ["('a', 'A')", "('A', 'a')", "('b', 'A')"].flat_map { |row| ForeignKeyParentKeys.transaction(["INSERT INTO c VALUES #{row}"]) })
    end
  end
end

# C leaves out the new-parent check of the one key whose SET NULL action
# runs (isSetNullAction), and still checks a sibling on the same columns.
describe "Two foreign keys on the same child columns against C SQLite" do
  deferred = "DEFERRABLE INITIALLY DEFERRED"

  # p's UNIQUE(a, a) pairs only y with the first key and only x with the
  # second, so SET NULL on y leaves x without a parent.
  ForeignKeyDifferential.check("counts the sibling key's orphan after a SET NULL action", [
    "CREATE TABLE p(a, b, UNIQUE(a, a))",
    "CREATE TABLE c(x, y, z, FOREIGN KEY(y, x) REFERENCES p(a, b) ON DELETE SET NULL #{deferred}, " \
    "FOREIGN KEY(y, x) REFERENCES p(b, a) ON DELETE SET NULL #{deferred})",
    "PRAGMA foreign_keys = ON",
    "INSERT INTO p VALUES (1, 1)",
  ] + ForeignKeyParentKeys.transaction(["INSERT INTO c VALUES (2, 1, 1)", "DELETE FROM p", "PRAGMA foreign_key_check"], ["p", "c"]))

  script = ->(sibling : String) do
    ["CREATE TABLE p(a UNIQUE, b UNIQUE)",
     "CREATE TABLE c(k, x REFERENCES p(a) ON DELETE SET NULL REFERENCES #{sibling})",
     "CREATE TRIGGER t BEFORE INSERT ON c BEGIN DELETE FROM p WHERE a = 9; END",
     "PRAGMA foreign_keys = ON",
     "INSERT INTO p VALUES (1, 2)",
     "INSERT INTO c VALUES (0, 2)",
     "INSERT INTO c VALUES (1, 1)",
     "INSERT INTO c VALUES (2, 7)",
     "SELECT * FROM c ORDER BY k"]
  end

  # C checks the sibling key alone, whose parent (0, 2) finds (#421).
  ReplaceDifferential.check_named("refuses an orphan of the key whose SET NULL action a BEFORE INSERT trigger coded, beside a sibling key on another parent column",
    ReplaceDifferential::Named::CKeptAnOrphan, script.call("p(b)"))
  ForeignKeyDifferential.check("refuses an orphan of a sibling key on the same parent column after a BEFORE INSERT trigger coded a SET NULL action",
    script.call("p(a) ON DELETE SET NULL"))
end
