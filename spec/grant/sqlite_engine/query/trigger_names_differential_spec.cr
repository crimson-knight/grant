require "spec"
require "../../../support/sqlite_engine/two_file_scenarios"

# Which file a table name without a schema means, where a main and an attached
# file both have a table t (#506). Each scenario runs on C SQLite 3.51.0 and on
# Grant's engine, each on files of its own.
private def matches_c(description : String, list_of_lines : Array(String)) : Nil
  TwoFileScenarios.matches_c(description, list_of_lines)
end

private JOURNAL_MODES = {
  "WAL"              => ["main: PRAGMA journal_mode = WAL", "aux: PRAGMA journal_mode = WAL"],
  "rollback journal" => [] of String,
}
# main.t has one row and aux.t three, so a count tells which one was read.
private SETUP = [
  "CREATE TABLE main.t(a INTEGER PRIMARY KEY, c)", "INSERT INTO main.t VALUES (1, 'main')",
  "CREATE TABLE aux.t(a INTEGER PRIMARY KEY, c)", "INSERT INTO aux.t VALUES (1, 'aux'), (2, 'aux'), (3, NULL)",
]

describe "SQLite engine: the file of the table in x IN (SELECT column FROM file.table)" do
  JOURNAL_MODES.each do |mode, set_mode|
    {"main" => "aux", "aux" => "main"}.each do |read, free|
      sql = "SELECT 'x' IN (SELECT c FROM #{read}.t)"
      matches_c "#{mode}: a read of #{read}.t leaves #{free} to another connection", SETUP + set_mode + ["BEGIN", sql, "#{free}: UPDATE t SET c = 9 WHERE a = 1", "UPDATE #{free}.t SET c = 8 WHERE a = 1", "COMMIT", "SELECT * FROM #{free}.t"]
      matches_c "#{mode}: a read of #{read}.t while #{free} is locked", SETUP + set_mode + ["hold #{free}: BEGIN EXCLUSIVE", sql, "free", sql]
      matches_c "#{mode}: a read of #{read}.t while #{read} is locked", SETUP + set_mode + ["hold #{read}: BEGIN EXCLUSIVE", sql, "free", sql]
    end
  end
  # C takes whether the set holds a NULL from the first entry of the index.
  ["main", "aux"].each do |indexed|
    ["main", "aux"].each do |read|
      matches_c "a descending index in #{indexed}, a read of #{read}.t", SETUP + ["INSERT INTO main.t VALUES (2, NULL)", "CREATE INDEX #{indexed}.i ON t(c DESC)", "SELECT 'x' IN (SELECT c FROM #{read}.t)"]
    end
  end
end

# FILE.src and its child FILE.kid fire the trigger, which writes FILE.seen and
# FILE.mark. aux.t alone has a column d.
private def tables(file : String) : Array(String)
  ["main: CREATE TABLE t(a INTEGER PRIMARY KEY, c)", "main: INSERT INTO t VALUES (1, 'main')",
   "aux: CREATE TABLE t(a INTEGER PRIMARY KEY, c, d)", "aux: INSERT INTO t VALUES (1, 'x', 4), (2, 'y', 5), (3, NULL, 6)",
   "#{file}: CREATE TABLE src(a INTEGER PRIMARY KEY, c)", "#{file}: INSERT INTO src VALUES (0, 0)",
   "#{file}: CREATE TABLE kid(x REFERENCES src(a) ON DELETE CASCADE ON UPDATE CASCADE)", "#{file}: INSERT INTO kid VALUES (0)",
   "#{file}: CREATE TABLE seen(n)", "#{file}: CREATE TABLE mark(n PRIMARY KEY, d)", "#{file}: INSERT INTO mark VALUES (1, 1), (2, 2), (3, 3)"]
end

