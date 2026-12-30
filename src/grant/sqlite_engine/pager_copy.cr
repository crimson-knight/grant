module Grant::SQLiteEngine
  class Pager
    # Makes this database a page-for-page copy of *source*, as
    # sqlite3_backup_step run to completion does: every page of the source's
    # snapshot (WAL frames and the pages its open transaction changed
    # included) replaces the page of the same number here, the header fields
    # travel with page 1, and pages past the source's last are dropped. An
    # empty source leaves a new, empty database (sqlite3BtreeNewDb).
    #
    # With *counts_on* the change counter and the schema cookie do not travel:
    # each becomes the one this database had plus 1, as in C
    # (pager_write_changecounter and the end of sqlite3_backup_step). Every
    # connection to this file, in any process, tells by them that its pages and
    # its statements are old, and the source's can be the ones it knows.
    #
    # The copy is one transaction on this database. Raises `Error` while this
    # connection reads or writes it, such as for a statement between two rows
    # (checkReadTransaction in sqlite3_backup_init), `Busy` when
    # another connection holds a lock it needs or *source* has a write
    # transaction open (sqlite3_backup_step's rule), and `ReadOnlyDatabase` for a
    # WAL-mode database whose page size differs from the source's, as C does.
    def replace_contents_with(source : Pager, *, counts_on : Bool = false) : Nil
      raise Error.new("source and destination must be distinct") if same?(source)
      if refusal = CopyPath.conflict(@in_write_transaction || @read_depth > 0)
        raise refusal
      end
      raise Busy.new if source.in_write_transaction?
      source.with_read_lock do
        begin_copy(source)
        if source.page_count == 0
          blank = Pager.open_read_write(MemoryFileSystem.new, ":memory:", page_size: @page_size)
          blank.begin_write
          blank.commit
          copy_pages_of(blank, counts_on)
        else
          copy_pages_of(source, counts_on)
        end
      ensure
        rollback if @in_write_transaction
      end
    end

    # Another restore or VACUUM can change the destination between reads.
    # The write transaction refreshes page 1 and creates it for an empty file.
    private def begin_copy(source : Pager) : Nil
      previous_size = @new_page_size
      begin
        @new_page_size = source.page_size if source.page_count > 0
        begin_write
      ensure
        @new_page_size = previous_size
      end
    end

    private enum CopyPath : UInt8
      WritePages
      RewriteFile

      # Refuses an active destination before attempting to take its writer.
      def self.conflict(active : Bool) : Error?
        Error.new("destination database is in use") if active
      end

      # Chooses from the locked snapshot. A WAL can store only its own page size.
      def self.choose(target : UInt32, source : UInt32, wal : Bool, reading : Bool) : CopyPath | Error
        if refusal = conflict(reading)
          return refusal
        end
        return WritePages if target == source
        return ReadOnlyDatabase.new if wal
        RewriteFile
      end
    end

    private def copy_pages_of(source : Pager, counts_on : Bool) : Nil
      path = CopyPath.choose(current_page_size, source.current_page_size, wal_mode?, @read_depth > 0)
      raise path if path.is_a?(Error)
      if path.rewrite_file?
        rewrite_with_pages_of(source, counts_on)
      else
        write_pages_of(source, counts_on)
      end
      follow_copied_journal_mode
    end

    # The copy between databases of one page size (or into an empty one,
    # which takes the source's): an ordinary write transaction that changes
    # every page, so the rollback journal or the WAL makes it atomic.
    private def write_pages_of(source : Pager, counts_on : Bool) : Nil
      begin
        change_counter, schema_cookie = counters_for_copy(source, counts_on)
        last_page = source.page_count
        skipped_page = lock_byte_page
        (1_u32..last_page).each do |page_number|
          next if page_number == skipped_page
          page_for_write(page_number).copy_from(source.read_page(page_number))
        end
        @page_count = last_page
        page_one = page_for_write(1_u32)
        # The commit adds 1 to it.
        put_u32(page_one, CHANGE_COUNTER_OFFSET, change_counter)
        put_u32(page_one, SCHEMA_COOKIE_OFFSET, schema_cookie)
        mark_file_format(page_one)
        commit
      end
      @cache.reject! { |page_number, _| page_number > @page_count }
      @rightmost_path_hint = nil
      @generation += 1
      drop_pages_past_the_end
    end

    # The change counter that the copy's commit raises by 1, and the schema
    # cookie of the copy. Called under the write lock, before page 1 changes.
    private def counters_for_copy(source : Pager, counts_on : Bool) : {UInt32, UInt32}
      return {header_field(CHANGE_COUNTER_OFFSET), header_field(SCHEMA_COOKIE_OFFSET) &+ 1} if counts_on
      {source.header_field(CHANGE_COUNTER_OFFSET), source.header_field(SCHEMA_COOKIE_OFFSET)}
    end

    # sqlite3_backup_step ends with sqlite3BtreeSetVersion(pDest, 2) for a
    # WAL-mode destination: the copy of a rollback-journal database stays in
    # WAL mode.
    private def mark_file_format(page_one : Bytes) : Nil
      return unless wal_mode?
      page_one[18] = 2_u8
      page_one[19] = 2_u8
    end

    # A rollback-journal database that received the pages of a WAL-mode one
    # now has a header that says WAL; it uses the WAL from here on, as C
    # does at its next transaction (lockBtree).
    private def follow_copied_journal_mode : Nil
      return if wal_mode? || !wal_wanted?
      raise Busy.new unless writer_file.lock(LockLevel::Shared)
      open_log
      load_log_snapshot
    end

    # Shortens the file to the copied size once the copy is committed. The
    # header's page count is already right, so a file left long (another
    # connection is using it) is still a correct database.
    private def drop_pages_past_the_end : Nil
      return if wal_mode?
      file = writer_file
      wanted_size = @page_count.to_i64 * @page_size
      return if file.size <= wanted_size
      return unless file.lock(LockLevel::Shared)
      begin
        if file.lock(LockLevel::Reserved) && file.lock(LockLevel::Exclusive) && !changed_on_disk?(file)
          file.truncate(wanted_size)
          file.sync
        end
      ensure
        file.unlock(@read_depth > 0 ? LockLevel::Shared : LockLevel::None)
      end
    end

    # The copy into a rollback-journal database of another page size: under
    # the EXCLUSIVE lock, a journal of every original page is written and
    # synced, then the file is rewritten at the source's page size and the
    # journal deleted, which is the moment the copy commits. A crash before
    # that leaves a hot journal that restores the original database.
    private def rewrite_with_pages_of(source : Pager, counts_on : Bool) : Nil
      file = writer_file
      file_system = writer_file_system
      journal_path = RollbackJournal.path_for(@path)
      journal_written = false # ameba:disable Lint/UselessAssign (read in the ensure below)
      begin
        raise Busy.new unless file.lock(LockLevel::Exclusive)
        change_counter, schema_cookie = counters_for_copy(source, counts_on)
        skipped_page = lock_byte_page
        list_of_images = [] of {UInt32, Bytes}
        (1_u32..@page_count).each do |page_number|
          list_of_images << {page_number, read_page(page_number).dup} unless page_number == skipped_page
        end
        journal = create_journal_file
        begin
          RollbackJournal.write(journal, @page_size, @original_page_count, list_of_images, Random.rand(UInt32))
        ensure
          journal.close
        end
        journal_written = true # ameba:disable Lint/UselessAssign (read in the ensure below)
        new_page_size = source.page_size
        last_page = source.page_count
        skipped_page = source.lock_byte_page
        (1_u32..last_page).each do |page_number|
          next if page_number == skipped_page
          page = source.read_page(page_number)
          if page_number == 1_u32
            page = page.dup
            counter = change_counter &+ 1
            put_u32(page, CHANGE_COUNTER_OFFSET, counter)
            put_u32(page, PAGE_COUNT_OFFSET, last_page)
            put_u32(page, SCHEMA_COOKIE_OFFSET, schema_cookie)
            put_u32(page, VERSION_VALID_FOR_OFFSET, counter)
            put_u32(page, VERSION_NUMBER_OFFSET, WRITER_VERSION_NUMBER)
          end
          file.write_at((page_number.to_i64 - 1) * new_page_size, page)
        end
        file.truncate(last_page.to_i64 * new_page_size)
        file.sync
        file_system.delete(journal_path)
        journal_written = false
      ensure
        if journal_written
          journal = file_system.open(journal_path)
          begin
            RollbackJournal.play_back(journal, file)
          ensure
            journal.close
          end
          file_system.delete(journal_path)
        end
        @dirty.clear
        @rightmost_path_hint = nil
        begin
          reload
        ensure
          finish_transaction(file)
        end
      end
    end
  end
end
