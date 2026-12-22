require "spec"
require "file_utils"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/query_oracle"
require "../../../support/sqlite_engine/trigger_differential"

# Where a JSON value keeps its JSON mark (json.c's JSON_SUBTYPE) on its way
# to a function that reads it, and where it loses it and becomes ordinary
# text, on Grant's engine against C SQLite 3.51.0 (#447).
module JsonSubtypeFixture
  TABLES = [
    "CREATE TABLE posts(id INTEGER PRIMARY KEY, title TEXT, doc TEXT)",
    "CREATE TABLE tags(post_id INT, name TEXT, j TEXT)",
    "CREATE INDEX tags_on_post ON tags(post_id)",
    "CREATE TABLE pairs(a INT, b TEXT, c INT, UNIQUE(a, c))",
    "INSERT INTO pairs VALUES (1, '[1]', 1), (1, '[2]', 2)",
    "INSERT INTO posts VALUES (1, 'one', '{\"a\":[1,2]}'), (2, 'two', '{}'), (3, 'three', '{\"a\":null}')",
    "INSERT INTO tags VALUES (1, 'a', '[1]'), (1, 'b', '[2]'), (2, 'c', '{\"k\":[3]}'), (3, NULL, NULL)",
  ]

  # Each is read in a query over posts.
  FORMS = [
    # The value itself, and ordinary text for comparison.
    "json('[1]')", "'[1]'", "doc", "json(doc)", "doc -> '$.a'", "doc ->> '$.a'", "json_quote('x')", "json(NULL)",
    # Scalar subqueries, the forms of the issue.
    "(SELECT json_group_array(name) FROM tags WHERE post_id = posts.id)",
    "(SELECT json_group_object(name, json(j)) FROM tags WHERE post_id = posts.id AND name NOT NULL)",
    "(SELECT json_object('n', count(*)) FROM tags)", "(SELECT json('[3]'))", "(VALUES(json('[1]')))", "(SELECT doc -> '$.a')",
    "(SELECT (SELECT (SELECT json('[1]'))))", "(SELECT json_group_array((SELECT json(j))) FROM tags)",
    "(SELECT '[1]')", "(SELECT j FROM tags)", "(SELECT json(j) FROM tags WHERE post_id = posts.id)",
    "(SELECT json('[1]') WHERE posts.id > 5)", "(SELECT json(j) FROM tags WHERE name IS NULL)",
    "(SELECT json(j) || '' FROM tags)", "(SELECT jsonb(j) FROM tags)", "(SELECT jsonb_group_array(name) FROM tags)",
    "(SELECT jsonb_group_array(name) FROM tags WHERE 0)",
    # LIMIT and DISTINCT hand the value over in a register.
    "(SELECT json(j) FROM tags LIMIT 1 OFFSET 1)", "(SELECT DISTINCT json(j) FROM tags)", "(SELECT json(j) FROM tags LIMIT 0)",
    # A sorter stores records, which hold no mark; an order an index or the
    # rowid gives needs no sorter.
    "(SELECT json(j) FROM tags ORDER BY name DESC)", "(SELECT json(j) FROM tags ORDER BY 1 DESC)",
    "(SELECT json(j) FROM tags ORDER BY name LIMIT 1 OFFSET 1)", "(SELECT DISTINCT json(j) FROM tags ORDER BY name DESC)",
    "(SELECT json(doc) FROM posts AS p ORDER BY id)", "(SELECT json(doc) FROM posts AS p ORDER BY id DESC)",
    "(SELECT json(j) FROM tags ORDER BY post_id)", "(SELECT json_group_array(name) FROM tags ORDER BY 1)",
    "(SELECT json('[1]') ORDER BY 1)", "(SELECT json('[1]') FROM tags ORDER BY 1)", "(SELECT DISTINCT json('[1]') ORDER BY 1)",
    # Reading backward needs no sorter either: the latest row of a table.
    "(SELECT json(j) FROM tags WHERE post_id = posts.id ORDER BY rowid DESC LIMIT 1)", "(SELECT json(j) FROM tags ORDER BY post_id DESC)",
    "(SELECT json(j) FROM tags ORDER BY post_id DESC, name)", "(SELECT json(j) FROM tags ORDER BY post_id DESC, rowid DESC)",
    "(SELECT json(j) FROM tags ORDER BY post_id DESC, rowid)", "(SELECT json(j) FROM tags WHERE post_id = 1 ORDER BY post_id)",
    "(SELECT json(j) FROM tags WHERE name >= 'b' ORDER BY rowid DESC)", "(SELECT json(j) FROM tags JOIN posts AS p ON p.id = post_id ORDER BY p.id DESC)",
    "(SELECT json(doc) FROM posts AS p ORDER BY id DESC NULLS LAST)", "(SELECT json(doc) FROM posts AS p ORDER BY id DESC NULLS FIRST)",
    "(SELECT json(j) FROM tags ORDER BY post_id NULLS LAST)", "(SELECT json(j) FROM tags ORDER BY post_id DESC NULLS FIRST)",
    "(SELECT json(j) FROM tags ORDER BY post_id NULLS LAST, rowid)", "(SELECT json(j) FROM tags WHERE post_id = 1 ORDER BY post_id NULLS LAST)",
    # An equality on a unique key leaves one row, which needs no sorter.
    "(SELECT json(doc) FROM posts AS p WHERE id = 1 ORDER BY 1)", "(SELECT json(doc) FROM posts AS p WHERE id IN (1) ORDER BY title)",
    "(SELECT json(doc) FROM posts AS p WHERE id IN (1, 2) ORDER BY title)", "(SELECT DISTINCT json(doc) FROM posts AS p WHERE id = 1 ORDER BY 1)",
    "(SELECT DISTINCT json(doc) FROM posts AS p WHERE id = 1 ORDER BY title)", "(SELECT DISTINCT json(j) FROM tags ORDER BY 1)",
    "(SELECT DISTINCT json(doc) FROM posts AS p WHERE id = 1 ORDER BY 1 DESC)", "(SELECT json(doc) FROM posts AS p WHERE id = 1 GROUP BY json(doc))",
    "(SELECT max(json(doc)) FROM posts AS p WHERE id = 1 GROUP BY title ORDER BY title)", "(SELECT json(b) FROM pairs WHERE a = 1 AND c = 1 ORDER BY b)",
    "(SELECT json(b) FROM pairs WHERE a = 1 ORDER BY b)", "(SELECT json(q.doc) FROM posts AS p JOIN posts AS q ON q.id = p.id WHERE p.id = 1 ORDER BY 1)",
    "(SELECT json(j) FROM posts AS p JOIN tags WHERE p.id = 1 ORDER BY name)", "(SELECT json(j) FROM posts AS p JOIN tags WHERE p.id = 1 ORDER BY p.title)",
    "(SELECT max(json(doc)) FROM posts AS p WHERE id = 1 ORDER BY 1)", "(SELECT DISTINCT max(json(j)) FROM tags ORDER BY 1)",
    "(SELECT json('[1]') GROUP BY 1)", "(SELECT json('[1]') GROUP BY 1 ORDER BY 1)", "(SELECT max(json('[1]')) ORDER BY 1)",
    "(SELECT max(json('[1]')) GROUP BY 1 + 1 ORDER BY 1 + 1)",
    # GROUP BY: a group's own key comes from the sorter.
    "(SELECT json_group_array(name) FROM tags GROUP BY post_id)", "(SELECT json(j) FROM tags GROUP BY post_id)",
    "(SELECT json(j) FROM tags WHERE j NOT NULL GROUP BY json(j))", "(SELECT json(j) FROM tags WHERE j NOT NULL GROUP BY 1)",
    "(SELECT json(j) AS z FROM tags WHERE j NOT NULL GROUP BY z)", "(SELECT coalesce(json(j), 1) FROM tags WHERE j NOT NULL GROUP BY json(j))",
    "(SELECT json(j) FROM tags WHERE j NOT NULL GROUP BY j)",
    "(SELECT json_group_array(name) FROM tags GROUP BY post_id ORDER BY count(*))",
    "(SELECT json_group_array(name) FROM tags GROUP BY post_id ORDER BY post_id DESC)",
    "(SELECT json_group_array(name) FROM tags GROUP BY post_id, name ORDER BY post_id, name DESC)",
    "(SELECT json_group_array(name) FROM tags GROUP BY post_id, name ORDER BY post_id)", "(SELECT max(json(j)) FROM tags GROUP BY name ORDER BY name)",
    # Compounds: only UNION ALL leaves the value in a register.
    "(SELECT json('[1]') UNION ALL SELECT json('[2]'))", "(SELECT '[1]' UNION ALL SELECT json('[2]'))",
    "(SELECT json('[1]') WHERE 0 UNION ALL SELECT json('[2]'))", "(SELECT json('[1]') UNION SELECT json('[2]'))",
    "(SELECT json('[1]') EXCEPT SELECT json('[2]'))", "(SELECT json('[1]') INTERSECT SELECT json('[1]'))",
    "(SELECT json(j) FROM tags UNION ALL SELECT json('[2]') ORDER BY 1 DESC)",
    "(SELECT json('[1]') UNION ALL SELECT json('[2]') ORDER BY 1 DESC)", "(SELECT json('[1]') UNION SELECT json('[2]') ORDER BY 1)",
    "(SELECT json('[1]') INTERSECT SELECT json('[1]') ORDER BY 1)", "(SELECT json('[1]') EXCEPT SELECT json(j) FROM tags ORDER BY 1)",
    "(SELECT json('[1]') UNION ALL SELECT json('[2]') ORDER BY 1 COLLATE nocase)", "(SELECT json('[1]') UNION SELECT json('[2]') ORDER BY 1 COLLATE nocase)",
    "(SELECT json('[1]') UNION SELECT json('[2]') UNION ALL SELECT json('[3]') LIMIT 1 OFFSET 2)",
    # VALUES of several rows: a co-routine's columns drop the mark, a UNION
    # ALL keeps it (sqlite3MultiValues).
    "(VALUES(json('[1]')), (json('[2]')))", "(VALUES('[1]'), (json('[2]')))", "(VALUES(json('[1]')), ((SELECT 1)))",
    "(VALUES(json('[1]')), (1), ((SELECT 1)))", "(VALUES(json('[1]')), ((SELECT 1)), (1))", "(VALUES((SELECT json('[1]'))), (1))",
    "(VALUES(+json('[1]')), (1))", "(VALUES(CAST(json('[1]') AS TEXT)), (1))", "(VALUES(json('[1]')), (random()))",
    "(VALUES(json('[1]')), (posts.id))", "(VALUES(json(doc)), (1))", "(WITH c AS (SELECT 1) SELECT x FROM (SELECT (VALUES(json('[1]')), (1)) AS x))",
    # A FROM subquery, a view-like CTE and a recursive CTE hand over columns.
    "(SELECT x FROM (SELECT json('[1]') AS x))", "(SELECT x FROM (SELECT json('[1]') AS x LIMIT 1))",
    "(WITH c(x) AS (SELECT json('[1]')) SELECT x FROM c)", "(WITH c(x) AS (SELECT '[1]') SELECT json(x) FROM c)",
    "(WITH RECURSIVE c(x, n) AS (SELECT json('[1]'), 1 UNION ALL SELECT json_array(x), n + 1 FROM c WHERE n < 3) SELECT x FROM c)",
    # nullif, min and max return one of their arguments.
    "nullif(json('[1]'), 8)", "nullif(json('[1]'), '[1]')", "nullif('[1]', json('[2]'))", "nullif(json('[1]'), NULL)",
    "max(json('[1]'), '[0]')", "max('[1]', json('[0]'))", "max('[1]', json('[1]'))", "max(json('[1]'), '[1]')",
    "min(json('[1]'), '[2]')", "min('[1]', json('[1]'))", "min(json('[1]'), '[1]')", "min(json('[1]'), NULL)",
    "max(json('[1]'), '[0]', 7, json('[2]'))", "min(json('A') COLLATE nocase, 'a')", "nullif((SELECT json('[1]')), 8)",
    "(SELECT max(json(j)) FROM tags)", "(SELECT min(json(j)) FROM tags)", "(SELECT max(json(j)) FROM tags WHERE 0)",
    "(SELECT max(json(j)) FILTER (WHERE post_id > 1) FROM tags)", "(SELECT max(DISTINCT json(j)) FROM tags)",
    "(SELECT max(j) FROM tags)", "(SELECT json(max(j)) FROM tags)", "(SELECT max((SELECT json(t.j))) FROM tags AS t)",
    "(SELECT max(CASE WHEN post_id = 2 THEN json(j) ELSE j END) FROM tags)",
    "(SELECT min(CASE WHEN post_id = 2 THEN json(j) ELSE j END) FROM tags)",
    "(SELECT max(json(j)) FROM tags GROUP BY post_id)", "(SELECT count(json(j)) FROM tags)", "(SELECT group_concat(json(j)) FROM tags)",
    # An aggregate over the outer row that a fold moves out of its FROM
    # subquery, and a subquery nothing folds.
    "(SELECT m FROM (SELECT max(json(posts.doc)) AS m))", "(SELECT m FROM (SELECT min(json(posts.doc)) AS m FROM tags))",
    "(SELECT m FROM (SELECT json_group_array(posts.title) AS m))", "(SELECT +m FROM (SELECT max(json(posts.doc)) AS m))",
    "(SELECT max(json(posts.doc)))", "(SELECT max(json(posts.doc)) FROM tags)", "(SELECT max(json(posts.doc), json(j)) FROM tags)",
    "(SELECT m FROM (SELECT max(json(j)) AS m FROM tags))", "(SELECT m FROM (SELECT max(json(j)) AS m FROM tags LIMIT 1))",
    "(WITH c(x) AS MATERIALIZED (SELECT json('[1]')) SELECT x FROM c)", "(WITH c(x) AS NOT MATERIALIZED (SELECT json('[1]')) SELECT x FROM c)",
    # EXISTS computes nothing its SELECT names, and what it guards keeps its mark.
    "EXISTS (SELECT json(j) FROM tags ORDER BY json(j))", "(SELECT json(j) FROM tags WHERE EXISTS (SELECT max(json(doc)) FROM posts))",
    "iif(EXISTS (SELECT json(j) FROM tags WHERE post_id = posts.id), (SELECT json('[1]')), '[2]')",
    "(SELECT json(j) FROM tags WHERE EXISTS (SELECT json_array((SELECT json(doc))) FROM posts AS p WHERE p.id = post_id) ORDER BY rowid DESC)",
    # Expressions around them.
    "coalesce((SELECT json_group_array(name) FROM tags WHERE post_id > 5), json('[]'))", "coalesce(NULL, (SELECT json('[1]')))",
    "ifnull((SELECT json(NULL)), json('[]'))", "iif(id = 1, (SELECT json('[1]')), '[2]')",
    "CASE id WHEN 1 THEN (SELECT json('[1]')) WHEN 2 THEN '[2]' ELSE nullif(json('[3]'), 1) END",
    "CASE json('[1]') WHEN '[1]' THEN '[5]' END", "+json('[1]')", "+(SELECT json('[1]'))", "json('[1]') COLLATE nocase",
    "likely((SELECT json('[1]')))", "CAST(json('[1]') AS TEXT)", "CAST((SELECT json('[1]')) AS VARCHAR(9))", "CAST(json('5') AS INTEGER)",
    "CAST(json('5') AS NUMERIC)", "CAST(json('5') AS REAL)", "CAST('[1]' AS TEXT)", "CAST(json(NULL) AS TEXT)",
    "trim(json('[1]'))", "replace(json('[1]'), 'x', 'y')", "lower(json('[1]'))", "json('[1]') || ''", "printf('%s', json('[1]'))",
    "-json('5')", "json('[1]') = '[1]'",
  ]

  # `%s` is a form.
  READERS = [
    "json_array(%s)", "json_array(1, %s, 'x')", "json_object('k', %s)", "json_quote(%s)", "json_set('{}', '$.x', %s)",
    "json_set(doc, '$.x', %s, '$.y', %s)", "json_insert('{}', '$.x', %s)", "json_replace('{\"x\":1}', '$.x', %s)",
    "json_patch('{}', json_object('x', %s))", "subtype(%s)", "hex(jsonb_array(%s))", "hex(jsonb_object('k', %s))",
    "hex(jsonb_set('{}', '$.x', %s))", "hex(jsonb_insert('{}', '$.x', %s))", "hex(jsonb_replace('{\"x\":1}', '$.x', %s))",
    "hex(jsonb_patch('{}', json_object('x', %s)))",
  ]

  AGGREGATE_READERS = ["json_group_array(%s)", "json_group_object(id, %s)", "hex(jsonb_group_array(%s))", "hex(jsonb_group_object(id, %s))",
                       "json_group_array(DISTINCT %s)", "json_array(max(%s))", "json_array(min(%s), count(*))"]

  def self.list_of_queries : Array(String)
    FORMS.flat_map do |form|
      READERS.map { |reader| "SELECT #{reader.gsub("%s", form)} FROM posts ORDER BY id" } +
        AGGREGATE_READERS.map { |reader| "SELECT #{reader.gsub("%s", form)} FROM posts" } +
        ["SELECT json_array(max(#{form})) FROM posts GROUP BY id % 2 ORDER BY id % 2"]
    end
  end

  # `min()` and `max()` over groups whose best value has the mark, then does
  # not, then has it again: the state one group leaves for the next.
  GROUPS = [
    "CREATE TABLE g(id INTEGER PRIMARY KEY, k INT, marked INT, j TEXT)",
    "INSERT INTO g(k, marked, j) VALUES (1, 1, '[1]'), (1, 0, '[0]'), (2, 0, '[1]'), (2, 1, '[0]'), (3, 1, NULL), (3, 0, NULL), " \
    "(4, 1, '[5]'), (4, 1, '[5]'), (5, 0, '[7]'), (5, 1, '[7]'), (6, 1, NULL), (6, 1, '[8]'), (6, 0, NULL)",
    "SELECT k, json_array(max(iif(marked, json(j), j)), min(iif(marked, json(j), j))) FROM g GROUP BY k ORDER BY k",
    "SELECT k, id, json_array(max(iif(marked, json(j), j))) FROM g GROUP BY k ORDER BY k",
    "SELECT k, json_array(min(DISTINCT iif(marked, json(j), j))) FROM g GROUP BY k ORDER BY k",
    "SELECT k, id, json_array(max(iif(marked, json(j), j)) FILTER (WHERE id % 2)) FROM g GROUP BY k ORDER BY k",
    "SELECT k, id, max(j), json_array(max(iif(marked, json(j), j))) FROM g GROUP BY k HAVING json_array(max(iif(marked, json(j), j))) <> '[null]' ORDER BY k",
    "CREATE INDEX g_on_k ON g(k)",
    "SELECT k, id, json_array(max(iif(marked, json(j), j)), min(iif(marked, json(j), j))) FROM g GROUP BY k",
    "SELECT json_array(max(iif(marked, json(j), j))) FROM g",
  ]

  NESTED = "(SELECT json_group_array(name) FROM tags WHERE post_id = posts.id)"

  # The nested value written by each kind of statement.
  def self.list_of_scenarios : Array(TriggerScenario)
    [
      scenario("UPDATE", [
        "UPDATE posts SET doc = json_set(doc, '$.tags', #{NESTED})",
        "UPDATE posts SET doc = jsonb_set(doc, '$.first', (SELECT max(json(j)) FROM tags WHERE post_id = posts.id)) WHERE id < 3",
        "UPDATE posts SET doc = json_object('best', nullif((SELECT json(j) FROM tags WHERE post_id = posts.id), '[1]')), title = json_array((SELECT json('[1]')))",
        "UPDATE posts SET doc = json_set(posts.doc, '$.from', (SELECT json(tags.j))) FROM tags WHERE tags.post_id = posts.id AND tags.name <> 'b'",
      ]),
      scenario("INSERT", [
        "INSERT INTO posts VALUES (4, 'four', json_object('tags', (SELECT json_group_array(name) FROM tags)))",
        "INSERT INTO posts VALUES (5, 'five', json_array((SELECT json('[1]')))), (6, 'six', json_array((VALUES(json('[2]')))))",
        "INSERT INTO posts SELECT id + 10, title, json_object('id', id, 'tags', #{NESTED}) FROM posts",
        "INSERT INTO posts(title, doc) SELECT 'agg', json_group_array((SELECT json(j) FROM tags WHERE post_id = posts.id)) FROM posts",
        "REPLACE INTO posts SELECT id, title, json_insert(doc, '$.max', (SELECT max(json(j)) FROM tags)) FROM posts WHERE id < 3",
        "CREATE TABLE copied AS SELECT id, json_array((SELECT json(doc))) AS doc FROM posts",
        "SELECT * FROM copied ORDER BY id",
      ]),
      # C moves these aggregates over the written row into the subquery that
      # holds the grouped FROM subquery (folded_aggregate_differential_spec.cr).
      scenario("aggregates over the written row", [
        "UPDATE posts SET doc = json_array((SELECT max(json(posts.doc)) FROM (SELECT post_id, name FROM tags) GROUP BY post_id))",
        "UPDATE posts SET doc = json_object('m', (SELECT min(json(posts.doc)) FROM (SELECT post_id, name FROM tags) GROUP BY post_id ORDER BY post_id DESC), " \
        "'a', (SELECT json_group_array(posts.title) FROM (SELECT post_id FROM tags) GROUP BY post_id))",
        "UPDATE posts SET doc = json_array((SELECT max(posts.doc) FROM (SELECT post_id FROM tags) GROUP BY post_id), EXISTS (SELECT max(json(posts.doc)) FROM (SELECT post_id FROM tags) GROUP BY post_id)) WHERE id = 2",
        "INSERT INTO posts VALUES (1, 'x', '[8]') ON CONFLICT(id) DO UPDATE SET doc = json_array((SELECT max(json(posts.doc)) FROM (SELECT post_id FROM tags) GROUP BY post_id))",
      ]),
      scenario("upsert", [
        "INSERT INTO posts VALUES (1, 'again', '[5]') ON CONFLICT(id) DO UPDATE SET doc = json_set(doc, '$.x', (SELECT json(excluded.doc)), '$.tags', #{NESTED})",
        "INSERT INTO posts VALUES (2, 'again', '[5]'), (3, 'again', '[6]') ON CONFLICT(id) DO UPDATE SET doc = json_array(nullif(json(excluded.doc), 1), excluded.doc) WHERE json_array((SELECT json(excluded.doc))) = '[[6]]'",
        "INSERT INTO posts VALUES (1, 'derived', '[8]') ON CONFLICT(id) DO UPDATE SET doc = json_array((SELECT max(json(excluded.doc))), (SELECT m FROM (SELECT json(posts.doc) AS m)), EXISTS (SELECT json(excluded.doc)))",
        # C refuses this aggregate over the written row inside FROM. It stands
        # in an UPDATE here: the engine refuses an upsert's only at the first
        # conflict, so changes() differs after it (#452).
        "UPDATE posts SET doc = json_array((SELECT m FROM (SELECT max(json(posts.doc)) AS m))) WHERE id = 1",
        "INSERT INTO posts SELECT id, 'sel', '[7]' FROM posts WHERE 1 ON CONFLICT(id) DO UPDATE SET doc = json_array(max(json(excluded.doc), '[0]'))",
      ]),
      scenario("RETURNING", [
        "INSERT INTO posts VALUES (4, 'four', '[4]') RETURNING json_array((SELECT json(doc))), json_object('t', (SELECT json_group_array(name) FROM tags))",
        "UPDATE posts SET title = title || '!' RETURNING json_object('id', id, 'tags', #{NESTED}), json_array(nullif(json(doc), 1), doc)",
        "DELETE FROM posts WHERE id = 1 RETURNING json_array(max(json(doc), '[0]'), min(doc, '~'))",
      ]),
      scenario("triggers", [
        "CREATE TABLE log(seq INTEGER PRIMARY KEY, w TEXT, x TEXT)",
        "CREATE TRIGGER posts_bi BEFORE INSERT ON posts BEGIN INSERT INTO log(w, x) VALUES ('bi', json_array((SELECT json(new.doc)))); END",
        "CREATE TRIGGER posts_ai AFTER INSERT ON posts WHEN json_array((SELECT json(new.doc))) = '[[4]]' BEGIN " \
        "UPDATE posts SET doc = json_object('was', (SELECT json(new.doc)), 'tags', (SELECT json_group_array(name) FROM tags)) WHERE id = new.id; END",
        "CREATE TRIGGER posts_au AFTER UPDATE ON posts BEGIN INSERT INTO log(w, x) VALUES ('au', json_array(nullif(json(old.doc), 1), max(json(new.doc), ''))); END",
        "INSERT INTO posts VALUES (4, 'four', '[4]'), (5, 'five', '[5]')",
        "UPDATE posts SET title = 'x' WHERE id < 3",
        "SELECT * FROM log ORDER BY seq",
      ]),
      scenario("generated columns, DEFAULT and CHECK", [
        "CREATE TABLE made(id INTEGER PRIMARY KEY, doc TEXT, " \
        "s TEXT AS (json_array(nullif(json(doc), 1), max(json(doc), ''), +json(doc), CAST(json(doc) AS TEXT), doc)) STORED, " \
        "v TEXT AS (json_array(min(json(doc), '~'), doc)) VIRTUAL, " \
        "d TEXT DEFAULT (json_array(nullif(json('[1]'), 1), +json('[2]'))), " \
        "CHECK (json_type(json_array(nullif(json(doc), 1)), '$[0]') = 'array'))",
        "INSERT INTO made(id, doc) VALUES (1, '[1]'), (2, '[2]')",
        "INSERT INTO made(id, doc) VALUES (3, '{}')",
        "INSERT INTO made(id, doc) SELECT id + 10, j FROM tags JOIN posts ON post_id = id WHERE name = 'a'",
        "UPDATE made SET doc = '[9]' WHERE id = 1",
        "UPDATE made SET doc = '5' WHERE id = 2",
        "SELECT * FROM made ORDER BY id",
        "PRAGMA integrity_check",
      ]),
      scenario("an index on such an expression", [
        "CREATE TABLE keyed(id INTEGER PRIMARY KEY, doc TEXT)",
        "INSERT INTO keyed VALUES (1, '[1]'), (2, '[2]'), (3, NULL)",
        "CREATE INDEX keyed_on_json ON keyed(json_array(nullif(json(doc), 1)), json_array(max(json(doc), '')), json_array(+json(doc)), json_array(CAST(json(doc) AS TEXT)))",
        "CREATE UNIQUE INDEX keyed_part ON keyed(doc) WHERE json_array(nullif(json(doc), 1)) = '[[1]]'",
        "INSERT INTO keyed VALUES (4, '[4]')",
        "INSERT INTO keyed VALUES (5, '[1]')",
        "UPDATE keyed SET doc = '[7]' WHERE id = 2",
        "DELETE FROM keyed WHERE json_array(nullif(json(doc), 1)) = '[[4]]'",
        "PRAGMA integrity_check",
        "REINDEX",
        "PRAGMA integrity_check",
        "SELECT * FROM keyed ORDER BY json_array(nullif(json(doc), 1)), id",
      ]),
      TriggerScenario.new("min() and max() from group to group", GROUPS),
    ]
  end

  private def self.scenario(name : String, list_of_statements : Array(String)) : TriggerScenario
    TriggerScenario.new(name, TABLES + list_of_statements + ["SELECT id, title, typeof(doc), doc, json_type(doc, '$.tags') FROM posts ORDER BY id"])
  end
