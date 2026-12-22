require "../../../support/sqlite_engine/encoded_pair"

# A blob read as text, and text read as a blob, against C SQLite 3.51.0 (#521).
# In a UTF-16 file C reads the bytes in the file's encoding, so an index over
# such an expression has another key than in a UTF-8 file.
module BlobText
  extend EncodedPair

  ENCODINGS = ["UTF-8", "UTF-16le", "UTF-16be"]

  # Text in either byte order, numbers, an odd and an even length, a surrogate
  # pair, a zero byte and the empty blob.
  BLOBS = ["x''", "x'61'", "x'6100'", "x'0061'", "x'610062'", "x'006100'", "x'31003200'", "x'00310032'", "x'3DD800DE'", "x'D83DDE00'", "x'61000000'", "x'410020006200'"]

  # What an index, a CHECK or a query can ask of a blob, by what it reads.
  READS = {
    "text"    => ["CAST(%s AS TEXT)", "lower(%s)", "upper(%s)", "trim(%s)", "ltrim(%s, 'a')", "rtrim(%s, x'6100')", "replace(%s, 'a', 'q')", "replace('aba', %s, 'q')", "unicode(%s)", "printf('%%s|', %s)", "unhex(%s)"],
    "joined"  => ["%s || 'x'", "'x' || %s", "%s || 1", "%s || %s", "%s || ''", "%s || NULL"],
    "matched" => ["%s LIKE 'a%%'", "'a' LIKE %s", "%s NOT LIKE '%%b'", "%s GLOB 'a*'", "instr(%s, 'a')", "instr('ba', %s)", "instr(%s, %s)", "%s || '' = 'a'", "nullif(%s || '', 'a')"],
    "numbers" => ["%s + 1", "- %s", "~ %s", "%s * 1.5", "%s & 3", "%s << 1", "%s AND 1", "NOT %s", "%s IS TRUE", "abs(%s)", "round(%s)", "CAST(%s AS INTEGER)", "CAST(%s AS REAL)", "CAST(%s AS NUMERIC)", "CASE WHEN %s THEN 1 ELSE 2 END", "iif(%s, 1, 2)", "date(%s)"],
    "bytes"   => ["hex(%s)", "length(%s)", "typeof(%s)", "quote(%s)", "substr(%s, 1, 2)", "octet_length(%s)", "hex(CAST(%s AS BLOB))", "hex(CAST(CAST(%s AS TEXT) AS BLOB))", "%s = x'6100'", "max(%s, 'a')"],
  }

  # Text and numbers read as bytes.
  BYTES_OF_TEXT = ["hex('a')", "hex('\u{E9}\u{1F600}')", "hex(12)", "octet_length('ab')", "octet_length(12)", "octet_length(1.5)", "hex(CAST('a' AS BLOB))", "hex(CAST(12 AS BLOB))", "typeof(CAST('a' AS BLOB))", "length(CAST('ab' AS BLOB))", "length('ab')"]

  AGGREGATES = ["sum(c)", "total(c)", "avg(c)", "typeof(sum(c))", "group_concat(c, '-')", "count(c)", "hex(max(c))", "sum(c) FILTER (WHERE c)"]

  INDEXES = {
    "an index on the expression" => ["CREATE INDEX i ON t(%s)"],
    "a partial index"            => ["CREATE INDEX i ON t(d) WHERE %s > 'b'"],
    "a UNIQUE index"             => ["CREATE UNIQUE INDEX i ON t(%s, id)"],
  }
  KEYS = ["c || 'x'", "lower(c)", "CAST(c AS TEXT)", "c + 1", "CAST(c AS BLOB)", "hex(c || '')", "substr(c || '', 1, 1)"]

  # Writes of blobs by the engine on rows C stored, then C's own check of the
  # file, and the same rows as C.
  def self.compare_writes(differences : Array(EncodedPair::Difference), encoding : String, list_of_tables : Array(String)) : Nil
    fill = BLOBS.map_with_index { |blob, number| "INSERT INTO t(id, c, d) VALUES (#{number + 1}, #{blob}, #{number})" }
    with_both(encoding, list_of_tables + fill) do |connection, session, directory|
      statements = BLOBS.map_with_index { |blob, number| "INSERT INTO t(id, c, d) VALUES (#{number + 50}, #{blob}, 5)" } +
                   ["UPDATE t SET c = x'62006300' WHERE id = 2", "UPDATE t SET d = 9 WHERE id = 3", "UPDATE t SET c = 'text' WHERE id = 4", "REPLACE INTO t(id, c, d) VALUES (5, x'0063', 1)",
                    "UPDATE t SET id = id + 200 WHERE id > 55", "DELETE FROM t WHERE id IN (6, 7, 51, 52)", "SELECT * FROM t ORDER BY id", "SELECT id FROM t WHERE c || 'x' > 'b' ORDER BY id"]
      statements.each { |sql| same(differences, connection, session, sql) }
      reader = SQLiteQueryOracle::Connection.new(File.join(directory, "engine.db"))
      begin
        found = reader.query("PRAGMA integrity_check").list_of_rows
        differences << {"C's integrity_check of the engine's file", {nil, "[[\"ok\"]]"}, {nil, found.inspect}} unless found == [["ok"]]
      ensure
        reader.close
      end
    end
  end
end

describe "A blob read as text in a UTF-16 database, against C SQLite 3.51.0 (#521)" do
  BlobText::ENCODINGS.each do |encoding|
    describe encoding do
      BlobText::READS.each do |kind, list_of_reads|
        BlobText.example("reads #{kind} from a blob as C does") do |differences|
          BlobText.with_both(encoding, ["CREATE TABLE t(c)"]) do |connection, session, _|
            list_of_reads.each do |read|
              BlobText::BLOBS.each { |blob| BlobText.same(differences, connection, session, "SELECT #{read.gsub("%s", blob).gsub("%%", "%")}") }
            end
          end
        end
      end

      BlobText.example("reads the bytes of text as C does") do |differences|
        BlobText.with_both(encoding, ["CREATE TABLE t(c)"]) do |connection, session, _|
          BlobText::BYTES_OF_TEXT.each { |read| BlobText.same(differences, connection, session, "SELECT #{read}") }
        end
      end

      BlobText.example("adds up and joins blobs as C does") do |differences|
        fill = BlobText::BLOBS.map { |blob| "INSERT INTO t VALUES (#{blob})" }
        BlobText.with_both(encoding, ["CREATE TABLE t(c)"] + fill) do |connection, session, _|
          BlobText::AGGREGATES.each { |read| BlobText.same(differences, connection, session, "SELECT #{read} FROM t") }
          BlobText.same(differences, connection, session, "SELECT rowid FROM t WHERE c")
          BlobText.same(differences, connection, session, "SELECT rowid FROM t WHERE NOT c")
        end
      end

      BlobText::INDEXES.each do |name, list_of_indexes|
        BlobText.example("keeps #{name} sound") do |differences|
          BlobText::KEYS.each do |key|
            BlobText.compare_writes(differences, encoding, ["CREATE TABLE t(id INTEGER PRIMARY KEY, c, d)"] + list_of_indexes.map(&.gsub("%s", key)))
          end
        end
      end

      BlobText.example("stores a generated column as C does") do |differences|
        BlobText::KEYS.each do |key|
          BlobText.compare_writes(differences, encoding, ["CREATE TABLE t(id INTEGER PRIMARY KEY, c, d, g AS (#{key}) STORED)", "CREATE INDEX i ON t(g)"])
        end
      end
    end
  end
end
