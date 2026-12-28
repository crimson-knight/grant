require "./query_oracle"

# The facts of ALTER TABLE ... RENAME COLUMN: every place of a stored
# statement that can name a column, whose column it names, how the name is
# qualified and quoted, and the new name. The walk
# (column_rename_rules_spec.cr) and the comparison with C SQLite
# (column_rename_differential_spec.cr) both go through them.
#
# Each statement is put together from the parts of its case. So is the text it
# has to become, which uses nothing of the engine.
module ColumnRenameWalk
  # Whose column a name means.
  enum Owner
    # The renamed table's.
    Renamed
    # Another table's column of the same name.
    Other
    # None: a double-quoted text that spells the new name.
    TextLikeTheNewName
    # None: a double-quoted text that spells the old name.
    TextLikeTheOldName

    def text? : Bool
      text_like_the_new_name? || text_like_the_old_name?
    end
  end

  enum Qualifier
    Bare
    Table
    Alias
    New
    Old
    Excluded
  end

  ANYWHERE    = [Qualifier::Bare, Qualifier::Table, Qualifier::Alias]
  NO_ALIAS    = [Qualifier::Bare, Qualifier::Table]
  UPSERT_ROWS = [Qualifier::Bare, Qualifier::Table, Qualifier::Excluded]
  TRIGGER_ROW = [Qualifier::New, Qualifier::Old]
  UNQUALIFIED = [Qualifier::Bare]

  QUOTES = ["", %(""), "[]", "``"]
  # A list of names takes a string too.
  LIST_QUOTES = QUOTES + ["''"]

  # One place of a stored statement. In its text `{c}` is the name, `{from}` the
  # table with its alias, `{table}` the table alone, and `{own}` the plain name of
  # the column where the statement defines the table `p` that has it.
  #
  # *holds_text*: a double-quoted text can stand there. *defines_table*: the
  # statement is that of the renamed table itself. *refused*: Grant does not
  # read the place, so the RENAME has to fail. *as_in_c*: C stores the same.
  record Place, name : String, list_of_statements : Array(String), list_of_qualifiers : Array(Qualifier),
    list_of_quotes : Array(String) = QUOTES, holds_text : Bool = true, defines_table : Bool = false,
    refused : Bool = false, as_in_c : Bool = true

  private def self.view(name : String, query : String, **options) : Place
    Place.new(name, ["CREATE VIEW x AS #{query}"], ANYWHERE, **options)
  end

  private def self.step(name : String, statement : String, list_of_qualifiers : Array(Qualifier), **options) : Place
    Place.new(name, ["CREATE TRIGGER x AFTER INSERT ON log BEGIN #{statement}; END"], list_of_qualifiers, **options)
  end

  private def self.list(name : String, statement : String) : Place
    step(name, statement, UNQUALIFIED, list_of_quotes: LIST_QUOTES, holds_text: false)
  end

  private def self.definition(name : String, columns : String, **options) : Place
    Place.new(name, ["CREATE TABLE p(id INTEGER PRIMARY KEY, #{columns})"], **options, defines_table: true)
  end

  PLACES = [
    view("a result column", "SELECT {c} FROM {from}"),
    view("a result column whose alias is the old name", "SELECT {c} AS email FROM {from}"),
    view("DISTINCT", "SELECT DISTINCT {c} FROM {from}"),
    view("WHERE", "SELECT id FROM {from} WHERE {c} > 'a'"),
    view("GROUP BY and HAVING", "SELECT count(*) FROM {from} GROUP BY {c} HAVING max({c}) > 'a'"),
    view("ORDER BY", "SELECT id FROM {from} ORDER BY {c} DESC, id"),
    view("ORDER BY with a collation", "SELECT id FROM {from} ORDER BY {c} COLLATE NOCASE, id"),
    view("the second SELECT of a compound", "SELECT 'z' UNION ALL SELECT {c} FROM {from}"),
    view("the ORDER BY of a compound", "SELECT {c} FROM {from} UNION SELECT 'z' ORDER BY {c}", holds_text: false),
    view("a scalar subquery", "SELECT (SELECT {c} FROM {from} ORDER BY id LIMIT 1)"),
    view("an IN subquery", "SELECT v FROM log WHERE v IN (SELECT {c} FROM {from})"),
    view("the outer row of a subquery", "SELECT (SELECT count(*) FROM seen WHERE {c} > 'a') FROM {from}"),
    view("a WITH query", "WITH w AS (SELECT {c} AS y FROM {from}) SELECT y FROM w"),
    view("a recursive WITH query", "WITH RECURSIVE w(y, step) AS (SELECT {c}, 1 FROM {from} UNION ALL SELECT y || 'x', step + 1 FROM w WHERE step < 2) SELECT y FROM w"),
    view("a FROM subquery", "SELECT s.y FROM (SELECT {c} AS y FROM {from}) AS s"),
    view("the ON of a join", "SELECT l.w FROM log AS l LEFT JOIN {from} ON l.v = {c}"),
    view("functions, FILTER, CASE and CAST", "SELECT count(DISTINCT {c}), count({c}) FILTER (WHERE {c} > 'a'), max(CASE {c} WHEN 'a' THEN {c} ELSE CAST({c} AS TEXT) END) FROM {from}"),
    view("a row value", "SELECT id FROM {from} WHERE ({c}, id) = ('a', 1)"),
    view("LIMIT", "SELECT id FROM t ORDER BY id LIMIT (SELECT count({c}) FROM {from})"),
    view("a WITH query nothing reads", "WITH w AS (SELECT {c} FROM {from}) SELECT 1", holds_text: false, refused: true, as_in_c: false),
    Place.new("a view with a column list", ["CREATE VIEW x(email) AS SELECT {c} FROM {from}"], ANYWHERE),

    step("INSERT ... SELECT", "INSERT INTO seen SELECT {c} FROM {from}", ANYWHERE),
    step("a subquery in VALUES", "INSERT INTO seen VALUES ((SELECT max({c}) FROM {from}))", ANYWHERE),
    step("UPDATE ... FROM", "UPDATE seen SET v = {c} FROM {from} WHERE {c} <> seen.v AND id = 1", ANYWHERE),
    step("a SELECT step", "SELECT RAISE(ABORT, 'found') FROM {from} WHERE {c} = 'nowhere'", ANYWHERE),
    step("SET and WHERE of UPDATE", "UPDATE {table} SET kind = {c} || 'x' WHERE {c} > 'a'", NO_ALIAS),
    step("DELETE", "DELETE FROM {table} WHERE {c} = 'a'", NO_ALIAS),
    step("SET and WHERE of an upsert", "INSERT INTO {table}(id, kind) VALUES (1, 'q') ON CONFLICT(id) DO UPDATE SET kind = coalesce({c}, 'none') || 'x' WHERE coalesce({c}, 'b') > ''", UPSERT_ROWS),
    Place.new("the second clause of an upsert", ["CREATE UNIQUE INDEX i ON {table}(kind)",
                                                 "CREATE TRIGGER x AFTER INSERT ON log BEGIN INSERT INTO {table}(id, kind) VALUES (1, 'q') ON CONFLICT(kind) DO NOTHING ON CONFLICT(id) DO UPDATE SET kind = coalesce({c}, 'none') WHERE coalesce({c}, 'b') > ''; END"],
      UPSERT_ROWS, holds_text: false, as_in_c: false),
    step("the target of an upsert", "INSERT INTO {table} VALUES (8, 'a', 'q') ON CONFLICT({c}) DO UPDATE SET kind = 'met'", UNQUALIFIED, holds_text: false),
    Place.new("the target's WHERE of an upsert", ["CREATE UNIQUE INDEX i ON {table}(kind) WHERE {c} > ''",
                                                  "CREATE TRIGGER x AFTER INSERT ON log BEGIN INSERT INTO {table} VALUES (8, 'h', 'k') ON CONFLICT(kind) WHERE {c} > '' DO UPDATE SET kind = 'met'; END"],
      UNQUALIFIED, holds_text: false),
    list("the columns of INSERT", "INSERT INTO {table}({c}, kind) VALUES ('new', 'q')"),
    list("the columns of REPLACE", "REPLACE INTO {table}(id, {c}) VALUES (1, 'new')"),
    list("what UPDATE sets", "UPDATE {table} SET {c} = 'new' WHERE id = 1"),
    list("a row value UPDATE sets", "UPDATE {table} SET ({c}, kind) = ('new', 'q') WHERE id = 1"),
    list("what an upsert sets", "INSERT INTO {table}(id) VALUES (1) ON CONFLICT(id) DO UPDATE SET {c} = 'new'"),
    Place.new("WHEN and the steps of a trigger", ["CREATE TRIGGER x AFTER UPDATE ON {table} WHEN {c} > '' BEGIN INSERT INTO seen VALUES ({c}); END"], TRIGGER_ROW, holds_text: false),
    Place.new("the trigger's row in an upsert", ["CREATE TRIGGER x AFTER UPDATE ON {table} BEGIN INSERT INTO n VALUES (1, 'q') ON CONFLICT(id) DO UPDATE SET kind = {c} WHERE {c} > ''; END"], TRIGGER_ROW, holds_text: false),
    Place.new("UPDATE OF", ["CREATE TRIGGER x AFTER UPDATE OF {c} ON {table} BEGIN INSERT INTO seen VALUES ('fired'); END"], UNQUALIFIED, LIST_QUOTES, holds_text: false),

    Place.new("an index column", ["CREATE UNIQUE INDEX x ON {table}({c} COLLATE NOCASE)"], UNQUALIFIED, LIST_QUOTES, holds_text: false),
    Place.new("an index expression", ["CREATE UNIQUE INDEX x ON {table}(lower({c}))"], UNQUALIFIED, holds_text: false),
    Place.new("the WHERE of an index", ["CREATE UNIQUE INDEX x ON {table}(kind) WHERE {c} > 'a'"], NO_ALIAS),

    definition("the column's own definition", "{c} TEXT UNIQUE, kind TEXT", list_of_qualifiers: UNQUALIFIED, list_of_quotes: LIST_QUOTES, holds_text: false),
    definition("a column's CHECK", "{own} TEXT, kind TEXT CHECK ({c} <> 'bad')", list_of_qualifiers: NO_ALIAS),
    definition("a table's CHECK", "{own} TEXT, kind TEXT, CHECK (length({c}) < 3)", list_of_qualifiers: NO_ALIAS),
    definition("a generated column", "{own} TEXT, kind TEXT, made TEXT GENERATED ALWAYS AS ({c} || 'x') STORED", list_of_qualifiers: UNQUALIFIED),
    definition("a UNIQUE key", "{own} TEXT, kind TEXT, UNIQUE ({c} COLLATE NOCASE)", list_of_qualifiers: UNQUALIFIED, list_of_quotes: LIST_QUOTES, holds_text: false),
    definition("the columns of a foreign key", "{own} TEXT, kind TEXT, FOREIGN KEY ({c}) REFERENCES n(id)", list_of_qualifiers: UNQUALIFIED, list_of_quotes: LIST_QUOTES, holds_text: false),
    definition("a foreign key to its own table", "{own} TEXT UNIQUE, kind TEXT REFERENCES p({c})", list_of_qualifiers: UNQUALIFIED, list_of_quotes: LIST_QUOTES, holds_text: false),
    Place.new("a foreign key to the table", ["CREATE TABLE p(id INTEGER PRIMARY KEY, email TEXT REFERENCES {table}({c}), kind TEXT)"], UNQUALIFIED, LIST_QUOTES, holds_text: false),
  ]

  # `t` and `o` have the same columns, `n` has no email.
  BASE = ["CREATE TABLE t(id INTEGER PRIMARY KEY, {t} TEXT UNIQUE, kind TEXT)", "CREATE TABLE o(id INTEGER PRIMARY KEY, email TEXT UNIQUE, kind TEXT)",
          "CREATE TABLE n(id INTEGER PRIMARY KEY, kind TEXT)", "CREATE TABLE log(v TEXT, w TEXT)", "CREATE TABLE seen(v TEXT)"]
  ROWS = ["INSERT INTO t VALUES (1, 'a', 'k'), (2, 'b', 'l'), (3, 'mail', 'email')", "INSERT INTO o VALUES (1, 'a', 'm'), (2, 'c', 'k'), (3, 'email', 'mail')",
          "INSERT INTO n VALUES (1, 'k'), (2, 'mail')", "INSERT INTO log VALUES ('a', 'w'), ('c', 'v')", "INSERT INTO seen VALUES ('s')"]

  # Runs one statement: its rows as text, or the message it failed with.
  alias Run = String -> Array(String) | Failure
  record Failure, message : String

  # What an engine did with a case: why the rename failed, the statements stored
  # after the rename and after the way back, and the rows read at each point.
  record Answer, error : String?, list_of_renamed_texts : Array(String), list_of_returned_texts : Array(String),
    list_of_readings : Array(Array(String)) do
    # The same answer with the rows of each table sorted: without ORDER BY each
    # engine reads the index it chose.
    def in_any_order : Answer
      copy_with(list_of_readings: list_of_readings.map { |rows| rows.map { |table| table.split('\n').sort.join('\n') } })
    end
  end

  record Case, place : Place, owner : Owner, qualifier : Qualifier, quotes : String, new_name : String do
    # `mail` can be written plain, `order` only in quotes.
    def quoted_new_name : String
      new_name == "order" ? %("order") : new_name
    end

    def list_of_statements : Array(String)
      place.list_of_statements.map { |text| written(text, spelled(quotes, owner.text_like_the_new_name? ? new_name : "email"), "email") }
    end

    def renamed_table : String
      place.defines_table && owner.renamed? ? "p" : "t"
    end

    # The statements stored after the rename. A name that means the column gets
    # the new one, in double quotes when it had quotes or needs them, and a
    # double-quoted text turns into a single-quoted one.
    def list_of_renamed_texts : Array(String)
      name = case owner
             in .renamed?                then quotes.empty? ? quoted_new_name : %("#{new_name}")
             in .other?                  then spelled(quotes, "email")
             in .text_like_the_new_name? then "'#{new_name}'"
             in .text_like_the_old_name? then "'email'"
             end
      texts(name, quoted_new_name)
    end

    # The statements stored once the column has its first name again: the first
    # text, except that what was quoted on the way is in double quotes.
    def list_of_returned_texts : Array(String)
      plain = quoted_new_name == new_name
      name = case owner
             in .renamed?                then quotes.empty? && plain ? "email" : %("email")
             in .other?                  then spelled(quotes, "email")
             in .text_like_the_new_name? then "'#{new_name}'"
             in .text_like_the_old_name? then "'email'"
             end
      texts(name, plain ? "email" : %("email"))
    end

    private def texts(name : String, own : String) : Array(String)
      other = place.defines_table && !owner.renamed? ? "email" : own
      BASE.map(&.sub("{t}", renamed_table == "t" ? own : "email")) + place.list_of_statements.map { |text| written(text, name, other) }
    end

    private def spelled(quotes : String, name : String) : String
      quotes.empty? ? name : "#{quotes[0]}#{name}#{quotes[1]}"
    end

    private def written(text : String, name : String, own : String) : String
      table = case
              when place.defines_table           then "p"
              when owner.other?                  then "o"
              when owner.text_like_the_old_name? then "n"
              else                                    "t"
              end
      prefix = case qualifier
               in .bare?     then ""
               in .table?    then "#{table}."
               in .alias?    then "a."
               in .new?      then "NEW."
               in .old?      then "OLD."
               in .excluded? then "excluded."
               end
      text.gsub("{c}", prefix + name).gsub("{own}", own).gsub("{table}", table).gsub("{from}", qualifier.alias? ? "#{table} AS a" : table)
    end

    # Stores the statements, renames the column and renames it back, and reads
    # every table and the view after the same writes at each of the three points.
    def answer(&run : Run) : Answer
      (BASE.map(&.sub("{t}", "email")) + ROWS + list_of_statements).each { |sql| expect_rows(run, sql) }
      first = reading(run, "email")
      stored = texts(run)
      if (failed = run.call("ALTER TABLE #{renamed_table} RENAME COLUMN email TO #{quoted_new_name}")).is_a?(Failure)
        return Answer.new(failed.message, stored == texts(run) ? [] of String : ["the catalog changed"], [] of String, [first, reading(run, "email")])
      end
      renamed = texts(run)
      second = reading(run, quoted_new_name)
      if (failed = run.call("ALTER TABLE #{renamed_table} RENAME COLUMN #{quoted_new_name} TO email")).is_a?(Failure)
        return Answer.new("on the way back: #{failed.message}", renamed, [] of String, [first, second])
      end
      Answer.new(nil, renamed, texts(run), [first, second, reading(run, "email")])
    end

    private def texts(run : Run) : Array(String)
      expect_rows(run, "SELECT sql FROM sqlite_schema WHERE sql IS NOT NULL ORDER BY rowid").map(&.[2..-3].gsub("\\\"", '"'))
    end

    # *name* is what the renamed column is called now.
    private def reading(run : Run, name : String) : Array(String)
      list_of_statements = ["SAVEPOINT reading", "INSERT INTO log VALUES ('b', 'q')",
                            "UPDATE OR IGNORE t SET #{renamed_table == "t" ? name : "email"} = 'u' WHERE id = 2", "UPDATE OR IGNORE o SET email = 'u' WHERE id = 2",
                            "INSERT OR IGNORE INTO t VALUES (4, 'A', 'z')", "INSERT OR IGNORE INTO o VALUES (4, 'A', 'z')"]
      list_of_tables = %w[t o n log seen]
      if place.list_of_statements.any?(&.starts_with?("CREATE TABLE p"))
        list_of_statements.concat(["INSERT OR IGNORE INTO p VALUES (1, 'a', 'k')", "INSERT OR IGNORE INTO p VALUES (2, 'A', 'l')", "INSERT OR IGNORE INTO p VALUES (3, 'bad', 'm')",
                                   "UPDATE OR IGNORE p SET #{renamed_table == "p" ? name : "email"} = 'w' WHERE id = 1"])
        list_of_tables << "p"
      end
      list_of_tables << "x" if place.list_of_statements.any?(&.starts_with?("CREATE VIEW x"))
      list_of_statements.each { |sql| expect_rows(run, sql) }
      rows = list_of_tables.map { |table| "#{table}:\n#{expect_rows(run, "SELECT * FROM #{table}").join('\n')}" }
      expect_rows(run, "ROLLBACK TO reading")
      expect_rows(run, "RELEASE reading")
      rows
    end

    # A statement of the walk itself that fails is a fault of the case or of
    # the rename before it, and ends the case with its text.
    private def expect_rows(run : Run, sql : String) : Array(String)
      answer = run.call(sql)
      raise "#{sql}: #{answer.message}" if answer.is_a?(Failure)
      answer
    end
  end

  # Every combination of the facts that SQL allows: a text is written bare and
  # in double quotes.
  def self.each_case(& : Case ->) : Nil
    PLACES.each do |place|
      ["mail", "order"].each do |new_name|
        {Owner::Renamed, Owner::Other}.each do |owner|
          place.list_of_qualifiers.each do |qualifier|
            place.list_of_quotes.each { |quotes| yield Case.new(place, owner, qualifier, quotes, new_name) }
          end
        end
        next unless place.holds_text
        yield Case.new(place, Owner::TextLikeTheNewName, Qualifier::Bare, %(""), new_name)
        yield Case.new(place, Owner::TextLikeTheOldName, Qualifier::Bare, %(""), new_name) unless place.defines_table
      end
    end
  end

  # Yields statements to a new database of Grant's engine, held in memory.
  def self.in_grant(& : Run -> T) : T forall T
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    begin
      yield Run.new { |sql| grant_rows(session, sql) }
    ensure
      session.database.close
    end
  end

  private def self.grant_rows(session : Grant::SQLiteEngine::Query::Session, sql : String) : Array(String) | Failure
    rows = [] of String
    query = session.prepare(sql)
    while query.step
      rows << query.row.inspect
    end
    rows
  rescue error : Grant::SQLiteEngine::Error
    Failure.new(error.message || "")
  end

  # Yields statements to a new database of the C library, held in memory.
  def self.in_c(& : Run -> T) : T forall T
    connection = SQLiteQueryOracle::Connection.new(":memory:")
    begin
      yield Run.new { |sql|
        answer = connection.query(sql)
        (message = answer.error) ? Failure.new(message) : answer.list_of_rows.map(&.inspect)
      }
    ensure
      connection.close
    end
  end
end
