require "spec"
require "file_utils"
require "../../support/sqlite_engine/hot_journal_differential"
require "../../support/sqlite_engine/reference_library"
require "../../support/sqlite_engine/write_driver"

# The b-tree page code ported from C's btree.c (balance, editPage,
# defragmentPage, allocateBtreePage, freePage2, sqlite3PagerDontWrite),
# method by method. The cases that run SQL run it on Grant's engine and on
# C SQLite 3.55.0 against fresh 512-byte-page databases and compare every
# page byte for byte, apart from the header's writer fields (bytes 92 to
# 99). C runs with secure_delete off, its own build's default (the build
# macOS ships turns it on, which zeroes freed bytes).
module BTreePages
  alias Engine = Grant::SQLite3::Engine
  alias Core = Grant::SQLiteEngine

  PAGE_SIZE = 512

  # 45-byte cells (a 40-byte blob): ten fill a root leaf.
  SMALL_ROWS = "CREATE TABLE t (id INTEGER PRIMARY KEY, body BLOB); " \
               "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < %d) " \
               "INSERT INTO t SELECT i, zeroblob(40) FROM n"
  # Rows with an index on a text column, inserted in a shuffled order.
  INDEXED_ROWS = "CREATE TABLE e (id INTEGER PRIMARY KEY, label TEXT); CREATE INDEX e_label ON e (label); " \
                 "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < %d) " \
                 "INSERT INTO e SELECT (i * 7919) %% %d + 1, 'label-' || ((i * 104729) %% 9973) FROM n"

  # Rows with a UNIQUE index on a text column.
  UNIQUE_ROWS = "CREATE TABLE u (id INTEGER PRIMARY KEY, label TEXT); CREATE UNIQUE INDEX u_label ON u (label); " \
                "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < %d) " \
                "INSERT INTO u SELECT i, 'label-' || i FROM n"

  class_getter scratch : String { File.tempname("grant_btree_pages").tap { |path| Dir.mkdir_p(path) } }

  def self.open(engine : Symbol, path : String) : Engine::Database
    code, database = Engine.named(engine).open(path)
    raise "#{engine} open #{code}: #{database.error_message}" unless code == Engine::OK_CODE
    database
  end

  def self.run(database : Engine::Database, sql : String) : Nil
    code = database.exec(sql)
    raise "#{sql}: #{code} #{database.error_message}" unless code == Engine::OK_CODE
  end

  # A fresh database at *name* in the scratch folder for *engine*, after
  # *script* (statements, each with the result code it must give); returns
  # the file's bytes. C starts each file: 512-byte pages and one table,
  # seed (page 2), so the schema format and text encoding are set.
  def self.file_after(engine : Symbol, name : String, script : Array({String, Int32})) : Bytes
    path = File.join(scratch, "#{name}_#{engine}.db")
    {path, "#{path}-journal"}.each { |file| File.delete?(file) }
    database = open(:libsqlite3, path)
    run(database, "PRAGMA page_size = #{PAGE_SIZE}")
    run(database, "CREATE TABLE seed (x)")
    database.close
    database = open(engine, path)
    run(database, "PRAGMA secure_delete = 0") if engine == :libsqlite3
    script.each do |sql, expected|
      code = database.exec(sql)
      raise "#{engine}: #{sql[0, 120]} gave #{code} (#{database.error_message}), not #{expected}" unless code == expected
    end
    database.close
    File.open(path, "rb", &.getb_to_end)
  end

  # Each statement of *list_of_sql* with result code 0.
  def self.succeeding(list_of_sql : Array(String)) : Array({String, Int32})
    list_of_sql.map { |sql| {sql, 0} }
  end

  # The pages, by number, where Grant's file after *script* differs from
  # C's; [0] when the files differ in length.
  def self.differing_pages(name : String, script : Array({String, Int32})) : Array(UInt32)
    engine_bytes = file_after(:grant, name, script)
    c_bytes = file_after(:libsqlite3, name, script)
    return [0_u32] unless engine_bytes.size == c_bytes.size
    (92...100).each { |offset| engine_bytes[offset] = c_bytes[offset] }
    (1_u32..(c_bytes.size // PAGE_SIZE).to_u32).reject do |number|
      start = (number - 1) * PAGE_SIZE
      engine_bytes[start, PAGE_SIZE] == c_bytes[start, PAGE_SIZE]
    end
  end

  # The page count of the file C leaves after *script* (header bytes 28
  # to 31).
  def self.c_page_count(name : String, script : Array({String, Int32})) : UInt32
    IO::ByteFormat::BigEndian.decode(UInt32, file_after(:libsqlite3, "#{name}_count", script)[28, 4])
  end

  # Three rows of 45-byte cells on page 3, the root of t: row 1 at offset
  # 467, row 2 at 422, row 3 at 377, the start of the content area.
  THREE_ROWS = ["CREATE TABLE t (id INTEGER PRIMARY KEY, body BLOB)", "INSERT INTO t VALUES (1, zeroblob(40)), (2, zeroblob(40)), (3, zeroblob(40))"]
  # The same without row 2, whose cell is now the page's one freeblock.
  ONE_FREEBLOCK = THREE_ROWS + ["DELETE FROM t WHERE id = 2"]

  # One row on page 3 with one overflow page; the number of that page is the
  # last four bytes of page 3.
  ONE_OVERFLOW_PAGE = ["CREATE TABLE t (id INTEGER PRIMARY KEY, body BLOB)", "INSERT INTO t VALUES (1, zeroblob(500))"]

  # *value* as the two bytes of a page's field.
  def self.field(value : UInt16) : Bytes
    Bytes[value >> 8, value & 0xFF]
  end

  # The result code and the file's bytes (without the writer's fields)
  # after *engine* runs *sql* on the file C wrote with *script*, whose page
  # 3 then had the bytes at each offset of *damage* replaced.
  def self.after_damage(engine : Symbol, name : String, script : Array(String), damage : Hash(UInt16, Bytes), sql : String) : {Int32, String}
    path = File.join(scratch, "#{name}_#{engine}_damaged.db")
    File.write(path, file_after(:libsqlite3, name, succeeding(script)))
    File.open(path, "r+b") do |file|
      damage.each do |offset, bytes|
        file.seek(2 * PAGE_SIZE + offset)
        file.write(bytes)
      end
    end
    database = open(engine, path)
    run(database, "PRAGMA secure_delete = 0") if engine == :libsqlite3
    code = database.exec(sql)
    database.close
    bytes = File.open(path, "rb", &.getb_to_end)
    bytes[92, 8].fill(0_u8)
    {code, bytes.hexstring}
  end

  # Runs *sql* on both engines after *damage*, expects the same bytes, and
  # returns the result code both gave.
  def self.code_after_damage(name : String, script : Array(String), damage : Hash(UInt16, Bytes), sql : String) : Int32
    by_c = after_damage(:libsqlite3, name, script, damage, sql)
    by_grant = after_damage(:grant, name, script, damage, sql)
    by_grant.should eq(by_c)
    by_grant.first
  end

  # A table-leaf cell of a *size*-byte payload, rowid *rowid* (under 128).
  def self.cell(rowid : UInt8, size : UInt8, fill : UInt8 = 0xAA_u8) : Bytes
    size_bytes = size < 128 ? Bytes[size] : Bytes[0x80_u8 | (size >> 7), size & 0x7F_u8]
    bytes = Bytes.new(size_bytes.size + 1 + size.to_i32, fill)
    bytes.copy_from(size_bytes)
    bytes[size_bytes.size] = rowid
    bytes
  end

  # An empty table leaf of *size* bytes as page *number*.
  def self.leaf(number : UInt32 = 2_u32, size : Int32 = PAGE_SIZE) : Core::PageEditor
    editor = Core::PageEditor.new(Bytes.new(size), number, size)
    editor.initialize_page(Core::PageType::LeafTable)
    editor
  end

  # The freeblock offsets of *editor*'s page, in chain order.
  def self.freeblocks(editor : Core::PageEditor) : Array(UInt16)
    list = [] of UInt16
    page = editor.data
    block = IO::ByteFormat::BigEndian.decode(UInt16, page[editor.header_offset + 1, 2])
    while block != 0
      list << block
      block = IO::ByteFormat::BigEndian.decode(UInt16, page[block, 2])
    end
    list
  end

  # A leaf of 65,536 bytes, the largest page: two cells below a freeblock
  # of 4 bytes, which starts at 65,532 and ends with the page.
  def self.largest_leaf : Core::PageEditor
    editor = leaf(2_u32, 65_536)
    3.times { |index| editor.insert_cell(index, cell(index.to_u8, 2_u8)) }
    editor.remove_cell(0)
    editor
  end

  def self.content_start(editor : Core::PageEditor) : UInt16
    IO::ByteFormat::BigEndian.decode(UInt16, editor.data[editor.header_offset + 5, 2])
  end

  # The pages where a file Grant's engine writes through `Database#insert`
  # (*rows* rows of an indexed table) differs from the file C's INSERT
  # writes; [0] when the lengths differ.
  def self.api_differing_pages(name : String, rows : Int64) : Array(UInt32)
    path = File.join(scratch, "#{name}_api.db")
    File.delete?(path)
    seed = open(:libsqlite3, path)
    run(seed, "PRAGMA page_size = #{PAGE_SIZE}")
    run(seed, "CREATE TABLE seed (x)")
    seed.close
    database = Core::Database.open(path, read_write: true)
    database.create_table("CREATE TABLE e (id INTEGER PRIMARY KEY, label TEXT)")
    database.create_index("CREATE INDEX e_label ON e (label)")
    database.transaction do |writer|
      (1_i64..rows).each { |id| writer.insert("e", id, [id, "label-#{(id * 104_729) % 9973}"] of Core::Value) }
    end
    database.close
    engine_bytes = File.open(path, "rb", &.getb_to_end)
    c_bytes = file_after(:libsqlite3, name, succeeding([
      "CREATE TABLE e (id INTEGER PRIMARY KEY, label TEXT)", "CREATE INDEX e_label ON e (label)",
      "BEGIN",
      "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < #{rows}) " \
      "INSERT INTO e SELECT i, 'label-' || ((i * 104729) % 9973) FROM n",
      "COMMIT",
    ]))
    return [0_u32] unless engine_bytes.size == c_bytes.size
    (92...100).each { |offset| engine_bytes[offset] = c_bytes[offset] }
    (1_u32..(c_bytes.size // PAGE_SIZE).to_u32).reject do |number|
      start = (number - 1) * PAGE_SIZE
      engine_bytes[start, PAGE_SIZE] == c_bytes[start, PAGE_SIZE]
    end
  end

  # Yields an in-memory database file system holding `unit.db`: page 1 and
  # the root of table t (page 2), with 4,096-byte pages.
  def self.memory_database(& : Core::Database, Core::MemoryFileSystem ->) : Nil
    file_system = Core::MemoryFileSystem.new
    database = Core::Database.open("unit.db", read_write: true, file_system: file_system)
    database.create_table("CREATE TABLE t (x)")
    begin
      yield database, file_system
    ensure
      database.close
    end
  end

  # The bytes `BTreeWriter#index_payload` gives for *key* in an index on
  # table t of `memory_database` that holds *value* for the row 1.
  def self.index_payload(value : Core::Value, key : Array(Core::Value)) : Bytes?
    memory_database do |database, _file_system|
      database.create_index("CREATE INDEX t_x ON t (x)")
      database.insert("t", 1_i64, [value] of Core::Value)
      root = database.schema.list_of_indexes.first.root_page
      comparator = Core::KeyComparator.new([Core::KeyComparator::ASCENDING_BINARY], Core::TextEncoding::UTF8)
      payload = Core::BTreeWriter.new(database.pager, Core::TextEncoding::UTF8).index_payload(root, key, comparator)
      return payload.try(&.dup)
    end
  end

  # Page *number* of `unit.db` as the file holds it.
  def self.file_page(file_system : Core::MemoryFileSystem, number : UInt32) : Bytes
    page = Bytes.new(4096)
    file_system.open("unit.db").read_at((number - 1).to_i64 * 4096, page)
    page
  end
end

Spec.after_suite { FileUtils.rm_rf(BTreePages.scratch) }

describe Grant::SQLiteEngine::BTreeWriter do
  describe "#create_tree" do
    it "takes the freelist page nearest page 1 for a new table's root, as C does" do
      script = BTreePages.succeeding([BTreePages::SMALL_ROWS % 60, "DELETE FROM t WHERE id > 0", "CREATE TABLE c (x)"])
      BTreePages.differing_pages("create_after_drop", script).should be_empty
    end

    context "at the boundary: an empty freelist" do
      it "puts the root at the end of the file, as C does" do
        BTreePages.differing_pages("create_fresh", BTreePages.succeeding(["CREATE TABLE a (x)", "CREATE TABLE b (y)"])).should be_empty
      end
    end

    context "just past the boundary: no write transaction" do
      it "raises and allocates nothing" do
        BTreePages.memory_database do |database, _file_system|
          writer = Grant::SQLiteEngine::BTreeWriter.new(database.pager, Grant::SQLiteEngine::TextEncoding::UTF8)
          expect_raises(Grant::SQLiteEngine::Error, /no write transaction/) { writer.create_tree(true) }
          database.pager.page_count.should eq(2_u32)
        end
      end
    end
  end

  describe "#table_insert" do
    it "splits leaves and fills interior pages as C does" do
      BTreePages.differing_pages("insert_many", BTreePages.succeeding([BTreePages::SMALL_ROWS % 300])).should be_empty
    end

    context "at the boundary: the rows that just fill the root leaf" do
      it "keeps one leaf, as C does" do
        script = BTreePages.succeeding([BTreePages::SMALL_ROWS % 10])
        BTreePages.c_page_count("insert_full_root", script).should eq(3_u32)
        BTreePages.differing_pages("insert_full_root", script).should be_empty
      end
    end

    context "just past the boundary: one row more than the root leaf holds" do
      it "moves the root's cells to a child and splits it (balance_deeper), as C does" do
        script = BTreePages.succeeding([BTreePages::SMALL_ROWS % 11])
        BTreePages.c_page_count("insert_root_split", script).should_not eq(3_u32)
        BTreePages.differing_pages("insert_root_split", script).should be_empty
      end
    end
  end

  describe "#table_delete" do
    it "merges and redistributes underfull leaves as C does" do
      script = BTreePages.succeeding([BTreePages::SMALL_ROWS % 300, "DELETE FROM t WHERE id % 3 <> 0"])
      BTreePages.differing_pages("delete_many", script).should be_empty
    end

    context "at the boundary: every row deleted but one" do
      it "leaves the tree as C does" do
        script = BTreePages.succeeding([BTreePages::SMALL_ROWS % 300, "DELETE FROM t WHERE id <> 150"])
        BTreePages.differing_pages("delete_all_but_one", script).should be_empty
      end
    end

    context "just past the boundary: every row deleted" do
      it "leaves an empty root and frees the rest as C does" do
        script = BTreePages.succeeding([BTreePages::SMALL_ROWS % 300, "DELETE FROM t WHERE id > 0"])
        BTreePages.differing_pages("delete_all", script).should be_empty
      end
    end
  end

  describe "#index_insert" do
    context "with 400 rows, more than one page of entries" do
      it_with_the_reference_library "splits index pages as C does" do
        BTreePages.differing_pages("index_insert", BTreePages.succeeding([BTreePages::INDEXED_ROWS % {400, 400}])).should be_empty
      end
    end

    context "at the boundary: every key the same" do
      it_with_the_reference_library "orders the entries by rowid as C does" do
        script = BTreePages.succeeding([BTreePages::INDEXED_ROWS % {300, 300}, "UPDATE e SET label = 'same'"])
        BTreePages.differing_pages("index_same_key", script).should be_empty
      end
    end

    context "just past the boundary: keys longer than an index page holds locally" do
      it_with_the_reference_library "spills them to overflow pages as C does" do
        script = BTreePages.succeeding([BTreePages::INDEXED_ROWS % {60, 60}, "UPDATE e SET label = label || hex(zeroblob(200))"])
        BTreePages.differing_pages("index_overflow", script).should be_empty
      end
    end
  end

  describe "#index_payload" do
    it "returns the stored bytes of the entry" do
      # Header size 3, the types of a one-byte integer and of 1, then 5.
      BTreePages.index_payload(5_i64, [5_i64, 1_i64] of Grant::SQLiteEngine::Value).should eq(Bytes[3, 1, 9, 5])
    end

    context "at the boundary: an entry that goes on in overflow pages" do
      it "returns all of it" do
        text = "a" * 9000
        payload = BTreePages.index_payload(text, [text, 1_i64] of Grant::SQLiteEngine::Value) || raise "no entry was found"
        # A header of 5 bytes (its size, 18,013 in 3 bytes, the type of 1).
        payload.size.should eq(9005)
        String.new(payload[5..]).should eq(text)
      end
    end

    context "just past the boundary: the same value in another row" do
      it "is nil" do
        BTreePages.index_payload(5_i64, [5_i64, 2_i64] of Grant::SQLiteEngine::Value).should be_nil
      end
    end
  end

  describe "#index_delete" do
    context "with 600 rows, three quarters of them deleted" do
      it_with_the_reference_library "deletes entries from leaves and interior pages as C does" do
        script = BTreePages.succeeding([BTreePages::INDEXED_ROWS % {600, 600}, "DELETE FROM e WHERE id % 4 <> 1"])
        BTreePages.differing_pages("index_delete", script).should be_empty
      end
    end

    it_with_the_reference_library "moves an entry of 3 bytes into the interior page without padding, as C does" do
      # Keys of one byte, and 0 and 1, which take none: among 41 lengths of
      # the table, key 2 is an entry of the interior root for one or more,
      # and deleting it moves the entry of key 1 there.
      list_of_moved = (60..100).select do |negatives|
        rows = "CREATE TABLE w (k PRIMARY KEY) WITHOUT ROWID; WITH RECURSIVE n(i) AS (SELECT -#{negatives} UNION ALL SELECT i + 1 FROM n WHERE i < 120) INSERT INTO w SELECT i FROM n"
        script = BTreePages.succeeding([rows, "DELETE FROM w WHERE k = 2"])
        BTreePages.differing_pages("short_entry", script).should be_empty
        root = BTreePages.file_after(:libsqlite3, "short_entry", script)[2 * BTreePages::PAGE_SIZE, BTreePages::PAGE_SIZE]
        # An interior entry: a child page, payload size 2, header size 2,
        # serial type 9 (the integer 1).
        root[0] == 2_u8 && root.to_a.each_cons(3).any?([2_u8, 2_u8, 9_u8])
      end
      list_of_moved.should_not be_empty
    end

    context "at the boundary: one entry left" do
      it_with_the_reference_library "leaves the index as C does" do
        script = BTreePages.succeeding([BTreePages::INDEXED_ROWS % {600, 600}, "DELETE FROM e WHERE id <> 300"])
        BTreePages.differing_pages("index_delete_one_left", script).should be_empty
      end
    end

    context "just past the boundary: every entry deleted" do
      it_with_the_reference_library "leaves empty roots as C does" do
        script = BTreePages.succeeding([BTreePages::INDEXED_ROWS % {600, 600}, "DELETE FROM e WHERE id > 0"])
        BTreePages.differing_pages("index_delete_all", script).should be_empty
      end
    end
  end

  describe "#build_cell" do
    it "chains overflow pages near each other as C does" do
      script = BTreePages.succeeding(["CREATE TABLE t (id INTEGER PRIMARY KEY, body BLOB)", "INSERT INTO t VALUES (1, zeroblob(3000)), (2, zeroblob(5000))"])
      BTreePages.differing_pages("overflow_chain", script).should be_empty
    end

    context "at the boundary: an empty payload" do
      it "keeps it on the leaf as a cell of its size varint (0) and its rowid" do
        BTreePages.memory_database do |database, _file_system|
          writer = Grant::SQLiteEngine::BTreeWriter.new(database.pager, Grant::SQLiteEngine::TextEncoding::UTF8)
          cell = writer.build_cell(Grant::SQLiteEngine::PageType::LeafTable, Bytes.empty, 1_i64)
          cell.to_a.should eq([0_u8, 1_u8])
        end
      end
    end

    context "at the boundary: a payload of exactly the largest local size" do
      it "keeps it on the leaf as C does" do
        script = BTreePages.succeeding(["CREATE TABLE t (id INTEGER PRIMARY KEY, body BLOB)", "INSERT INTO t VALUES (1, zeroblob(473))"])
        BTreePages.c_page_count("local_largest", script).should eq(3_u32)
        BTreePages.differing_pages("local_largest", script).should be_empty
      end
    end

    context "just past the boundary: one byte more" do
      it "spills to an overflow page as C does" do
        script = BTreePages.succeeding(["CREATE TABLE t (id INTEGER PRIMARY KEY, body BLOB)", "INSERT INTO t VALUES (1, zeroblob(474))"])
        BTreePages.c_page_count("local_spill", script).should_not eq(3_u32)
        BTreePages.differing_pages("local_spill", script).should be_empty
      end
    end
  end
end

describe Grant::SQLiteEngine::PageEditor do
  # The header fields of page 3: the first freeblock at byte 1, the content
  # area at byte 5, the fragmented bytes at byte 7. A freeblock starts with
  # the offset of the next one and its own size.
  describe "#free_space" do
    it "adds up the gap, the freeblocks and the fragments" do
      editor = BTreePages.leaf
      3.times { |index| editor.insert_cell(index, BTreePages.cell(index.to_u8, 20_u8)) }
      editor.remove_cell(1)
      # 512 bytes less the header (8), two pointers (4) and two cells (44).
      editor.free_space.should eq(456)
    end

    context "at the boundary: the last chain and the last total C accepts" do
      {
        "a freeblock of 4 bytes"                              => {424_u16 => BTreePages.field(4_u16)},
        "a freeblock that starts 4 bytes before the page end" => {1_u16 => BTreePages.field(508_u16), 508_u16 => Bytes[0, 0, 0, 4]},
        "a freeblock that ends with the page"                 => {424_u16 => BTreePages.field(90_u16)},
        "a freeblock at the start of the content area"        => {1_u16 => BTreePages.field(377_u16), 377_u16 => Bytes[0, 0, 0, 4]},
        "two freeblocks 4 bytes apart"                        => {422_u16 => BTreePages.field(430_u16), 424_u16 => BTreePages.field(4_u16), 430_u16 => Bytes[0, 0, 0, 4]},
        "free bytes that fill the page"                       => {7_u16 => Bytes[90]},
      }.each do |shape, damage|
        it "inserts a row beside #{shape}, as C does" do
          BTreePages.code_after_damage("free_space", BTreePages::ONE_FREEBLOCK, damage, "INSERT INTO t VALUES (9, zeroblob(40))").should eq(0)
        end
      end
    end

    context "at the boundary: a freeblock 4 bytes before the end of a 65,536-byte page" do
      it "counts it" do
        editor = BTreePages.largest_leaf
        BTreePages.freeblocks(editor).should eq([65_532_u16])
        # 65,536 bytes less the header (8), two pointers (4) and two cells (8).
        editor.free_space.should eq(65_516)
      end
    end

    it "refuses an end at 65537 without wrapping or changing the page" do
      editor = BTreePages.largest_leaf
      editor.free_space.should eq(65_516)
      editor.data[65_534, 2].copy_from(BTreePages.field(5_u16))
      before = editor.data.dup
      expect_raises(Grant::SQLiteEngine::CorruptDatabase, "freeblock 65532 runs past the usable size") { editor.free_space }
      editor.data.should eq(before)
      editor.data[65_534, 2].copy_from(BTreePages.field(4_u16))
      editor.free_space.should eq(65_516)
    end

    context "just past the boundary: a pointer 3 bytes before the end of a 65,536-byte page, and the largest pointer" do
      {65_533_u16, 65_535_u16}.each do |offset|
        it "raises that freeblock #{offset} is outside the page, whichever method reads it" do
          editor = BTreePages.largest_leaf
          editor.data[1, 2].copy_from(BTreePages.field(offset))
          before = editor.data.dup
          message = "freeblock #{offset} is outside the page"
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, message) { editor.free_space }
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, message) { editor.remove_cell(0) }
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, message) { editor.defragment(0) }
          editor.data.should eq(before)
        end
      end
    end

    context "just past the boundary: the first chain and the first total C refuses" do
      it "raises with the freeblock and its size" do
        editor = BTreePages.leaf
        2.times { |index| editor.insert_cell(index, BTreePages.cell(index.to_u8, 20_u8)) }
        editor.remove_cell(0)
        editor.data[BTreePages::PAGE_SIZE - 22 + 3] = 3_u8
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, "freeblock 490 of 3 bytes is shorter than 4") { editor.free_space }
      end

      {1, 468}.each do |offset|
        it "raises when the pointer at #{offset} names a freeblock 3 bytes before the page end" do
          editor = BTreePages.leaf
          3.times { |index| editor.insert_cell(index, BTreePages.cell(index.to_u8, 20_u8)) }
          editor.remove_cell(1)
          editor.data[offset, 2].copy_from(BTreePages.field(509_u16))
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, "freeblock 509 is outside the page") { editor.free_space }
        end
      end

      {
        "a freeblock of 3 bytes"                              => {424_u16 => BTreePages.field(3_u16)},
        "a freeblock that starts 3 bytes before the page end" => {1_u16 => BTreePages.field(509_u16)},
        "a freeblock that ends 1 byte past the page"          => {424_u16 => BTreePages.field(91_u16)},
        "a freeblock 1 byte above the content area"           => {1_u16 => BTreePages.field(376_u16), 376_u16 => Bytes[0, 0, 0, 4]},
        "two freeblocks 3 bytes apart"                        => {422_u16 => BTreePages.field(429_u16), 424_u16 => BTreePages.field(4_u16), 429_u16 => Bytes[0, 0, 0, 4]},
        "one free byte more than the page has"                => {7_u16 => Bytes[91]},
      }.each do |shape, damage|
        it_with_the_reference_library "refuses to insert beside #{shape} and leaves the file as it was, as C does" do
          BTreePages.code_after_damage("free_space", BTreePages::ONE_FREEBLOCK, damage, "INSERT INTO t VALUES (9, zeroblob(40))").should eq(11)
        end
      end
    end
  end

  describe "#remove_cell" do
    it "joins the cell's bytes to the freeblock beside it" do
      editor = BTreePages.leaf
      4.times { |index| editor.insert_cell(index, BTreePages.cell(index.to_u8, 20_u8)) }
      editor.remove_cell(1)
      editor.remove_cell(1)
      BTreePages.freeblocks(editor).should eq([BTreePages::PAGE_SIZE - 3 * 22])
      editor.list_of_cells.should eq([BTreePages.cell(0_u8, 20_u8), BTreePages.cell(3_u8, 20_u8)])
    end

    context "at the boundary: a cell beside the freeblock that ends at 65,536" do
      it "joins the two" do
        editor = BTreePages.largest_leaf
        editor.remove_cell(0)
        BTreePages.freeblocks(editor).should eq([65_528_u16])
        editor.data[65_528, 8].should eq(Bytes[0, 0, 0, 8, 0, 0, 0, 4])
        editor.list_of_cells.should eq([BTreePages.cell(2_u8, 2_u8)])
      end
    end

    context "at the boundary: freeblocks that touch the cell, and a fragment the page counts" do
      {
        "the freeblock ends where the row starts" => { {} of UInt16 => Bytes, 1 },
        "the freeblock starts where the row ends" => { {} of UInt16 => Bytes, 3 },
        "one counted byte lies between the two"   => { {1_u16 => BTreePages.field(423_u16), 7_u16 => Bytes[1], 423_u16 => Bytes[0, 0, 0, 44]}, 3 },
      }.each do |shape, (damage, row)|
        it "deletes the row when #{shape}, as C does" do
          BTreePages.code_after_damage("remove_cell", BTreePages::ONE_FREEBLOCK, damage, "DELETE FROM t WHERE id = #{row}").should eq(0)
        end
      end
    end

    context "just past the boundary: freeblocks that overlap the cell, lead back or leave the content area, and a fragment the page does not count" do
      it "raises for a freeblock that names itself as the next, and keeps the cell" do
        editor = BTreePages.leaf
        3.times { |index| editor.insert_cell(index, BTreePages.cell(index.to_u8, 20_u8)) }
        editor.remove_cell(1)
        editor.data[468, 2].copy_from(BTreePages.field(468_u16))
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, "freeblocks are out of order") { editor.remove_cell(0) }
        editor.list_of_cells.first.should eq(BTreePages.cell(0_u8, 20_u8))
      end

      # Three cells of 22 bytes start at 490, 468 and 446; the middle one
      # becomes the freeblock at 468.
      {
        {"freeblock 509 is outside the page", 1, 509_u16, 0},
        {"freeblock 509 is outside the page", 468, 509_u16, 0},
        {"freeblock 468 runs past the usable size", 470, 45_u16, 1},
      }.each do |message, offset, value, index|
        it "raises that #{message} for #{value} at #{offset}, and keeps every cell" do
          editor = BTreePages.leaf
          3.times { |number| editor.insert_cell(number, BTreePages.cell(number.to_u8, 20_u8)) }
          editor.remove_cell(1)
          editor.data[offset, 2].copy_from(BTreePages.field(value))
          before = editor.data.dup
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, message) { editor.remove_cell(index) }
          editor.data.should eq(before)
        end
      end

      {
        "the freeblock ends 1 byte into the row"           => { {424_u16 => BTreePages.field(46_u16)}, 1 },
        "the freeblock starts 1 byte before its end"       => { {1_u16 => BTreePages.field(421_u16), 421_u16 => Bytes[0, 0, 0, 46]}, 3 },
        "one uncounted byte lies between the two"          => { {1_u16 => BTreePages.field(423_u16), 423_u16 => Bytes[0, 0, 0, 44]}, 3 },
        "the freeblock names itself as the next"           => { {422_u16 => BTreePages.field(422_u16)}, 1 },
        "a freeblock starts 3 bytes before the page end"   => { {1_u16 => BTreePages.field(509_u16)}, 1 },
        "the freeblock after it ends 1 byte past the page" => { {424_u16 => BTreePages.field(91_u16)}, 3 },
        "the row starts 1 byte above the content area"     => { {5_u16 => BTreePages.field(378_u16)}, 3 },
        "a freeblock lies above the content area"          => { {1_u16 => BTreePages.field(360_u16), 360_u16 => Bytes[0, 0, 0, 4]}, 3 },
      }.each do |shape, (damage, row)|
        it "refuses to delete the row when #{shape} and leaves the file as it was, as C does" do
          BTreePages.code_after_damage("remove_cell", BTreePages::ONE_FREEBLOCK, damage, "DELETE FROM t WHERE id = #{row}").should eq(11)
        end
      end
    end
  end

  describe "#defragment" do
    it "packs the cells at the end of the page in cell order and leaves no freeblock" do
      editor = BTreePages.leaf
      list = (0_u8..4_u8).map { |rowid| BTreePages.cell(rowid, 3_u8) }
      list.each_with_index { |cell, index| editor.insert_cell(index, cell).should be_true }
      editor.remove_cell(3)
      editor.remove_cell(1)
      editor.defragment
      BTreePages.freeblocks(editor).should be_empty
      BTreePages.content_start(editor).should eq(BTreePages::PAGE_SIZE - 15)
      editor.list_of_cells.should eq([list[0], list[2], list[4]])
      editor.data[8 + 3 * 2, BTreePages::PAGE_SIZE - 15 - 14].all?(&.zero?).should be_true
    end

    context "at the boundary: two freeblocks, the second the last, and no more fragments than allowed" do
      it "slides the cells above the freeblocks up over them" do
        editor = BTreePages.leaf
        list = (0_u8..4_u8).map { |rowid| BTreePages.cell(rowid, 3_u8) }
        list.each_with_index { |cell, index| editor.insert_cell(index, cell) }
        editor.remove_cell(3)
        editor.remove_cell(1)
        BTreePages.freeblocks(editor).size.should eq(2)
        editor.defragment(0)
        BTreePages.freeblocks(editor).should be_empty
        BTreePages.content_start(editor).should eq(BTreePages::PAGE_SIZE - 15)
        editor.list_of_cells.should eq([list[0], list[2], list[4]])
      end
    end

    context "at the boundary: a freeblock that ends at 65,536" do
      it "slides the cells to the end of the page" do
        editor = BTreePages.largest_leaf
        editor.defragment(0)
        BTreePages.freeblocks(editor).should be_empty
        BTreePages.content_start(editor).should eq(65_528_u16)
        editor.list_of_cells.should eq([BTreePages.cell(1_u8, 2_u8), BTreePages.cell(2_u8, 2_u8)])
      end
    end

    context "just past the boundary: a first or second freeblock 3 bytes before the page end" do
      {1, 468}.each do |offset|
        it "raises for the pointer at #{offset}, and keeps every cell" do
          editor = BTreePages.leaf
          3.times { |number| editor.insert_cell(number, BTreePages.cell(number.to_u8, 20_u8)) }
          editor.remove_cell(1)
          editor.data[offset, 2].copy_from(BTreePages.field(509_u16))
          before = editor.data.dup
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, "freeblock 509 is outside the page") { editor.defragment(0) }
          editor.data.should eq(before)
        end
      end
    end

    context "just past the boundary: one fragmented byte more than allowed" do
      it "packs the whole page instead" do
        editor = BTreePages.leaf
        list = (0_u8..4_u8).map { |rowid| BTreePages.cell(rowid, 3_u8) }
        list.each_with_index { |cell, index| editor.insert_cell(index, cell) }
        editor.remove_cell(3)
        editor.remove_cell(1)
        editor.data[7] = 1_u8
        editor.defragment(0)
        BTreePages.freeblocks(editor).should be_empty
        editor.data[7].should_not eq(1_u8)
        editor.list_of_cells.should eq([list[0], list[2], list[4]])
      end
    end
  end

  describe "#zero_page" do
    it "writes an empty header and leaves the rest of the page as it was" do
      editor = BTreePages.leaf
      editor.insert_cell(0, BTreePages.cell(1_u8, 3_u8))
      editor.zero_page(Grant::SQLiteEngine::PageType::LeafIndex)
      editor.page_type.should eq(Grant::SQLiteEngine::PageType::LeafIndex)
      editor.cell_count.should eq(0)
      BTreePages.content_start(editor).should eq(BTreePages::PAGE_SIZE)
      editor.data[BTreePages::PAGE_SIZE - 1].should eq(0xAA_u8)
    end

    context "at the boundary: page 1, whose header follows the database header" do
      it "writes the header at offset 100 and keeps the database header" do
        bytes = Bytes.new(BTreePages::PAGE_SIZE, 7_u8)
        Grant::SQLiteEngine::PageEditor.new(bytes, 1_u32, BTreePages::PAGE_SIZE).zero_page(Grant::SQLiteEngine::PageType::LeafTable)
        bytes[0, 100].all?(7_u8).should be_true
        bytes[100].should eq(13_u8)
      end
    end

    context "just past the boundary: a 65,536-byte page" do
      it "stores the content start as 0" do
        editor = BTreePages.leaf(2_u32, 65_536)
        editor.zero_page(Grant::SQLiteEngine::PageType::LeafTable)
        BTreePages.content_start(editor).should_not eq(65_535_u16)
        BTreePages.content_start(editor).should eq(0_u16)
      end
    end
  end

  describe "#rebuild_cells" do
    {false, true}.each do |secure|
      it "keeps the pointer and cell around a one-byte gap with fast_secure=#{secure}" do
        bytes = Bytes.new(BTreePages::PAGE_SIZE)
        editor = Grant::SQLiteEngine::PageEditor.new(bytes, 2_u32, bytes.size, secure)
        editor.initialize_page(Grant::SQLiteEngine::PageType::LeafTable)
        bytes[10] = 42_u8
        cell = Bytes.new(bytes.size - 11, 7_u8)
        editor.rebuild_cells([cell])
        editor.cell_offset(0).should eq(11)
        bytes[10].should eq(secure ? 0_u8 : 42_u8)
        bytes[11..].should eq(cell)
      end
    end

    it "writes the cells from the end of the page in order" do
      editor = BTreePages.leaf
      list = [BTreePages.cell(1_u8, 3_u8), BTreePages.cell(2_u8, 10_u8), BTreePages.cell(3_u8, 6_u8)]
      editor.rebuild_cells(list)
      editor.list_of_cells.should eq(list)
      editor.cell_offset(0).should eq(BTreePages::PAGE_SIZE - 5)
      BTreePages.freeblocks(editor).should be_empty
    end

    context "at the boundary: one cell that fills the page from the pointer array to the end" do
      it "fits" do
        editor = BTreePages.leaf
        cell = Bytes.new(BTreePages::PAGE_SIZE - 8 - 2, 1_u8)
        editor.rebuild_cells([cell])
        BTreePages.content_start(editor).should eq(10_u16)
      end
    end

    context "just past the boundary: one byte more" do
      it "raises" do
        editor = BTreePages.leaf
        expect_raises(Grant::SQLiteEngine::CorruptDatabase) { editor.rebuild_cells([Bytes.new(BTreePages::PAGE_SIZE - 8 - 1, 1_u8)]) }
      end
    end
  end

  describe "#edit" do
    it "drops the cells that leave the page and places the cells that join it" do
      editor = BTreePages.leaf
      list = (0_u8..3_u8).map { |rowid| BTreePages.cell(rowid, 3_u8) }
      run = Grant::SQLiteEngine::CellRun.new
      list[0, 3].each_with_index do |cell, index|
        editor.insert_cell(index, cell)
        run.add(cell, 0_i8, editor.cell_offset(index).to_u16)
      end
      run.add(list[3], -1_i8, 0_u16)
      editor.edit(run, 0_i8, 0_u16, 1_u16, 3_u16, [] of {UInt16, Bytes})
      editor.list_of_cells.should eq(list[1, 3])
    end

    context "at the boundary: a waiting cell takes its place among the page's cells" do
      it "places it at its index" do
        editor = BTreePages.leaf
        first, waiting, last = (0_u8..2_u8).map { |rowid| BTreePages.cell(rowid, 3_u8) }
        run = Grant::SQLiteEngine::CellRun.new
        editor.insert_cell(0, first)
        editor.insert_cell(1, last)
        run.add(first, 0_i8, editor.cell_offset(0).to_u16)
        run.add(waiting, -1_i8, 0_u16)
        run.add(last, 0_i8, editor.cell_offset(1).to_u16)
        editor.edit(run, 0_i8, 0_u16, 0_u16, 3_u16, [{1_u16, waiting}])
        editor.list_of_cells.should eq([first, waiting, last])
      end
    end

    context "just past the boundary: more cells than the page holds" do
      it "raises" do
        editor = BTreePages.leaf
        list = (0_u8..2_u8).map { |rowid| BTreePages.cell(rowid, 248_u8) }
        run = Grant::SQLiteEngine::CellRun.new
        editor.insert_cell(0, list[0])
        run.add(list[0], 0_i8, editor.cell_offset(0).to_u16)
        list[1, 2].each { |cell| run.add(cell, -1_i8, 0_u16) }
        expect_raises(Grant::SQLiteEngine::CorruptDatabase) { editor.edit(run, 0_i8, 0_u16, 0_u16, 3_u16, [] of {UInt16, Bytes}) }
      end
    end
  end

  describe "#copy_node_content_to" do
    it "copies the content at the same offsets and the header to the target's header offset" do
      source = BTreePages.leaf(3_u32)
      list = (0_u8..2_u8).map { |rowid| BTreePages.cell(rowid, 5_u8) }
      list.each_with_index { |cell, index| source.insert_cell(index, cell) }
      bytes = Bytes.new(BTreePages::PAGE_SIZE, 9_u8)
      target = Grant::SQLiteEngine::PageEditor.new(bytes, 1_u32, BTreePages::PAGE_SIZE)
      source.copy_node_content_to(target)
      target.list_of_cells.should eq(list)
      bytes[0, 100].all?(9_u8).should be_true
    end

    context "at the boundary: a source with no cells" do
      it "leaves the target an empty page" do
        target = BTreePages.leaf(4_u32)
        target.insert_cell(0, BTreePages.cell(1_u8, 3_u8))
        BTreePages.leaf(3_u32).copy_node_content_to(target)
        target.cell_count.should eq(0)
      end
    end

    context "at the boundary: an empty 65,536-byte page, whose content start is stored as 0" do
      it "leaves the bytes before the target's header as they were" do
        bytes = Bytes.new(65_536, 9_u8)
        target = Grant::SQLiteEngine::PageEditor.new(bytes, 1_u32, 65_536)
        BTreePages.leaf(3_u32, 65_536).copy_node_content_to(target)
        target.cell_count.should eq(0)
        bytes[0, 100].all?(9_u8).should be_true
      end
    end

    context "just past the boundary: a target smaller than the source's page" do
      it "raises" do
        source = BTreePages.leaf(3_u32)
        source.insert_cell(0, BTreePages.cell(1_u8, 3_u8))
        target = Grant::SQLiteEngine::PageEditor.new(Bytes.new(256), 4_u32, 256)
        expect_raises(IndexError) { source.copy_node_content_to(target) }
      end
    end
  end

  describe "#insert_cell" do
    it "places a cell at the top of the gap" do
      editor = BTreePages.leaf
      editor.insert_cell(0, BTreePages.cell(1_u8, 3_u8)).should be_true
      editor.cell_offset(0).should eq(BTreePages::PAGE_SIZE - 5)
    end

    context "at the boundary: room only once two freeblocks are packed" do
      it "defragments and places the cell" do
        editor = BTreePages.leaf
        list = (0_u8..3_u8).map { |rowid| BTreePages.cell(rowid, 120_u8) }
        list.each_with_index { |cell, index| editor.insert_cell(index, cell).should be_true }
        editor.remove_cell(2)
        editor.remove_cell(0)
        wide = BTreePages.cell(9_u8, 200_u8)
        editor.insert_cell(2, wide).should be_true
        editor.list_of_cells.should eq([list[1], list[3], wide])
        BTreePages.freeblocks(editor).should be_empty
      end
    end

    context "just past the boundary: a cell larger than the free space" do
      it "returns false and changes nothing" do
        editor = BTreePages.leaf
        editor.insert_cell(0, BTreePages.cell(1_u8, 250_u8)).should be_true
        before = editor.data.dup
        editor.insert_cell(1, BTreePages.cell(2_u8, 250_u8)).should be_false
        editor.data.should eq(before)
      end
    end
  end