end

describe "Grant::SQLiteEngine::Query JSON values on their way to a JSON function" do
  directory = File.join(Dir.tempdir, "grant-json-subtype-#{Process.pid}")
  Dir.mkdir_p(directory)
  Spec.after_suite { FileUtils.rm_rf(directory) }

  it "nests the array of a scalar subquery, and leaves text that only looks like JSON as text" do
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.open(File.join(directory, "engine.db"), read_write: true))
    JsonSubtypeFixture::TABLES.each { |sql| SQLiteQueryOracle.engine_query(session, sql).error.should be_nil }
    SQLiteQueryOracle.engine_query(session, "UPDATE posts SET doc = json_set(doc, '$.tags', #{JsonSubtypeFixture::NESTED}, '$.text', (SELECT '[1]')) WHERE id = 1")
      .error.should be_nil
    SQLiteQueryOracle.engine_query(session, "SELECT doc FROM posts WHERE id = 1").list_of_rows
      .should eq([[%({"a":[1,2],"tags":["a","b"],"text":"[1]"})] of Grant::SQLiteEngine::Value])
  end

  # C computes such a key from the register the statement wrote, where the
  # value still has its mark, and then reports its own file as damaged.
  it "keys an index on a bare column by the stored text, however the value was written" do
    path = File.join(directory, "bare.db")
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.open(path, read_write: true))
    run = ->(sql : String) do
      outcome = SQLiteQueryOracle.engine_query(session, sql)
      outcome.error.should be_nil
      outcome.list_of_rows
    end
    intact = [["ok"] of Grant::SQLiteEngine::Value]
    run.call("CREATE TABLE bare(id INTEGER PRIMARY KEY, doc TEXT)")
    ["nullif(doc, 'x')", "max(doc, '')", "min(doc, '~')", "+doc", "CAST(doc AS TEXT)"].each_with_index do |form, index|
      run.call("CREATE UNIQUE INDEX bare_#{index} ON bare(json_array(#{form}))")
    end
    ["INSERT INTO bare VALUES (1, json('[1]')), (2, '[2]'), (3, (SELECT json('[3]')))", "UPDATE bare SET doc = json('[9]') WHERE id = 1",
     "UPDATE bare SET id = id + 10", "DELETE FROM bare WHERE id = 12", "REINDEX"].each do |sql|
      run.call(sql)
      run.call("PRAGMA integrity_check").should eq(intact)
    end
    run.call("SELECT json_array(+doc) FROM bare WHERE id = 11").should eq([[%(["[9]"])] of Grant::SQLiteEngine::Value])
    SQLiteQueryOracle::Connection.new(path).query("PRAGMA integrity_check").list_of_rows.should eq(intact) if SQLiteEngineReferenceLibrary.linked?
  end

  if SQLiteEngineReferenceLibrary.linked?
    it "matches C on every form through every function that reads the mark" do
      path = File.join(directory, "forms.db")
      oracle = SQLiteQueryOracle::Connection.new(path)
      JsonSubtypeFixture::TABLES.each { |sql| oracle.exec(sql).should be_nil }
      session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.open(path))
      failures = JsonSubtypeFixture.list_of_queries.compact_map do |sql|
        difference = SQLiteQueryOracle.difference(oracle.query(sql), SQLiteQueryOracle.engine_query(session, sql), ordered: true)
        "#{sql}\n    #{difference}" if difference
      end
      failures.should eq([] of String)
    end

    JsonSubtypeFixture.list_of_scenarios.each do |scenario|
      it "matches C on nested JSON in #{scenario.name}" do
        report = TriggerReport.new
        TriggerDifferential.new(report, File.join(directory, "scenario")).run(scenario)
        report.list_of_differences.should eq([] of String)
        report.list_of_unexpressed.should eq([] of String)
      end
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("matching C on where a JSON value keeps its mark")
  end
end
