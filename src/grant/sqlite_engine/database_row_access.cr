module Grant::SQLiteEngine
  # Row-level access for the SQL write statements (`Query::Statements`):
  # they decide what to write and in which order, the way SQLite's INSERT,
  # UPDATE and DELETE code does, and call these to probe constraints and
  # change b-trees. Every method expects an open write transaction.
  class Database
    # The writer's view of *table_name*.
    def write_layout(table_name : String) : TableLayout
      table_layout(table_name)
    end

    # The b-tree writer of the open transaction.
    def tree_writer : BTreeWriter
      btree_writer
    end

    # The values *definition* stores for *values* (declared order): the
    # column affinities applied, or a STRICT table's type checks.
    def stored_values(definition : TableDefinition, values : Array(Value)) : Array(Value)
      stored_row(definition, values)
    end

    # `stored_values` written over *values* itself.
    def store_values!(definition : TableDefinition, values : Array(Value)) : Array(Value)
      stored_row!(definition, values)
    end

    # True when the rowid table holds a row with *rowid*.
    def row_exists?(layout : TableLayout, rowid : Int64) : Bool
      btree_writer.table_contains?(layout.entry.root_page, rowid)
    end

    # The row with *rowid* in declared order, or nil. With *buffer* the
    # record is decoded into it, and a table whose record holds every column
    # in declared order returns *buffer* itself; the caller must be done
    # with the row before it reads the next one into the same buffer.
    def row_at(layout : TableLayout, rowid : Int64, buffer : Array(Value)? = nil) : Array(Value)?
      read_row(layout, rowid, buffer)
    end

    # The row of a WITHOUT ROWID table whose primary key equals the key
    # columns of *values* (declared order), or nil.
    def row_with_key_of(layout : TableLayout, values : Array(Value)) : Array(Value)?
      comparator = layout.comparator || raise Error.new("WITHOUT ROWID table #{layout.table_name} has no key order")
      record = layout.list_of_stored_positions.map { |position| values[position] }
      key_count = layout.list_of_primary_key_positions.size
      found = btree_writer.index_first_at_least(layout.entry.root_page, record, key_count, comparator)
      return unless found && comparator.compare(found, record, key_count) == 0
      stored_row!(layout.definition, layout.row_mapping.map(nil, found))
    end

    # Whether a WITHOUT ROWID table holds a row whose primary key is *key*,
    # one value for each key term. A key column holds no NULL, so a *key*
    # with one matches nothing.
    def primary_key_exists?(layout : TableLayout, key : Array(Value)) : Bool
      comparator = layout.comparator || raise Error.new("WITHOUT ROWID table #{layout.table_name} has no key order")
      return false if key.any?(Nil)
      found = btree_writer.index_first_at_least(layout.entry.root_page, key, key.size, comparator)
      !found.nil? && comparator.compare(found, key, key.size) == 0
    end

    # The existing entry of *index* whose key equals *entry*'s key, or nil.
    # *entry* holds at least the key terms; what follows them is not read.
    # NULLs are distinct, so a key holding one matches nothing.
    def index_entry_matching(index : IndexLayout, entry : Array(Value)) : Array(Value)?
      key_count = index.key_count
      return if (0...key_count).any? { |position| entry[position].nil? }
      existing = btree_writer.index_first_at_least(index.entry.root_page, entry, key_count, index.comparator)
      return unless existing && index.comparator.compare(existing, entry, key_count) == 0
      existing
    end

    # Whether the index holds exactly *entry*: its key and the rowid or
    # primary key after it, as integrity_check's OP_Found compares the
    # whole record (NULL keys included).
    def index_holds?(index : IndexLayout, entry : Array(Value)) : Bool
      existing = btree_writer.index_first_at_least(index.entry.root_page, entry, entry.size, index.comparator)
      !existing.nil? && index.comparator.compare(existing, entry, entry.size) == 0
    end

    # The rowid C would give a new row (OP_NewRowid): one past the largest,
    # or past the largest ever used for AUTOINCREMENT, with *floor* (the
    # largest rowid this statement inserted) taken into account. Raises
    # DatabaseFull when AUTOINCREMENT has used the last rowid so run_write
    # applies the same rollback as for a full pager.
    def next_rowid(layout : TableLayout, floor : Int64? = nil) : Int64
      if layout.definition.autoincrement?
        largest = btree_writer.table_max_rowid(layout.entry.root_page) || 0_i64
        base = Math.max(Math.max(largest, floor || 0_i64), sequence_value(layout.table_name) || 0_i64)
        raise DatabaseFull.new if base == Int64::MAX
        return base + 1
      end
      new_rowid(btree_writer, layout)
    end

    # The sqlite_sequence value of *table_name*, or nil.
    def sequence_of(table_name : String) : Int64?
      sequence_value(table_name)
    end

    # Writes *value* as *table_name*'s sqlite_sequence value, adding the row
    # when the table has none (sqlite3AutoincrementEnd).
    def write_sequence(table_name : String, value : Int64) : Nil
      writer = btree_writer
      entry = find_entry(SEQUENCE_TABLE) || raise CorruptDatabase.new("AUTOINCREMENT table #{table_name} without sqlite_sequence", 1_u32)
      existing = sequence_row(table_name)
      sequence_rowid = existing.try(&.[0]) || (writer.table_max_rowid(entry.root_page) || 0_i64) + 1
      writer.table_insert(entry.root_page, sequence_rowid, RecordEncoder.encode([table_name, value] of Value, text_encoding))
    end

    # Writes the row (declared order, values already stored as the column
    # affinities have them) and its index entries. *rowid* is nil for a
    # WITHOUT ROWID table. An existing row with the same rowid is replaced
    # in the table b-tree; the caller removed its index entries.
    #
    # *list_of_entries* pairs each index that holds the row with its entry.
    # The index entries go in before the row, as sqlite3CompleteInsertion
    # codes OP_IdxInsert ahead of OP_Insert, so pages a split needs come
    # from the freelist (or the end of the file) in C's order. For WITHOUT ROWID,
    # *primary_slot* counts the secondary entries preceding the primary key.
    def write_row(layout : TableLayout, rowid : Int64?, row : Array(Value), list_of_entries : Array({IndexLayout, Array(Value)}),
                  *, primary_slot : UInt32 = 0_u32) : Nil
      write_row(layout, rowid, row, list_of_entries, primary_slot: primary_slot) { }
    end

    # `#write_row` that yields the row's rowid when its index entries are in
    # and the row itself comes next, which is when OP_Insert sets
    # last_insert_rowid(): a row that finds no room still counts there. A
    # WITHOUT ROWID row yields nothing.
    # collar: none, WriteRun alone passes a block; failed_write_outcome_spec.cr covers it at and past its boundary
    def write_row(layout : TableLayout, rowid : Int64?, row : Array(Value), list_of_entries : Array({IndexLayout, Array(Value)}),
                  *, primary_slot : UInt32 = 0_u32, & : Int64 ->) : Nil
      writer = btree_writer
      if rowid
        list_of_entries.each do |index, entry|
          writer.index_insert(index.entry.root_page, entry, index.comparator)
        end
        alias_index = layout.definition.rowid_alias_index
        positions = layout.list_of_stored_positions
        # Encoded into the database's record buffer: the table b-tree
        # copies the record before anything encodes into it again.
        record = RecordEncoder.encode(positions.size, text_encoding, writer_schema_format, @record_buffer) do |index|
          position = positions.unsafe_fetch(index)
          position == alias_index ? nil : row[position]
        end
        yield rowid
        writer.table_insert(layout.entry.root_page, rowid, record)
      else
        comparator = layout.comparator || raise Error.new("WITHOUT ROWID table #{layout.table_name} has no key order")
        write_in_index_order(writer, list_of_entries, primary_slot) do
          writer.index_insert(layout.entry.root_page, layout.list_of_stored_positions.map { |position| row[position] }, comparator)
        end
      end
    end

    # sqlite3CompleteInsertion emits one IdxInsert per participating
    # index, including the table itself for WITHOUT ROWID.
    private def write_in_index_order(writer : BTreeWriter, list_of_entries : Array({IndexLayout, Array(Value)}),
                                     primary_slot : UInt32, & : ->) : Nil
      list_of_entries.each_with_index do |(index, entry), slot|
        yield if slot == primary_slot
        writer.index_insert(index.entry.root_page, entry, index.comparator)
      end
      yield if primary_slot >= list_of_entries.size
    end

    # Writes *row* over the stored row of *layout*'s table with the same
    # *rowid* (nil: the WITHOUT ROWID row with the same primary key), and
    # adds *list_of_entries* to their indexes, as an UPDATE that
    # keeps the row's key does, in `#write_row`'s order (C's
    # sqlite3CompleteInsertion: a rowid table's index entries before its
    # record, a WITHOUT ROWID table's primary key at *primary_slot*).
    # A record of the old size is written over
    # the old one and leaves every page whose bytes do not change clean
    # (`BTreeWriter#table_overwrite`, `BTreeWriter#index_overwrite`).
    def overwrite_row(layout : TableLayout, rowid : Int64?, row : Array(Value),
                      list_of_entries : Array({IndexLayout, Array(Value)}), *, primary_slot : UInt32 = 0_u32) : Nil
      writer = btree_writer
      if rowid
        list_of_entries.each do |index, entry|
          writer.index_insert(index.entry.root_page, entry, index.comparator)
        end
        alias_index = layout.definition.rowid_alias_index
        positions = layout.list_of_stored_positions
        record = RecordEncoder.encode(positions.size, text_encoding, writer_schema_format, @record_buffer) do |index|
          position = positions.unsafe_fetch(index)
          position == alias_index ? nil : row[position]
        end
        unless writer.table_overwrite(layout.entry.root_page, rowid, record)
          raise CorruptDatabase.new("table #{layout.table_name} has no row #{rowid} to update", layout.entry.root_page)
        end
      else
        comparator = layout.comparator || raise Error.new("WITHOUT ROWID table #{layout.table_name} has no key order")
        write_in_index_order(writer, list_of_entries, primary_slot) do
          key = layout.list_of_stored_positions.map { |position| row[position] }
          unless writer.index_overwrite(layout.entry.root_page, key, comparator)
            raise CorruptDatabase.new("table #{layout.table_name} has no row to update", layout.entry.root_page)
          end
        end
      end
    end

    # Removes index entries of a row of *layout*'s table, leaving the row
    # (OP_IdxDelete). *list_of_new_entries* are the ones an UPDATE adds next:
    # an entry with a computed term that is stored with the same bytes
    # already stays, and leaves that list.
    def remove_index_entries(layout : TableLayout, list_of_entries : Array({IndexLayout, Array(Value)}),
                             list_of_new_entries : Array({IndexLayout, Array(Value)})? = nil) : Nil
      writer = btree_writer
      list_of_entries.each do |index, entry|
        unless index.list_of_computed_terms.empty?
          entry = entry_with_computed_terms(index, entry) || entry
          next if list_of_new_entries && keep_stored_entry(index, entry, list_of_new_entries)
        end
        unless writer.index_delete(index.entry.root_page, entry, index.comparator)
          raise CorruptDatabase.new("index #{index.entry.object_name} has no entry for a row of #{layout.table_name}", index.entry.root_page)
        end
      end
    end

    # sqlite3VdbeFindIndexKey: the entry the row has in *index*. Its
    # computed terms may hold another value than *entry*'s, computed now
    # (another SQLite release turned the text into a slightly different
    # number, say), so without an equal entry it is the one whose other
    # fields, the row's key among them, are equal.
    private def entry_with_computed_terms(index : IndexLayout, entry : Array(Value)) : Array(Value)?
      root = index.entry.root_page
      return entry if btree_writer.index_payload(root, entry, index.comparator)
      each_index_btree_record(root) do |stored|
        return stored if index.same_beside_computed_terms?(stored, entry)
      end
    end

    # Whether *list_of_new_entries* has an entry for *index* of the bytes
    # stored for *entry*; it is taken from the list, as nothing is to change.
    private def keep_stored_entry(index : IndexLayout, entry : Array(Value), list_of_new_entries : Array({IndexLayout, Array(Value)})) : Bool
      slot = list_of_new_entries.index { |(other, _key)| other.same?(index) }
      return false unless slot
      record = RecordEncoder.encode(list_of_new_entries[slot][1], text_encoding, writer_schema_format)
      return false unless btree_writer.index_payload(index.entry.root_page, entry, index.comparator) == record
      list_of_new_entries.delete_at(slot)
      true
    end

    # Removes the row (declared order, as stored) and its index entries
    # (*list_of_entries*: each index that holds it with its entry), with
    # *list_of_new_entries* as `#remove_index_entries` takes them.
    def remove_row(layout : TableLayout, rowid : Int64?, row : Array(Value), list_of_entries : Array({IndexLayout, Array(Value)}),
                   list_of_new_entries : Array({IndexLayout, Array(Value)})? = nil) : Nil
      writer = btree_writer
      remove_index_entries(layout, list_of_entries, list_of_new_entries)
      if rowid
        writer.table_delete(layout.entry.root_page, rowid)
      else
        comparator = layout.comparator || raise Error.new("WITHOUT ROWID table #{layout.table_name} has no key order")
        writer.index_delete(layout.entry.root_page, layout.list_of_stored_positions.map { |position| row[position] }, comparator)
      end
    end

    # Adds a schema row as SQLite does (the next rowid of sqlite_schema).
    def add_schema_row(type : String, name : String, table_name : String, root : UInt32, sql : String?) : Nil
      insert_schema_row(btree_writer, type, name, table_name, root, sql)
    end

    # Replaces the sql column (and names) of the schema rows the block
    # changes: it receives each row's values (type, name, tbl_name,
    # rootpage, sql) and returns the new values or nil to keep the row.
    def rewrite_schema_rows(& : Array(Value) -> Array(Value)?) : Nil
      writer = btree_writer
      changes = [] of {Int64, Array(Value)}
      each_table_btree_record(1_u32) do |rowid, record|
        if replacement = yield record
          changes << {rowid, replacement}
        end
      end
      changes.each do |rowid, values|
        writer.table_insert(1_u32, rowid, RecordEncoder.encode(values, text_encoding))
      end
      schema_changed unless changes.empty?
    end

    # Deletes the schema rows the block selects.
    def delete_schema_rows(& : Array(Value) -> Bool) : Nil
      writer = btree_writer
      doomed = [] of Int64
      each_table_btree_record(1_u32) do |rowid, record|
        doomed << rowid if yield record
      end
      doomed.each { |rowid| writer.table_delete(1_u32, rowid) }
      schema_changed unless doomed.empty?
    end

    # Marks the schema as changed: the cookie moves on and cached layouts go.
    def note_schema_change : Nil
      schema_changed
    end

    # Forgets cached table layouts (after a rollback).
    def forget_layouts : Nil
      @table_layouts.clear
      @schema = nil
    end

    # Empties *root* in place (OP_Clear). The root retains its table or
    # index type. The existing *table* keyword remains accepted, but the
    # stored page type decides the leaf flags, as in clearDatabasePage.
    # Returns the number of entries removed.
    def clear_tree(root : UInt32, table : Bool) : UInt64
      btree_writer.clear_tree(root)
    end

    # Writes header field *offset* (user_version, application_id).
    def write_header_field(offset : Int32, value : UInt32) : Nil
      @pager.set_header_field(offset, value)
    end

    # Every collation an index names must exist ("no such collation sequence").
    private def check_collations(definition : IndexDefinition) : Nil
      definition.list_of_key_terms.each do |term|
        if collation = term.collation
          Collation.named(collation)
        end
      end
    end

    # CREATE INDEX inside a write statement: the index is filled from the
    # table's rows (only those a partial index's WHERE accepts) and a
    # UNIQUE index with two equal keys fails with C's message.
    def create_index_from(sql : String, run : Query::WriteRun) : Nil
      statement = CreateStatement.index(sql, run.session.schema_name_of(self))
      name = statement.object_name
      table_name = statement.table_name || raise SchemaError.new("CREATE INDEX names no table")
      table_entry = find_entry(table_name)
      raise SchemaError.new("no such table: main.#{table_name}") unless table_entry && table_entry.table? && table_entry.has_a_btree?
      table = schema.table_definition(table_entry)
      check_collations(IndexDefinition.parse(sql))
      writer = btree_writer
      root = writer.create_tree(table: false)
      insert_schema_row(writer, "index", name, table_entry.object_name, root, statement.stored_sql)
      layout = IndexLayout.build(SchemaEntry.new("index", name, table_entry.object_name, root, statement.stored_sql), table, text_encoding)
      schema_changed
      run.session.reset_schema
      write_table = run.table(table_entry.object_name, run.session.schema_name_of(self))
      rule = write_table.list_of_indexes.find { |candidate| candidate.layout.entry.object_name == name }
      # Expression terms resolve against the table now, as
      # sqlite3ResolveSelfReference does, even when it holds no rows.
      run.check_index_expressions(write_table, rule) if rule
      insert_index_entries(writer, root, layout, unique_message(layout, rule, run), index_entries_of(table, write_table, layout, rule, run))
    end

    # REINDEX of the index *entry* (sqlite3RefillIndex): its entries are
    # computed from the table's rows first, under the connection's
    # settings now (case_sensitive_like changes what a LIKE in its WHERE
    # or expressions gives), then the b-tree is emptied and refilled.
    def rebuild_index(entry : SchemaEntry, run : Query::WriteRun) : Nil
      table_entry = find_entry(entry.table_name) || raise SchemaError.new("no such table: #{entry.table_name}")
      table = schema.table_definition(table_entry)
      write_table = run.table(table_entry.object_name, run.session.schema_name_of(self))
      rule = write_table.list_of_indexes.find { |candidate| candidate.layout.entry.object_name == entry.object_name }
      layout = rule ? rule.layout : IndexLayout.build(entry, table, text_encoding)
      list_of_entries = index_entries_of(table, write_table, layout, rule, run)
      clear_tree(entry.root_page, table: false)
      insert_index_entries(btree_writer, entry.root_page, layout, unique_message(layout, rule, run), list_of_entries)
    end

    # The entry of each row of the table that *layout* holds (a partial
    # index only the rows its WHERE accepts).
    private def index_entries_of(table : TableDefinition, write_table : Query::WriteTable, layout : IndexLayout,
                                 rule : Query::IndexRule?, run : Query::WriteRun) : Array(Array(Value))
      rows = [] of {Int64?, Array(Value)}
      run.cursor_rows(write_table) { |rowid, row| rows << {rowid, row} }
      list_of_entries = [] of Array(Value)
      rows.each do |rowid, row|
        values = stored_row(table, row)
        next if rule && !run.index_includes?(write_table, rule.layout, values, rowid)
        list_of_entries << (rule ? run.index_entry(write_table, rule.layout, values, rowid) : layout.entry_for(values, rowid))
      end
      list_of_entries
    end

    private def unique_message(layout : IndexLayout, rule : Query::IndexRule?, run : Query::WriteRun) : String
      rule ? run.unique_message(rule) : "UNIQUE constraint failed: #{layout.entry.object_name}"
    end

    # Inserts *list_of_entries* into the index b-tree at *root*; a UNIQUE
    # index given two equal keys fails with *unique_message*.
    private def insert_index_entries(writer : BTreeWriter, root : UInt32, layout : IndexLayout, unique_message : String,
                                     list_of_entries : Array(Array(Value))) : Nil
      # sqlite3RefillIndex feeds the bulk cursor in key order, including
      # the rowid or primary-key suffix that breaks ties.
      list_of_entries.sort! { |left, right| layout.comparator.compare(left, right) }
      list_of_entries.each do |entry|
        raise Query::ConstraintError.new(unique_message) if layout.unique? && index_entry_matching(layout, entry)
        writer.index_insert(root, entry, layout.comparator, bulk: true)
      end
    end
  end
end