end

describe Grant::SQLiteEngine::Pager do
  describe "#allocate_page" do
    it "takes the freelist leaf nearest the page asked for, and a leaf freed in this transaction keeps its bytes" do
      BTreePages.memory_database do |database, _file_system|
        database.transaction do |writer|
          pager = writer.pager
          list = (1..6).map { pager.allocate_page }
          list.should eq([3_u32, 4_u32, 5_u32, 6_u32, 7_u32, 8_u32])
          pager.page_for_write(5_u32)[100] = 0xAB_u8
          [3_u32, 8_u32, 5_u32, 6_u32].each { |number| pager.free_page(number) }
          pager.allocate_page(4_u32).should eq(5_u32)
          pager.page_for_write(5_u32)[100].should eq(0xAB_u8)
        end
      end
    end

    it "takes the leaf in a full trunk's last slot when it is the nearest" do
      BTreePages.memory_database do |database, _file_system|
        database.transaction do |writer|
          pager = writer.pager
          # A 4,096-byte trunk lists 1,016 leaves (1,024 slots, 8 kept free).
          list = (1..1_017).map { pager.allocate_page }
          list.each { |number| pager.free_page(number) }
          pager.allocate_page(list.last + 10).should eq(list.last)
        end
      end
    end

    context "at the boundary: two leaves equally near" do
      it "takes the first and moves the last leaf into its slot" do
        BTreePages.memory_database do |database, _file_system|
          database.transaction do |writer|
            pager = writer.pager
            6.times { pager.allocate_page }
            [3_u32, 8_u32, 5_u32, 6_u32].each { |number| pager.free_page(number) }
            pager.allocate_page(7_u32).should eq(8_u32)
            pager.allocate_page.should eq(6_u32)
            pager.allocate_page.should eq(5_u32)
          end
        end
      end
    end

    context "just past the boundary: the first trunk lists no leaf" do
      it "takes the trunk itself, which keeps its bytes" do
        BTreePages.memory_database do |database, _file_system|
          database.transaction do |writer|
            pager = writer.pager
            3.times { pager.allocate_page }
            pager.page_for_write(3_u32)[100] = 0xCD_u8
            pager.free_page(3_u32)
            pager.allocate_page(5_u32).should eq(3_u32)
            pager.page_for_write(3_u32)[100].should_not eq(0_u8)
          end
        end
      end
    end
  end

  describe "#free_page" do
    it "makes the first freed page a trunk, writing only its first 8 bytes" do
      BTreePages.memory_database do |database, _file_system|
        database.transaction do |writer|
          pager = writer.pager
          number = pager.allocate_page
          pager.page_for_write(number).fill(5_u8)
          pager.free_page(number)
          page = pager.page_for_write(number)
          page[0, 8].should eq(Bytes.new(8))
          page[8, 4088].all?(5_u8).should be_true
          IO::ByteFormat::BigEndian.decode(UInt32, pager.page_for_write(1_u32)[32, 4]).should eq(number)
        end
      end
    end

    context "at the boundary: a trunk one leaf short of full" do
      it "adds the page as a leaf" do
        BTreePages.memory_database do |database, _file_system|
          database.transaction do |writer|
            pager = writer.pager
            list = (1..1017).map { pager.allocate_page }
            list.each { |number| pager.free_page(number) }
            IO::ByteFormat::BigEndian.decode(UInt32, pager.page_for_write(1_u32)[32, 4]).should eq(list.first)
            IO::ByteFormat::BigEndian.decode(UInt32, pager.page_for_write(list.first)[4, 4]).should eq(1016_u32)
          end
        end
      end
    end

    context "at the boundary: an overflow chain that names page 2, a table's root" do
      it "frees page 2, as C does" do
        BTreePages.code_after_damage("free_page", BTreePages::ONE_OVERFLOW_PAGE, {508_u16 => Bytes[0, 0, 0, 2]}, "DELETE FROM t WHERE id = 1").should eq(0)
      end
    end

    context "just past the boundary: page 1, or a page past the end of the file" do
      it "leaves the file as it was when an overflow chain names page 1, as C does" do
        BTreePages.code_after_damage("free_page", BTreePages::ONE_OVERFLOW_PAGE, {508_u16 => Bytes[0, 0, 0, 1]}, "DELETE FROM t WHERE id = 1").should eq(11)
      end

      {1_u32, 3_u32}.each do |number|
        it "raises for page #{number} of 2 and frees nothing" do
          BTreePages.memory_database do |database, _file_system|
            database.transaction do |writer|
              expect_raises(Grant::SQLiteEngine::CorruptDatabase, "database disk image is malformed: page #{number}: page #{number} cannot be freed") do
                writer.pager.free_page(number)
              end
              writer.pager.header_field(36).should eq(0)
            end
          end
        end
      end
    end

    context "just past the boundary: a full trunk" do
      it "makes the page the new first trunk" do
        BTreePages.memory_database do |database, _file_system|
          database.transaction do |writer|
            pager = writer.pager
            list = (1..1018).map { pager.allocate_page }
            list.each { |number| pager.free_page(number) }
            IO::ByteFormat::BigEndian.decode(UInt32, pager.page_for_write(1_u32)[32, 4]).should_not eq(list.first)
            IO::ByteFormat::BigEndian.decode(UInt32, pager.page_for_write(list.last)[0, 4]).should eq(list.first)
          end
        end
      end
    end
  end

  describe "#commit" do
    it "leaves a page freed as a leaf in the file as it was (sqlite3PagerDontWrite)" do
      BTreePages.memory_database do |database, file_system|
        database.transaction do |writer|
          2.times { writer.pager.allocate_page }
          writer.pager.page_for_write(4_u32)[50] = 0x11_u8
        end
        database.transaction do |writer|
          writer.pager.page_for_write(4_u32)[50] = 0x22_u8
          writer.pager.free_page(3_u32)
          writer.pager.free_page(4_u32)
        end
        BTreePages.file_page(file_system, 4_u32)[50].should eq(0x11_u8)
      end
    end

    context "at the boundary: the unwritten leaf is the last page" do
      it "still gives the file every page" do
        BTreePages.memory_database do |database, file_system|
          database.transaction do |writer|
            2.times { writer.pager.allocate_page }
            writer.pager.page_for_write(4_u32)[50] = 0x22_u8
            writer.pager.free_page(3_u32)
            writer.pager.free_page(4_u32)
          end
          file_system.open("unit.db").size.should eq(4 * 4096)
        end
      end
    end

    context "just past the boundary: a savepoint open when the leaf is freed" do
      it "writes the page" do
        BTreePages.memory_database do |database, file_system|
          database.transaction do |writer|
            2.times { writer.pager.allocate_page }
            writer.pager.page_for_write(4_u32)[50] = 0x11_u8
          end
          database.transaction do |writer|
            writer.pager.page_for_write(4_u32)[50] = 0x22_u8
            writer.pager.open_savepoint
            writer.pager.free_page(3_u32)
            writer.pager.free_page(4_u32)
            writer.pager.release_savepoint(1)
          end
          BTreePages.file_page(file_system, 4_u32)[50].should_not eq(0x11_u8)
        end
      end
    end
  end

  describe "#rollback_to_savepoint" do
    it "writes a page it restores, though the page was freed unwritten" do
      BTreePages.memory_database do |database, file_system|
        database.transaction do |writer|
          2.times { writer.pager.allocate_page }
          writer.pager.page_for_write(4_u32)[50] = 0x11_u8
        end
        database.transaction do |writer|
          pager = writer.pager
          pager.page_for_write(4_u32)[50] = 0x33_u8
          pager.free_page(3_u32)
          depth = pager.open_savepoint
          pager.uncount_statement
          pager.page_for_write(4_u32)[50] = 0x44_u8
          pager.free_page(4_u32)
          pager.rollback_to_savepoint(depth)
        end
        BTreePages.file_page(file_system, 4_u32)[50].should eq(0x33_u8)
      end
    end

    it "writes a page freed unwritten under the savepoint, though the savepoint never changed it" do
      BTreePages.memory_database do |database, file_system|
        database.transaction do |writer|
          2.times { writer.pager.allocate_page }
          writer.pager.page_for_write(4_u32)[50] = 0x11_u8
        end
        database.transaction do |writer|
          pager = writer.pager
          pager.page_for_write(4_u32)[50] = 0x55_u8
          pager.free_page(3_u32)
          depth = pager.open_savepoint
          pager.uncount_statement
          pager.free_page(4_u32)
          pager.rollback_to_savepoint(depth)
        end
        BTreePages.file_page(file_system, 4_u32)[50].should eq(0x55_u8)
      end
    end

    it_with_the_reference_library "keeps the overflow chain of a row whose delete a rollback undid, end to end, so C reads the row intact" do
      # Sequence 47 of seed 20261123: the write run that found the bug. Its
      # rows go through the engine's write API, and C checks the file
      # (integrity_check, then every row against its own file).
      summary = SQLiteEngineWriteDriver.run(1, 20_261_123_i64, first: 47)
      summary.list_of_failures.should be_empty
      summary.list_of_unexpected.should be_empty
    end

    context "at the boundary: the savepoint opened just before the change" do
      it "puts the page back" do
        BTreePages.memory_database do |database, _file_system|
          database.transaction do |writer|
            pager = writer.pager
            depth = pager.open_savepoint
            pager.page_for_write(2_u32)[200] = 0x44_u8
            pager.rollback_to_savepoint(depth)
            pager.page_for_write(2_u32)[200].should eq(0_u8)
          end
        end
      end
    end

    context "just past the boundary: a depth no savepoint has" do
      it "changes nothing" do
        BTreePages.memory_database do |database, _file_system|
          database.transaction do |writer|
            pager = writer.pager
            depth = pager.open_savepoint
            pager.page_for_write(2_u32)[200] = 0x44_u8
            pager.rollback_to_savepoint(depth + 1)
            pager.page_for_write(2_u32)[200].should_not eq(0_u8)
          end
        end
      end
    end
  end

  describe "#release_savepoint" do
    it "hands the pages freed unwritten to the level around it, so its rollback writes them" do
      BTreePages.memory_database do |database, file_system|
        database.transaction do |writer|
          2.times { writer.pager.allocate_page }
          writer.pager.page_for_write(4_u32)[50] = 0x11_u8
        end
        database.transaction do |writer|
          pager = writer.pager
          pager.page_for_write(4_u32)[50] = 0x66_u8
          pager.free_page(3_u32)
          outer = pager.open_savepoint
          pager.uncount_statement
          inner = pager.open_savepoint
          pager.uncount_statement
          pager.free_page(4_u32)
          pager.release_savepoint(inner)
          pager.rollback_to_savepoint(outer)
        end
        BTreePages.file_page(file_system, 4_u32)[50].should eq(0x66_u8)
      end
    end

    context "at the boundary: the outermost level" do
      it "closes every level, and the freed page stays unwritten" do
        BTreePages.memory_database do |database, file_system|
          database.transaction do |writer|
            2.times { writer.pager.allocate_page }
            writer.pager.page_for_write(4_u32)[50] = 0x11_u8
          end
          database.transaction do |writer|
            pager = writer.pager
            pager.page_for_write(4_u32)[50] = 0x66_u8
            pager.free_page(3_u32)
            depth = pager.open_savepoint
            pager.uncount_statement
            pager.free_page(4_u32)
            pager.release_savepoint(depth)
            pager.savepoint_depth.should eq(0)
          end
          BTreePages.file_page(file_system, 4_u32)[50].should eq(0x11_u8)
        end
      end
    end

    context "just past the boundary: a depth no savepoint has" do
      it "closes nothing" do
        BTreePages.memory_database do |database, _file_system|
          database.transaction do |writer|
            depth = writer.pager.open_savepoint
            writer.pager.release_savepoint(depth + 1)
            writer.pager.savepoint_depth.should_not eq(0)
          end
        end
      end
    end
  end

  describe "#page_for_write" do
    it "writes a page freed unwritten when it is changed again" do
      BTreePages.memory_database do |database, file_system|
        database.transaction do |writer|
          2.times { writer.pager.allocate_page }
        end
        database.transaction do |writer|
          writer.pager.free_page(3_u32)
          writer.pager.page_for_write(4_u32)[50] = 0x22_u8
          writer.pager.free_page(4_u32)
          writer.pager.page_for_write(4_u32)[60] = 0x23_u8
        end
        BTreePages.file_page(file_system, 4_u32)[60].should eq(0x23_u8)
      end
    end

    context "at the boundary: the last page of the file" do
      it "returns its bytes" do
        BTreePages.memory_database do |database, _file_system|
          database.transaction do |writer|
            writer.pager.page_for_write(writer.pager.page_count).size.should eq(4096)
          end
        end
      end
    end

    context "just past the boundary: no write transaction" do
      it "raises" do
        BTreePages.memory_database do |database, _file_system|
          expect_raises(Grant::SQLiteEngine::Error, /no write transaction/) { database.pager.page_for_write(1_u32) }
        end
      end
    end
  end

  describe "#start_change" do
    it "leaves C's bytes after a transaction whose cache spills" do
      script = BTreePages.succeeding(["PRAGMA cache_size = 10", "PRAGMA cache_spill = 1", "BEGIN", BTreePages::SMALL_ROWS % 2000, "COMMIT"])
      BTreePages.differing_pages("spill_inserts", script).should be_empty
    end

    context "at the boundary: a transaction that fits the cache" do
      it "leaves C's bytes" do
        script = BTreePages.succeeding(["PRAGMA cache_size = 10", "PRAGMA cache_spill = 1", "BEGIN", BTreePages::SMALL_ROWS % 20, "COMMIT"])
        BTreePages.differing_pages("spill_none", script).should be_empty
      end
    end

    context "just past the boundary: no write transaction" do
      it "does nothing" do
        BTreePages.memory_database do |database, _file_system|
          database.pager.start_change
          database.pager.in_write_transaction?.should be_false
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Database do
  describe "#write_row" do
    context "with 500 rows in a table with an index" do
      it_with_the_reference_library "inserts index entries before the row, as C does" do
        BTreePages.differing_pages("write_row", BTreePages.succeeding([BTreePages::INDEXED_ROWS % {500, 500}])).should be_empty
      end
    end

    context "at the boundary: a NULL indexed value" do
      it_with_the_reference_library "leaves C's bytes" do
        script = BTreePages.succeeding([BTreePages::INDEXED_ROWS % {300, 300}, "INSERT INTO e VALUES (1000, NULL)"])
        BTreePages.differing_pages("write_row_null", script).should be_empty
      end
    end

    context "just past the boundary: a duplicate in a UNIQUE index" do
      it "fails and leaves C's bytes" do
        script = BTreePages.succeeding(["CREATE TABLE u (id INTEGER PRIMARY KEY, label TEXT)", "CREATE UNIQUE INDEX u_label ON u (label)", "INSERT INTO u VALUES (1, 'a')"])
        script << {"INSERT INTO u VALUES (2, 'a')", 19}
        BTreePages.differing_pages("write_row_unique", script).should be_empty
      end
    end
  end

  describe "#insert" do
    context "with 400 rows" do
      it_with_the_reference_library "writes rows and index entries as C's INSERT does" do
        BTreePages.api_differing_pages("api_insert", 400_i64).should be_empty
      end
    end

    context "at the boundary: one row" do
      it "leaves C's bytes" do
        BTreePages.api_differing_pages("api_insert_one", 1_i64).should be_empty
      end
    end

    context "just past the boundary: a rowid already in the table" do
      it "raises and keeps nothing" do
        BTreePages.memory_database do |database, _file_system|
          database.insert("t", 1_i64, ["a"] of Grant::SQLiteEngine::Value)
          expect_raises(Grant::SQLiteEngine::ConstraintViolation) do
            database.insert("t", 1_i64, ["b"] of Grant::SQLiteEngine::Value)
          end
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#run_write" do
    it "leaves freed leaves unwritten after an autocommit DELETE, as C does without a statement journal" do
      script = BTreePages.succeeding([BTreePages::SMALL_ROWS % 300, "DELETE FROM t WHERE id % 2 = 0"])
      BTreePages.differing_pages("run_write_autocommit", script).should be_empty
    end

    context "at the boundary: the same DELETE inside BEGIN and COMMIT" do
      it "leaves C's bytes" do
        script = BTreePages.succeeding([BTreePages::SMALL_ROWS % 300, "BEGIN", "DELETE FROM t WHERE id % 2 = 0", "COMMIT"])
        BTreePages.differing_pages("run_write_transaction", script).should be_empty
      end
    end

    context "just past the boundary: a statement that fails inside the transaction" do
      it_with_the_reference_library "undoes the statement alone and leaves C's bytes" do
        script = BTreePages.succeeding([BTreePages::UNIQUE_ROWS % 300, "BEGIN", "DELETE FROM u WHERE id % 3 = 0"])
        script << {"UPDATE u SET label = CASE WHEN id = 290 THEN 'label-1' ELSE label || '-moved' END WHERE id > 100", 19}
        script.concat(BTreePages.succeeding(["COMMIT"]))
        BTreePages.differing_pages("run_write_failure", script).should be_empty
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::WriteRun do
  describe "#statement_journal=" do
    context "with a multi-row statement inside a transaction" do
      it_with_the_reference_library "gives a multi-row statement inside a transaction the pages C gives it" do
        script = BTreePages.succeeding([BTreePages::UNIQUE_ROWS % 300, "BEGIN", "DELETE FROM u WHERE id % 2 = 0", "INSERT INTO u SELECT id + 1000, label || '-copy' FROM u", "COMMIT"])
        BTreePages.differing_pages("statement_journal_multi", script).should be_empty
      end
    end

    context "at the boundary: a single-row statement, which needs no statement journal" do
      it_with_the_reference_library "leaves C's bytes" do
        script = BTreePages.succeeding([BTreePages::UNIQUE_ROWS % 300, "BEGIN", "DELETE FROM u WHERE id % 2 = 0", "INSERT INTO u VALUES (5000, 'single')", "COMMIT"])
        BTreePages.differing_pages("statement_journal_single", script).should be_empty
      end
    end

    context "just past the boundary: the multi-row statement fails at its last row" do
      it_with_the_reference_library "is undone alone and leaves C's bytes" do
        script = BTreePages.succeeding([BTreePages::UNIQUE_ROWS % 300, "BEGIN", "DELETE FROM u WHERE id % 2 = 0"])
        script << {"INSERT INTO u SELECT id + 1000, CASE WHEN id = 299 THEN 'label-1' ELSE label || '-copy' END FROM u", 19}
        script.concat(BTreePages.succeeding(["COMMIT"]))
        BTreePages.differing_pages("statement_journal_failure", script).should be_empty
      end
    end
  end
end