# How a trigger fires: at once, or late, from inside another statement. The
# event, its table, and the statements, with FILE for the file.
private FIRINGS = {
  "an INSERT"                    => {"INSERT", "src", ["INSERT INTO FILE.src VALUES (1, 5)"]},
  "an upsert's UPDATE"           => {"UPDATE", "src", ["INSERT INTO FILE.src VALUES (0, 5) ON CONFLICT(a) DO UPDATE SET c = 6"]},
  "the DELETE of a REPLACE"      => {"DELETE", "src", ["PRAGMA recursive_triggers = ON", "INSERT OR REPLACE INTO FILE.src VALUES (0, 7)"]},
  "ON DELETE CASCADE"            => {"DELETE", "kid", ["PRAGMA foreign_keys = ON", "DELETE FROM FILE.src WHERE a = 0"]},
  "ON UPDATE CASCADE"            => {"UPDATE", "kid", ["PRAGMA foreign_keys = ON", "UPDATE FILE.src SET a = 9 WHERE a = 0"]},
  "the DROP TABLE of the parent" => {"DELETE", "kid", ["PRAGMA foreign_keys = ON", "DROP TABLE FILE.src"]},
}
private BODIES = {
  "a FROM"                          => "INSERT INTO seen SELECT count(*) FROM t;",
  "a join and a subquery"           => "INSERT INTO seen SELECT count(*) FROM t AS x, t AS y WHERE x.a IN (SELECT a FROM t);",
  "x IN (SELECT column FROM t)"     => "INSERT INTO seen SELECT 'z' IN (SELECT c FROM t);",
  "a WITH table of the same name"   => "INSERT INTO seen WITH t AS (SELECT 77 AS a) SELECT a FROM t;",
  "an UPDATE with a subquery"       => "UPDATE mark SET d = 9 WHERE n = (SELECT max(a) FROM t);",
  "a DELETE with a subquery"        => "DELETE FROM mark WHERE n = (SELECT max(a) FROM t);",
  "a DELETE with IN"                => "DELETE FROM mark WHERE n IN (SELECT a FROM t);",
  "an UPDATE FROM"                  => "UPDATE mark SET d = t.a + 10 FROM t WHERE t.a = mark.n;",
  "an aggregate of the row written" => "UPDATE mark SET d = (SELECT count(mark.n) FROM (SELECT count(mark.d) AS k, c FROM t) GROUP BY c LIMIT 1);",
  "an aggregate of either table"    => "UPDATE mark SET d = (SELECT count(mark.n) FROM (SELECT sum(d) AS k, c FROM t) GROUP BY c LIMIT 1);",
  "two steps and sqlite_schema"     => "INSERT INTO seen SELECT count(*) FROM t; INSERT INTO seen SELECT count(*) FROM sqlite_schema;",
}

# The lines that make the trigger, in FILE itself or in TEMP on a table of FILE.
private def trigger(file : String, temporary : Bool, event : String, table : String, body : String) : String
  temporary ? "CREATE TEMP TRIGGER fires AFTER #{event} ON #{file}.#{table} BEGIN #{body} END" : "CREATE TRIGGER #{file}.fires AFTER #{event} ON #{table} BEGIN #{body} END"
end

private TEMP_TABLE = ["CREATE TEMP TABLE t(a INTEGER PRIMARY KEY, c)", "INSERT INTO temp.t VALUES (1, 'temp'), (2, 'temp')"]

