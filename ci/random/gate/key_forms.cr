# Every combination of a table that names itself, its rows, and one statement
# that replaces, moves, adds or updates parents and children (#421, #422). Not
# random: number N is always the same script, so a set of all of them says which
# forms leave a row without its parent and which valid ones are refused.
module KeyForms
  ACTIONS = ["ON DELETE SET NULL", "ON DELETE SET DEFAULT", "ON DELETE CASCADE", "ON UPDATE SET NULL", "ON DELETE CASCADE ON UPDATE SET NULL",
             "ON DELETE SET NULL ON UPDATE SET NULL", "ON DELETE SET NULL ON UPDATE CASCADE", "ON DELETE SET DEFAULT ON UPDATE CASCADE", "NO ACTION"]
  PARENTS = ["a", "id"]
  TABLES  = ["INTEGER PRIMARY KEY", "PRIMARY KEY", "WITHOUT ROWID"]
  TIMES   = ["immediate", "deferred"]
  CLAUSES = ["OR REPLACE", "ON CONFLICT REPLACE"]

  # Rows (id, a, d): the parents have one number for id and a, so d names them
  # by either key.
  ROWS = {
    "a parent and its child"                         => "(2, 2, NULL), (1, 1, 2)",
    "a parent that names itself, and its child"      => "(2, 2, 2), (1, 1, 2)",
    "a parent and two children"                      => "(2, 2, NULL), (1, 1, 2), (4, 4, 2)",
    "a parent and its child, the parent's row first" => "(1, 1, NULL), (2, 2, 1)",
    "two rows without a parent"                      => "(2, 2, NULL), (1, 1, NULL)",
    "a row that names itself"                        => "(2, 2, NULL), (1, 1, 1)",
    "a row, its child and the child's child"         => "(2, 2, NULL), (1, 1, 2), (4, 4, 1)",
  }

  # OTHER is the key d does not name, PARENT the one it names. In a row (id, a)
  # of an INSERT, N/M is a row whose OTHER is N and whose PARENT is M.
  WRITES = {
    "UPDATE of one row to its parent's other key"        => "UPDATE%R t SET OTHER = 2 WHERE id = 1",
    "the same, and d set to that parent"                 => "UPDATE%R t SET OTHER = 2, d = 2 WHERE id = 1",
    "the same, and d set to a missing parent"            => "UPDATE%R t SET OTHER = 2, d = 9 WHERE id = 1",
    "UPDATE that moves a row off its own reference"      => "UPDATE%R t SET PARENT = 7, d = 1 WHERE id = 1",
    "UPDATE of all rows to one new key"                  => "UPDATE%R t SET OTHER = 3",
    "UPDATE of all rows to one old key"                  => "UPDATE%R t SET OTHER = 2",
    "UPDATE of all rows to one key, and d"               => "UPDATE%R t SET OTHER = 3, d = 2",
    "UPDATE that moves parents and children together"    => "UPDATE%R t SET PARENT = PARENT + 10, d = d + 10",
    "UPDATE that moves them down together"               => "UPDATE%R t SET PARENT = PARENT - 10, d = d - 10",
    "UPDATE that moves only the parents' key"            => "UPDATE%R t SET PARENT = PARENT + 10",
    "UPDATE of d to the row's own new key"               => "UPDATE%R t SET PARENT = PARENT + 10, d = PARENT + 10",
    "INSERT over a parent, a child of it"                => "INSERT%R INTO t(id, a, d) VALUES (2/8, 2)",
    "INSERT over a parent with the same key"             => "INSERT%R INTO t(id, a, d) VALUES (8/2, 2)",
    "INSERT over a parent, a missing parent"             => "INSERT%R INTO t(id, a, d) VALUES (2/8, 9)",
    "INSERT, no conflict, a missing parent"              => "INSERT%R INTO t(id, a, d) VALUES (8, 8, 9)",
    "INSERT of a parent, then its child"                 => "INSERT%R INTO t(id, a, d) VALUES (8, 8, NULL), (9, 9, 8)",
    "INSERT of a child, then its parent"                 => "INSERT%R INTO t(id, a, d) VALUES (9, 9, 8), (8, 8, NULL)",
    "INSERT of two rows that name each other"            => "INSERT%R INTO t(id, a, d) VALUES (9, 9, 8), (8, 8, 9)",
    "INSERT of a parent, its child, a row over it"       => "INSERT%R INTO t(id, a, d) VALUES (8, 8, NULL), (9, 9, 8), (8/7, NULL)",
    "INSERT of a child, its parent, a row over it"       => "INSERT%R INTO t(id, a, d) VALUES (9, 9, 8), (8, 8, NULL), (8/7, NULL)",
    "INSERT ... SELECT, parent first"                    => "INSERT%R INTO t(id, a, d) SELECT id, a, d FROM s ORDER BY id",
    "INSERT ... SELECT, child first"                     => "INSERT%R INTO t(id, a, d) SELECT id, a, d FROM s ORDER BY id DESC",
    "INSERT ... SELECT, child first, one parent missing" => "INSERT%R INTO t(id, a, d) SELECT id, a, d + (id = 7) FROM s ORDER BY id DESC",
    "upsert to the parent's other key"                   => "INSERT%R INTO t(id, a, d) VALUES (1, 9, NULL) ON CONFLICT(id) DO UPDATE SET OTHER = 2",
    "the same upsert, and d set to that parent"          => "INSERT%R INTO t(id, a, d) VALUES (1, 9, NULL) ON CONFLICT(id) DO UPDATE SET OTHER = 2, d = 2",
    "upsert that sets a missing parent"                  => "INSERT%R INTO t(id, a, d) VALUES (1, 9, NULL) ON CONFLICT(id) DO UPDATE SET d = 9",
    "upsert, no conflict, a missing parent"              => "INSERT%R INTO t(id, a, d) VALUES (8, 8, 9) ON CONFLICT(id) DO UPDATE SET a = 2",
    "upsert of a child, then of its parent"              => "INSERT%R INTO t(id, a, d) VALUES (9, 9, 8), (8, 8, NULL) ON CONFLICT(id) DO UPDATE SET d = NULL",
    "upsert that moves the parent, then adds its child"  => "INSERT%R INTO t(id, a, d) VALUES (2, 2, NULL), (9, 9, 12) ON CONFLICT(id) DO UPDATE SET PARENT = 12",
  }

  # What foreign_keys OFF leaves before the statement runs with them ON. Last, so
  # that the numbers of the scripts without an old orphan stay.
  BEGINNINGS = {
    "every row has its parent"     => nil,
    "a row without a parent aside" => "INSERT INTO t(id, a, d) VALUES (5, 5, 77)",
    "row 2, a parent, is deleted"  => "DELETE FROM t WHERE id = 2",
  }

  DIMENSIONS = [ACTIONS, PARENTS, TABLES, TIMES, CLAUSES, ROWS.keys, WRITES.keys, BEGINNINGS.keys]
  SIZE       = DIMENSIONS.product(1_u64, &.size)

  # What script *number* combines, one name of each dimension.
  def self.form(number : UInt64) : Array(String)
    raise ArgumentError.new("there are #{SIZE} scripts, 0 to #{SIZE - 1}") unless number < SIZE
    rest = number
    DIMENSIONS.map do |names|
      rest, position = rest.divmod(names.size)
      names[position]
    end
  end

  def self.statements(number : UInt64) : Array(String)
    action, parent, table, time, clause, rows, write, beginning = form(number)
    other = parent == "a" ? "id" : "a"
    kind = table == "WITHOUT ROWID" ? "PRIMARY KEY" : table
    on_conflict = clause == "OR REPLACE" ? "" : " #{clause}"
    key = "REFERENCES t(#{parent})#{" #{action}" unless action == "NO ACTION"}#{" DEFERRABLE INITIALLY DEFERRED" if time == "deferred"}"
    sql = WRITES[write].sub("%R", clause == "OR REPLACE" ? " OR REPLACE" : "").gsub("OTHER", other).gsub("PARENT", parent)
    sql = sql.gsub(/(\d)\/(\d)/) { other == "id" ? "#{$1}, #{$2}" : "#{$2}, #{$1}" }
    orphan = BEGINNINGS[beginning]
    list = ["PRAGMA foreign_keys = #{orphan ? "OFF" : "ON"}", "CREATE TABLE t(id #{kind}#{on_conflict}, a UNIQUE#{on_conflict}, d #{key})#{" WITHOUT ROWID" if table == "WITHOUT ROWID"}"]
    list << "CREATE TABLE s(id, a, d)" << "INSERT INTO s VALUES (6, 6, NULL), (7, 7, 6), (8, 8, 7)" if sql.includes?("FROM s")
    list << "INSERT INTO t(id, a, d) VALUES #{ROWS[rows]}"
    list << orphan << "PRAGMA foreign_keys = ON" if orphan
    list << sql
  end

  # For scripts with one result: how often each name of each dimension occurs,
  # and the shortest script.
  def self.summary(numbers : Array(UInt64)) : String
    forms = numbers.map { |number| form(number) }
    lines = DIMENSIONS.map_with_index do |names, position|
      counts = forms.tally_by(&.[position])
      counts.size == names.size && counts.values.uniq!.size == 1 ? "    all #{names.size} alike" : "    " + counts.map { |name, count| "#{name}: #{count}" }.join("; ")
    end
    shortest = numbers.map { |number| statements(number) }.min_by(&.sum(&.size))
    (lines << "    shortest: #{shortest.join("; ")}").join("\n")
  end
end
