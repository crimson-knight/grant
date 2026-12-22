require "log"

module Grant::SQLiteEngine
  # How the entries of an index are read and written (#455).
  enum IndexReading : UInt8
    # As C reads the CREATE INDEX.
    Current
    # As Grant 0.27.0 through 0.32.1 read it: `(email COLLATE NOCASE)` is the
    # column sorted by BINARY (so in 0.32.2 as well), and `'email'` is that
    # word in every entry.
    Earlier
    # The entries fit neither, for example after C or Grant 0.32.2 added to an
    # index of an earlier release; or they fit both, and what would tell them
    # apart cannot be computed. Nothing reads such an index or changes it.
    Mixed
  end

  # A statement has to change an index whose entries fit no reading.
  class MixedIndexEntries < Error
    getter entry : SchemaEntry

    def initialize(@entry : SchemaEntry)
      super("index #{@entry.object_name} of #{@entry.table_name} may hold entries of an earlier Grant release beside others, " \
            "so its order is not known: run REINDEX \"#{@entry.object_name.gsub('"', "\"\"")}\". " \
            "An index created again with the column outside parentheses and single quotes is never in doubt")
    end
  end

  # The indexes of one database file that this process found to be as C
  # writes them, shared by its connections to the file: a connection reads
  # such an index to its end once. The entry goes when the last connection
  # closes, so another file at the same path is read again.
  class IndexesKnownCurrent
    # An index as found: the schema cookie, its root page, its CREATE INDEX
    # and its table's CREATE TABLE.
    alias Key = {UInt32, UInt32, String, String?}

    @@by_path = {} of String => IndexesKnownCurrent
    @@lock = Mutex.new
    # Counts what was found, so a connection tells what was found before its
    # snapshot from what may only hold in a later one.
    @@clock = Atomic(UInt64).new(0_u64)

    def self.now : UInt64
      @@clock.get
    end

    # What is known of the file at *path*, for one more connection; nil for
    # a database in memory (an empty *path*).
    # collar: none, a lookup without bounds; index_readings_spec.cr covers it through two connections
    def self.join(path : String) : IndexesKnownCurrent?
      information = path.empty? ? nil : File.info?(path)
      return unless information
      @@lock.synchronize do
        known = @@by_path[path]?
        # Another file may have taken the path while the first is still open.
        known = @@by_path[path] = new(information) unless known && known.information.same_file?(information)
        known.connection_count += 1_u32
        known
      end
    end

    protected getter information : File::Info
    protected property connection_count = 0_u32
    @found_at = {} of Key => UInt64
    @found_lock = Mutex.new

    def initialize(@information : File::Info)
    end

    # A connection closed.
    # collar: none, it has one path; index_readings_spec.cr covers it through a file that is replaced
    def leave : Nil
      @@lock.synchronize do
        @connection_count -= 1_u32 if @connection_count > 0
        @@by_path.reject! { |_, known| known.same?(self) } if @connection_count == 0
      end
    end

    # Whether the index was found current before *moment*.
    def found_before?(key : Key, moment : UInt64) : Bool
      found_at = @found_lock.synchronize { @found_at[key]? }
      !found_at.nil? && found_at <= moment
    end

    def add(key : Key) : Nil
      @found_lock.synchronize { @found_at[key] = @@clock.add(1_u64) + 1_u64 }
    end
  end

  # Which reading each index of a database needs (`IndexReading`).
  #
  # Only an index of a form an earlier release read otherwise is looked at:
  # when its table is first used, its entries are read once, and nothing is
  # written. Entries that are out of order for C (or hold the word of a term
  # in single quotes where the row holds something else) and in order for the
  # earlier release show that release's work. Such an index is then used by the
  # earlier rule until a REINDEX; entries that fit both count as C's.
  #
  # Two of the entries prove the finding. While both are in the index, in that
  # order, no other connection has rebuilt it: `verify` looks before each
  # statement that writes, and after another connection's commit. An index
  # found to be C's stays so until the schema changes, since Grant never
  # writes an earlier order into it.
  class IndexReadings
    Log = ::Log.for("grant.sqlite_engine")

    # What shows that an index is an earlier release's. *second* sorts before
    # *first* for C, or repeats its key in a UNIQUE index; without it, *first*
    # alone does: it holds the word of the term at *word_term*, or a column
    # twice.
    record Proof, first : Array(Value), second : Array(Value)?, word_term : Int32?

    # *rollback_count* is the pager's when the finding holds only inside the
    # open transaction (nil: it holds whatever that does).
    private record Finding, cookie : UInt32, reading : IndexReading, proof : Proof?, rollback_count : UInt64?

    @epoch = 0_u32
    # The findings that survive a rollback, and those of the open transaction,
    # by the index's name.
    @lasting = {} of String => Finding
    @in_transaction = {} of String => Finding
    @known_current : IndexesKnownCurrent? = nil
    @read_started_at = 0_u64

    @@warned = Set({String, String}).new
    @@warned_lock = Mutex.new

    def initialize(@database : Database)
    end

    private def pager : Pager
      @database.pager
    end

    # Goes up whenever a finding changes, so what was compiled under the
    # earlier one is compiled again.
    # collar: none, a counter without bounds; index_readings_spec.cr covers it through prepared statements
    def epoch : UInt32
      forget_rolled_back unless @in_transaction.empty?
      @epoch
    end

    # A read of the file begins: what other connections find from here on may
    # be true only of a later snapshot.
    def note_read_start : Nil
      @read_started_at = IndexesKnownCurrent.now
    end

    # The connection closes.
    def leave : Nil
      @known_current.try(&.leave)
      @known_current = nil
    end

    # How the entries of *entry*, an index of *table*, are to be read.
    # collar: none, three answers without bounds; index_readings_spec.cr covers each
    def reading_of(entry : SchemaEntry, table : TableDefinition) : IndexReading
      sql = entry.sql
      return IndexReading::Current unless sql && IndexReadings.read_otherwise_before?(sql, table)
      if finding = finding_of(entry.object_name)
        return finding.reading
      end
      find(entry, table).reading
    end

    # Whether an earlier release read a term of the CREATE INDEX *sql* as
    # something else than the column C reads.
    # collar: none, a yes or no without bounds; index_readings_spec.cr covers both
    def self.read_otherwise_before?(sql : String, table : TableDefinition) : Bool
      return false unless sql.includes?('\'') || TextScan.contains_ignoring_case?(sql, "collate")
      earlier = IndexDefinition.parse(sql, IndexReading::Earlier).list_of_key_terms
      IndexDefinition.parse(sql).list_of_key_terms.zip(earlier).any? do |term, earlier_term|
        name = term.column_name
        name && earlier_term.column_name.nil? && !table.column_index(name).nil?
      end
    end

    # Looks whether each index of an earlier release still is one, by its two
    # entries, and finds the reading of any other again. The caller holds the
    # read lock, or the write lock before it writes; *nothing_written* says
    # that the transaction has changed nothing yet, so what is found here
    # stays true when it is rolled back.
    # collar: none, it goes through a list; index_readings_spec.cr covers it through two connections
    def verify(nothing_written : Bool = false) : Nil
      forget_rolled_back unless @in_transaction.empty?
      return if @lasting.none? { |_, finding| finding.reading.earlier? } && @in_transaction.none? { |_, finding| finding.reading.earlier? }
      pager.with_read_lock { verify_each(nothing_written) }
    rescue Busy
      # Another connection writes to this attached file. The statement that
      # uses it waits for its lock and looks then.
    end

    # collar: none, #verify reaches it; index_readings_spec.cr covers it there
    private def verify_each(nothing_written : Bool) : Nil
      (@lasting.keys | @in_transaction.keys).each do |name|
        finding = @in_transaction[name]? || @lasting[name]?
        next unless finding && finding.reading.earlier?
        next forget(name) unless finding.cookie == cookie
        next unless found = @database.index_and_table(name)
        entry, table = found
        proof = finding.proof
        next if proof && stands?(proof, entry, table)
        @nothing_written = nothing_written
        # One of the two entries is gone, as with each DELETE of rows in
        # order: another proof is usually beside it.
        if proof && (another = another_proof(proof, entry, table))
          record(entry, IndexReading::Earlier, another)
        else
          find(entry, table)
        end
      end
    ensure
      @nothing_written = false
    end

    @nothing_written = false

    # The schema changed since the index *name* was looked at, so another
    # connection may have rebuilt it: what was compiled for the earlier order
    # is compiled again, which finds the reading anew.
    # collar: none, it drops one finding; index_readings_spec.cr covers it through an attached file
    private def forget(name : String) : Nil
      @in_transaction.delete(name)
      @lasting.delete(name)
      @epoch &+= 1_u32
      @database.forget_layouts
    end

    # Reads the index of *error* again, which another connection may have
    # rebuilt. True when it can be used now; a damaged page raises.
    # collar: none, a yes or no without bounds; index_readings_spec.cr covers both
    def settled?(error : MixedIndexEntries) : Bool
      found = @database.index_and_table(error.entry.object_name) || return true
      entry, table = found
      reading, proof = pager.with_read_lock { examine(entry, table) }
      record(entry, reading, proof)
      !reading.mixed?
    end

    # The index *entry* is written anew by the caller, as C writes it.
    # collar: none, it notes one finding; index_readings_spec.cr covers it through REINDEX
    def record_current(entry : SchemaEntry) : Nil
      record(entry, IndexReading::Current, nil)
    end

    private def cookie : UInt32
      @database.header.try(&.schema_cookie) || 0_u32
    end

    private def finding_of(name : String) : Finding?
      forget_rolled_back unless @in_transaction.empty?
      finding = @in_transaction[name]?
      return finding if finding && finding.cookie == cookie
      finding = @lasting[name]?
      finding if finding && finding.cookie == cookie
    end

    # A rollback, also of one statement, may have brought the entries back
    # that a finding of the transaction followed from.
    private def forget_rolled_back : Nil
      count = pager.rollback_count
      before = @in_transaction.size
      @in_transaction.reject! { |_, finding| finding.rollback_count != count }
      return if @in_transaction.size == before
      @epoch &+= 1_u32
      @database.forget_layouts
    end

    # Finds the reading of *entry* and remembers it. An index that cannot be
    # read is left alone, and the statement that needs it says why. A statement
    # being compiled holds no lock of an attached file, and in WAL mode a page
    # read without one is the page before the last commits.
    # collar: none, #reading_of and #verify reach it; index_readings_spec.cr covers it there
    private def find(entry : SchemaEntry, table : TableDefinition) : Finding
      pager.with_read_lock { find_locked(entry, table) }
    end

    # collar: none, #find reaches it; index_readings_spec.cr covers it there
    private def find_locked(entry : SchemaEntry, table : TableDefinition) : Finding
      key = {cookie, entry.root_page, entry.sql || "", @database.create_table_sql(entry.table_name)}
      shared = pager.in_write_transaction? ? nil : (@known_current ||= IndexesKnownCurrent.join(@database.file_name))
      return record(entry, IndexReading::Current, nil) if shared && shared.found_before?(key, @read_started_at)
      reading, proof = begin
        examine(entry, table)
      rescue CorruptDatabase | UnsupportedSQL
        {IndexReading::Mixed, nil}
      end
      shared.add(key) if shared && reading.current?
      warn(entry, reading) if reading.earlier? || (reading.mixed? && proof)
      record(entry, reading, proof)
    end

    private def record(entry : SchemaEntry, reading : IndexReading, proof : Proof?) : Finding
      name = entry.object_name
      before = @in_transaction[name]? || @lasting[name]?
      if before && before.reading != reading
        @epoch &+= 1_u32
        @database.forget_layouts
      end
      # What is found in a transaction that changed the index is gone with a
      # rollback. Before any change, it is what the file holds.
      passing = !@nothing_written && pager.in_write_transaction? && (!before.nil? || @database.schema_cookie_written?)
      finding = Finding.new(cookie, reading, proof, passing ? pager.rollback_count : nil)
      if passing
        @in_transaction[name] = finding
      else
        @in_transaction.delete(name)
        @lasting[name] = finding
      end
      finding
    end

    # Once per process for each index.
    private def warn(entry : SchemaEntry, reading : IndexReading) : Nil
      name = entry.object_name
      first = @@warned_lock.synchronize { @@warned.add?({@database.file_name, name}) }
      return unless first
      Log.warn do
        if reading.earlier?
          "Index #{name} of #{entry.table_name} was written by Grant 0.32.2 or earlier, and is used as that release used it. " \
          "Run REINDEX \"#{name}\" to make it as its CREATE INDEX says"
        else
          MixedIndexEntries.new(entry).message
        end
      end
    end

    # Reads every entry once and tells which reading they fit, with what
    # proves an earlier one.
    # collar: none, #find reaches it; index_readings_spec.cr covers it there
    private def examine(entry : SchemaEntry, table : TableDefinition) : {IndexReading, Proof?}
      encoding = @database.text_encoding
      current = IndexLayout.build(entry, table, encoding)
      earlier = IndexLayout.build(entry, table, encoding, IndexReading::Earlier)
      rows = TableLayout.new(@database.schema.entry(entry.table_name), table, [] of IndexLayout, encoding)
      virtual_columns = Query::VirtualColumnsOfTable.new(rows, @database)
      size = entry_size(current, table)
      earlier_size = entry_size(earlier, table)
      proof = nil.as(Proof?)
      fits_earlier = true
      first_values = nil.as(Array(Value)?)
      # The terms whose row value could not be computed, and those that hold
      # more than one value, which is no earlier release's work.
      undecided = Set(Int32).new
      varied = Set(Int32).new
      first_entry = nil.as(Array(Value)?)
      previous = nil.as(Array(Value)?)
      @database.each_index_entry(entry) do |values|
        fits_earlier = false if values.size != earlier_size
        proof ||= Proof.new(values, nil, nil) if values.size != size
        first_entry ||= values
        earlier.list_of_words.each_with_index do |word, term|
          # C refuses a word that is no column.
          next if word.nil? || current.list_of_key_positions[term] == IndexLayout::EXPRESSION
          value = values[term]?
          varied << term if value != first_entry[term]?
          if value != word
            fits_earlier = false
            # One text in every entry can be the word from before a RENAME
            # COLUMN; an index of the column soon holds another value.
            first_values ||= values
            next unless value.is_a?(String) && value == first_values[term]?
          end
          next if proof
          case holds_another_value?(values, term, current, earlier, rows, virtual_columns)
          when true then proof = Proof.new(values, nil, term)
          when nil  then undecided << term
          end
        end
        next if IndexReadings.uncertain_text?(values, encoding)
        if before = previous
          fits_earlier = false unless follows?(earlier, before, values)
          proof ||= Proof.new(before, values, nil) if values.size == size && before.size == size && !follows?(current, before, values)
        end
        previous = values
      end
      return {undecided.subset_of?(varied) ? IndexReading::Current : IndexReading::Mixed, nil} unless proof
      {fits_earlier ? IndexReading::Earlier : IndexReading::Mixed, proof}
    end

    private def entry_size(layout : IndexLayout, table : TableDefinition) : Int32
      layout.key_count + layout.list_of_tail_positions.size + (table.without_rowid? ? 0 : 1)
    end

    # Whether *right* can come after *left* in an index of *layout*.
    private def follows?(layout : IndexLayout, left : Array(Value), right : Array(Value)) : Bool
      layout.comparator.compare(left, right) < 0 && !(layout.unique? && layout.same_index_key?(left, right))
    end

    # Text that C and Grant can order differently, so its place proves
    # nothing: damaged UTF-16 reads as U+FFFD, and at a zero byte C's NOCASE
    # stops comparing.
    def self.uncertain_text?(values : Array(Value), encoding : TextEncoding) : Bool
      values.any? do |value|
        next false unless value.is_a?(String)
        value.to_slice.includes?(0_u8) || (!encoding.utf8? && value.includes?('\uFFFD'))
      end
    end

    # Whether the row of the entry *values* holds something else in the
    # column that the term at *term* names; nil when that is a VIRTUAL column
    # whose value cannot be computed.
    # collar: none, #examine reaches it; index_readings_spec.cr covers it there
    private def holds_another_value?(values : Array(Value), term : Int32, current : IndexLayout, earlier : IndexLayout,
                                     rows : TableLayout, virtual_columns : Query::VirtualColumnsOfTable) : Bool?
      row = if rows.definition.without_rowid?
              key = Array(Value).new(rows.definition.list_of_columns.size, nil)
              earlier.list_of_key_positions.each_with_index { |position, index| key[position] = values[index]? if position >= 0 }
              earlier.list_of_tail_positions.each_with_index { |position, index| key[position] = values[earlier.key_count + index]? }
              @database.row_with_key_of(rows, key)
            else
              rowid = values.last?
              rowid.is_a?(Int64) ? @database.row_at(rows, rowid) : nil
            end
      return false unless row
      position = current.list_of_key_positions[term]
      if rows.definition.list_of_columns[position].generated.virtual?
        return unless virtual_columns.fill(row, rows.definition.without_rowid? ? nil : values.last?.as?(Int64))
      end
      row[position] != values[term]?
    end

    # An entry or two that prove the earlier reading in place of *proof*, of
    # which one is gone: beside the gap, then after it, then from the start.
    # Rows deleted in the index's order so read each entry once in all, not
    # once for each DELETE.
    # collar: none, #verify reaches it; index_readings_spec.cr covers it through DELETEs in both orders
    private def another_proof(proof : Proof, entry : SchemaEntry, table : TableDefinition) : Proof?
      encoding = @database.text_encoding
      current = IndexLayout.build(entry, table, encoding)
      earlier = IndexLayout.build(entry, table, encoding, IndexReading::Earlier)
      rows = TableLayout.new(@database.schema.entry(entry.table_name), table, [] of IndexLayout, encoding)
      virtual_columns = Query::VirtualColumnsOfTable.new(rows, @database)
      cursor = earlier_cursor(entry, earlier)
      gap = proof.first
      previous = nil.as(Array(Value)?)
      if second = proof.second
        if place_of(proof.first, entry, earlier)
          gap = second
          previous = proof.first
        else
          previous = cursor.last_before(proof.first)
        end
      end
      [gap, nil].each do |start|
        found = start ? cursor.seek(start) : cursor.first
        while found
          values = cursor.record
          return Proof.new(values, nil, nil) if values.size != entry_size(current, table)
          earlier.list_of_words.each_with_index do |word, term|
            next if word.nil? || current.list_of_key_positions[term] == IndexLayout::EXPRESSION || values[term]? != word
            return Proof.new(values, nil, term) if holds_another_value?(values, term, current, earlier, rows, virtual_columns)
          end
          unless IndexReadings.uncertain_text?(values, encoding)
            return Proof.new(previous, values, nil) if previous && !follows?(current, previous, values)
            previous = values
          end
          found = cursor.advance
        end
        previous = nil
      end
    rescue CorruptDatabase
      nil
    end

    private def earlier_cursor(entry : SchemaEntry, layout : IndexLayout) : Query::IndexCursor
      columns = layout.comparator.list_of_key_columns
      Query::IndexCursor.new(@database, entry.root_page, Query::IndexOrder.new(columns.map(&.collation), columns.map(&.descending)))
    end

    # Whether the index still holds what *proof* names, in that order.
    # collar: none, #verify reaches it; index_readings_spec.cr covers it there
    private def stands?(proof : Proof, entry : SchemaEntry, table : TableDefinition) : Bool
      encoding = @database.text_encoding
      earlier = IndexLayout.build(entry, table, encoding, IndexReading::Earlier)
      first = place_of(proof.first, entry, earlier) || return false
      if second = proof.second
        place = place_of(second, entry, earlier) || return false
        return IndexReadings.before?(first, place)
      end
      term = proof.word_term || return true
      return false unless earlier.list_of_words[term]?
      current = IndexLayout.build(entry, table, encoding)
      rows = TableLayout.new(@database.schema.entry(entry.table_name), table, [] of IndexLayout, encoding)
      holds_another_value?(proof.first, term, current, earlier, rows, Query::VirtualColumnsOfTable.new(rows, @database)) || false
    rescue CorruptDatabase
      false
    end

    # Where the entry *values* is, as the cell taken on each page from the
    # root, found by the earlier order; nil when it is not there.
    private def place_of(values : Array(Value), entry : SchemaEntry, layout : IndexLayout) : Array(Int32)?
      cursor = earlier_cursor(entry, layout)
      return unless cursor.seek(values)
      found = cursor.record
      return unless found.size == values.size && layout.comparator.compare(found, values) == 0
      cursor.place
    end

    # Whether the entry at *left* comes before the one at *right*. A cell of
    # an interior page comes after the entries of its subtree.
    def self.before?(left : Array(Int32), right : Array(Int32)) : Bool
      left.each_with_index do |cell, depth|
        other = right[depth]? || return true
        return cell < other if cell != other
      end
      false
    end
  end
end