describe "SQLite engine: the file of a table name without a schema in a trigger" do
  [{"main", false}, {"aux", false}, {"main", true}, {"aux", true}].each do |file, temporary|
    place = temporary ? "a TEMP trigger on #{file}" : "a trigger in #{file}"
    FIRINGS.each do |firing, (event, table, list_of_lines)|
      fire = list_of_lines.map(&.gsub("FILE", file))
      rows = ["SELECT * FROM #{file}.seen", "SELECT * FROM #{file}.mark"]
      BODIES.each do |reads, body|
        create = trigger(file, temporary, event, table, body)
        JOURNAL_MODES.each do |mode, set_mode|
          matches_c "#{mode}: #{place} fired by #{firing}, #{reads}", tables(file) + set_mode + [create] + fire + rows
        end
        matches_c "#{place} fired by #{firing}, #{reads}, with a TEMP table t", tables(file) + TEMP_TABLE + [create] + fire + rows
      end

      create = trigger(file, temporary, event, table, BODIES["a FROM"])
      other = file == "main" ? "aux" : "main"
      JOURNAL_MODES.each do |mode, set_mode|
        matches_c "#{mode}: #{place} fired by #{firing} in a transaction", tables(file) + set_mode + [create, "INSERT INTO #{file}.seen VALUES (50)"] + fire[0...-1] + ["BEGIN", "INSERT INTO #{file}.seen VALUES (60)", fire.last, "COMMIT"] + rows
        next if temporary
        matches_c "#{mode}: #{place} fired by #{firing} while #{other} is locked", tables(file) + set_mode + [create, "hold #{other}: BEGIN EXCLUSIVE"] + fire + ["free"] + rows
      end
      matches_c "#{place} fired by #{firing}, a WHEN that reads t", tables(file) + [create.sub(" BEGIN ", " WHEN (SELECT count(*) FROM t) = 3 BEGIN ")] + fire + rows
    end
  end

  # C refuses the statement: "no such table: aux.only". 0.32.2 ran it, and it
  # still runs where the trigger fires at once, or where the transaction has
  # already written main. Fired late with main not locked, the statement fails
  # with C's message and changes nothing.
  FIRINGS.each do |firing, (event, table, list_of_lines)|
    [false, true].each do |main_written|
      runs = main_written || firing == "an INSERT"
      it "#{runs ? "reads" : "refuses"} a table that only main has in a trigger of the attached file fired by #{firing}#{", main written before" if main_written}" do
        directory = File.tempname("trigger_names")
        begin
          fire = list_of_lines.map(&.gsub("FILE", "aux"))
          rows = ["SELECT * FROM aux.src", "SELECT * FROM aux.kid", "SELECT * FROM aux.mark"]
          lines = tables("aux") + ["CREATE TABLE main.only(a)", "INSERT INTO main.only VALUES (1), (2), (3), (4)", trigger("aux", false, event, table, "INSERT INTO seen SELECT count(*) FROM only;")] + fire[0...-1] + rows
          lines += ["BEGIN", "INSERT INTO main.only VALUES (5)"] if main_written
          lines << fire.last
          lines << "COMMIT" if main_written
          lines += rows + ["SELECT * FROM aux.seen", "aux: SELECT * FROM seen"]
          answers = TwoFileScenarios.outcome(TwoFileScenarios::Engine::GrantEngine.new, directory, lines).first(lines.size).map(&.partition(" -> ").last)
          answers.last(2).should eq(runs ? [%(101  ["#{main_written ? 5 : 4}"])] * 2 : ["101  []"] * 2)
          before = lines.index!(rows.first)
          answers[lines.size - 5, 3].should eq(answers[before, 3]) unless runs
          answers[lines.rindex!(fire.last)].should eq(runs ? "101  []" : "1 no such table: aux.only []")
        ensure
          FileUtils.rm_rf(directory)
        end
      end
    end
  end
end

# WRITTEN and READ are the schemas of two tables t. The parser replaces
# `x IN ()` by a constant and drops x, so the file of READ is not used.
private EMPTY_LISTS = {
  "DELETE"               => ["DELETE FROM WRITTEN.t WHERE (SELECT a FROM READ.t) IN ()"],
  "DELETE, NOT IN"       => ["DELETE FROM WRITTEN.t WHERE a = 1 AND (SELECT a FROM READ.t) NOT IN ()"],
  "DELETE by its key"    => ["DELETE FROM WRITTEN.t WHERE a = ((SELECT a FROM READ.t) IN ())"],
  "DELETE, an IN inside" => ["DELETE FROM WRITTEN.t WHERE (1 IN READ.t) IN ()", "DELETE FROM WRITTEN.t WHERE (1 IN (SELECT a FROM READ.t)) IN ()"],
  "UPDATE, SET"          => ["UPDATE WRITTEN.t SET c = ((SELECT a FROM READ.t) IN ()) WHERE a = 1"],
  "UPDATE, WHERE"        => ["UPDATE WRITTEN.t SET c = abs(1) WHERE a = ((SELECT a FROM READ.t) IN ())"],
  "INSERT, VALUES"       => ["INSERT INTO WRITTEN.t(a, c) VALUES (9, (SELECT a FROM READ.t) IN ())"],
  "INSERT, foreign keys" => ["PRAGMA foreign_keys = ON", "INSERT INTO WRITTEN.t(a, c) VALUES (9, (SELECT a FROM READ.t) IN ())"],
  "INSERT, RETURNING"    => ["INSERT INTO WRITTEN.t(a, c) VALUES (9, 'x') RETURNING (SELECT a FROM READ.t) NOT IN ()"],
  "INSERT, an upsert"    => ["INSERT INTO WRITTEN.t(a, c) VALUES (1, 'x') ON CONFLICT(a) DO UPDATE SET c = (SELECT a FROM READ.t) IN () WHERE (SELECT a FROM READ.t) NOT IN ()"],
  "INSERT, a CHECK"      => ["CREATE TABLE WRITTEN.k(a CHECK ((SELECT a FROM READ.t) NOT IN ()))", "INSERT INTO WRITTEN.k VALUES (1)", "SELECT * FROM WRITTEN.k"],
  "INSTEAD OF"           => ["CREATE VIEW main.v AS SELECT a FROM main.t", "CREATE TRIGGER main.v_d INSTEAD OF DELETE ON v BEGIN DELETE FROM t WHERE a = OLD.a; END", "DELETE FROM v WHERE (SELECT a FROM READ.t) IN ()"],
  "just past, IN (NULL)" => ["DELETE FROM WRITTEN.t WHERE (SELECT a FROM READ.t) IN (NULL)"],
  "just past, IN (1)"    => ["DELETE FROM WRITTEN.t WHERE (SELECT a FROM READ.t) IN (1)"],
}

describe "SQLite engine: x IN () in a write, where x reads another file" do
  [{"aux", "main"}, {"main", "aux"}, {"temp", "main"}, {"temp", "aux"}, {"aux", "temp"}].each do |written, read|
    EMPTY_LISTS.each do |name, list_of_lines|
      write = list_of_lines.map(&.gsub("WRITTEN", written).gsub("READ", read))
      rows = "SELECT * FROM #{written}.t"
      temp = written == "temp" || read == "temp" ? TEMP_TABLE : [] of String
      JOURNAL_MODES.each do |mode, set_mode|
        matches_c "#{mode}: #{name}, #{written} written, #{read} named", SETUP + temp + set_mode + write + [rows]
        next if read == "temp" || write.size > 2
        matches_c "#{mode}: #{name}, #{written} written, #{read} locked", SETUP + temp + set_mode + ["hold #{read}: BEGIN EXCLUSIVE"] + write + ["free", rows]
      end
    end
  end
end

# A view of main reads main.far, or a table only the attached file has, and has
# the name of a table in FILE: aux.t or temp.t. log is the table written.
private VIEWS_OF_A_NAME = {
  "a view over main"              => "CREATE VIEW main.t AS SELECT a, c, d FROM far",
  "a view over the attached file" => "CREATE VIEW main.t AS SELECT a, c, d FROM near",
}
private READS_BESIDE_A_VIEW = {
  "IN (SELECT)"        => "DELETE FROM main.log WHERE n IN (SELECT a FROM FILE.t)",
  "IN file.table"      => "DELETE FROM main.log WHERE n IN FILE.single",
  "EXISTS"             => "DELETE FROM main.log WHERE EXISTS (SELECT 1 FROM FILE.t WHERE a = n)",
  "a scalar subquery"  => "UPDATE main.log SET d = (SELECT max(a) FROM FILE.t) WHERE n = 1",
  "a key's subquery"   => "DELETE FROM main.log WHERE n = (SELECT max(a) FROM FILE.t)",
  "UPDATE FROM"        => "UPDATE main.log SET d = x.a + 10 FROM FILE.t AS x WHERE x.a = n",
  "INSERT SELECT"      => "INSERT INTO main.log SELECT a + 10, a FROM FILE.t",
  "a folded aggregate" => "UPDATE main.log SET d = (SELECT count(log.n) FROM (SELECT sum(d) AS k, c FROM FILE.t) GROUP BY c LIMIT 1)",
  "a folded subquery"  => "UPDATE main.log SET d = (SELECT count(log.n) FROM (SELECT count(log.d) AS k, c FROM FILE.t) GROUP BY c LIMIT 1)",
  "a plain SELECT"     => "SELECT count(*), max(a) FROM FILE.t",
}

describe "SQLite engine: a table of another file with the name of a view of main" do
  setup = ["CREATE TABLE main.far(a INTEGER PRIMARY KEY, c, d)", "INSERT INTO main.far VALUES (5, 'far', 1)",
           "CREATE TABLE aux.near(a INTEGER PRIMARY KEY, c, d)", "INSERT INTO aux.near VALUES (6, 'near', 1)",
           "CREATE TABLE aux.t(a INTEGER PRIMARY KEY, c)", "INSERT INTO aux.t VALUES (1, 'x'), (2, 'y')",
           "CREATE TEMP TABLE t(a INTEGER PRIMARY KEY, c)", "INSERT INTO temp.t VALUES (2, 'z')",
           "CREATE TABLE aux.single(a)", "INSERT INTO aux.single VALUES (2)", "CREATE TEMP TABLE single(a)", "INSERT INTO temp.single VALUES (1)",
           "CREATE VIEW main.single AS SELECT a FROM near", "CREATE TABLE main.log(n PRIMARY KEY, d)", "INSERT INTO main.log VALUES (1, 1), (2, 2), (6, 6)"]
  VIEWS_OF_A_NAME.each do |view_name, view|
    READS_BESIDE_A_VIEW.each do |name, sql|
      {"aux", "temp", "main"}.each do |file|
        read = sql.gsub("FILE", file)
        # main.single is a view over aux.near as well.
        reads_aux_through_main = file == "main" && (name == "IN file.table" || view.ends_with?("near"))
        JOURNAL_MODES.each do |mode, set_mode|
          # #356: C keeps a view in the file that it names and finds only the
          # tables of that file. Grant keeps every view in main.
          if reads_aux_through_main
            answer = name == "a folded aggregate" ? "1 misuse of aggregate: count()" : "101 "
            TwoFileScenarios.refused_only_by_c "#356, #{mode}: #{view_name} read by #{name}", setup + [view] + set_mode, read, "no such table: main.near", answer
            next
          end
          matches_c "#{mode}: #{view_name}, #{file} read by #{name}", setup + [view] + set_mode + [read, "SELECT * FROM main.log"]
          matches_c "#{mode}: #{view_name}, #{file} read by #{name} while aux is locked", setup + [view] + set_mode + ["hold aux: BEGIN EXCLUSIVE", read, "free", "SELECT * FROM main.log"] if file == "temp"
        end
      end
    end
  end

  # The names of the trigger mean its own file, so the view is not read.
  FIRINGS.each do |firing, (event, table, list_of_lines)|
    BODIES.each do |reads, body|
      JOURNAL_MODES.each do |mode, set_mode|
        lines = tables("aux") + ["DROP TABLE main.t", "CREATE TABLE main.far(a, c, d)", "CREATE VIEW main.t AS SELECT a, c, d FROM far", trigger("aux", false, event, table, body)]
        matches_c "#{mode}: a trigger in aux fired by #{firing}, #{reads}, beside a view of main", lines + set_mode + list_of_lines.map(&.gsub("FILE", "aux")) + ["SELECT * FROM aux.seen", "SELECT * FROM aux.mark"]
      end
    end
  end
end
