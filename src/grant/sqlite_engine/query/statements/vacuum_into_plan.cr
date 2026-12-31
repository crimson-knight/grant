module Grant::SQLiteEngine::Query
  # VACUUM [schema] INTO filename (lang_vacuum.html, sqlite3RunVacuum): the
  # named database is copied into a new database file. The filename is any
  # expression without column references, parameters included; the file
  # must be absent or empty. The copy is taken page for page from the
  # current snapshot, in rollback-journal mode whatever the source's mode.
  class VacuumIntoPlan < StatementPlan
    # SQLITE_IOERR, SQLITE_CANTOPEN and SQLITE_NOTADB.
    IO_ERROR_CODE       = 10
    CANNOT_OPEN_CODE    = 14
    NOT_A_DATABASE_CODE = 26

    def initialize(@session : Session, @statement : SQL::Vacuum, @into : SQL::Expression)
      @program = RowProgram.new(@session, RowProgram.columns([@into]), [] of PseudoTable)
      # An unknown schema name is refused when the statement is prepared.
      source_database unless temp?
    end

    # sqlite3Vacuum codes nothing for the temp schema (iDb 1): no
    # filename is read, no file made, nothing refused.
    private def temp? : Bool
      @statement.schema.try(&.value.compare("temp", case_insensitive: true)) == 0
    end

    # The plan of *statement* when it has an INTO clause.
    def self.for(session : Session, statement : SQL::Vacuum) : VacuumIntoPlan?
      into = statement.into
      into ? new(session, statement, into) : nil
    end

    def run(list_of_parameters : Array(Value)) : Array(Array(Value))
      return NO_ROWS if temp?
      row = @program.evaluate(list_of_parameters)
      file = row ? row[0] : nil
      raise SQLError.new("non-text filename") unless file.is_a?(String)
      raise SQLError.new("cannot VACUUM from within a transaction") if @session.in_transaction?
      source = source_database
      # An empty name is a private temporary database, gone when the
      # statement ends; so is the copy held in ":memory:". C still writes
      # it, so PRAGMA query_only refuses it.
      if file.empty? || file == ":memory:"
        @session.begin_write_check
        return NO_ROWS
      end
      write_copy(source.pager, file)
      NO_ROWS
    end

    private def source_database : Database
      schema = @statement.schema
      return @session.database unless schema
      @session.existing_database_named(schema.value) || raise SQLError.new("unknown database #{schema.value}")
    end

    # Opens *file* as C attaches it (a file that is no database is refused
    # there), refuses one that already holds anything, and copies.
    private def write_copy(source : Pager, file : String) : Nil
      # unixFileSize reports a one-byte file as empty, so C writes over it.
      # On macOS FAT the byte stays: without it the file could get another
      # inode, and with that another lock than the connections that have it.
      if File.exists?(file) && File.size(file) == 1
        one_byte = FileSystem.native.open_database(file)
        begin
          one_byte.truncate(0) if one_byte.size == 1
        ensure
          one_byte.close
        end
      end
      target = begin
        Pager.open_read_write(FileSystem.native, file)
      rescue File::Error
        raise SQLError.new("unable to open database: #{file}", CANNOT_OPEN_CODE)
      rescue CorruptDatabase
        raise SQLError.new("file is not a database", NOT_A_DATABASE_CODE)
      end
      begin
        # On macOS FAT a newly opened target has SQLite's one-byte
        # allocation marker. unixFileSize counts it as empty too.
        if target.header.nil? && File.size(file) > 1
          loaded = BusyWait.attempt(@session.database.pager.busy_handler) do
            target.with_read_lock { }
            true
          rescue Busy
            false
          end
          raise SQLError.new("database is locked", SQLError::BUSY) unless loaded
        end
        raise SQLError.new("output file already exists") if File.size(file) > 1
        # C has attached (and so made) the file before its first write is
        # refused.
        @session.begin_write_check
        target.replace_contents_with(source)
        target.leave_wal_mode
      rescue CorruptDatabase
        raise SQLError.new("file is not a database", NOT_A_DATABASE_CODE)
      rescue File::Error
        raise SQLError.new("disk I/O error", IO_ERROR_CODE)
      ensure
        target.close
      end
    end
  end

  # VACUUM [schema] without INTO (sqlite3Vacuum, sqlite3RunVacuum): the
  # engine keeps its files compact as it writes, so there is nothing to
  # rebuild. It answers as C does: an unknown schema is refused when
  # prepared; the temp schema is left alone (C codes nothing for it); any
  # other is refused inside a transaction, and under PRAGMA query_only,
  # where C's rebuild writes.
  class VacuumPlan < StatementPlan
    def initialize(@session : Session, @statement : SQL::Vacuum)
      schema = @statement.schema
      if schema && !@session.schema?(schema.value)
        raise SQLError.new("unknown database #{schema.value}")
      end
      @temp = !schema.nil? && schema.value.compare("temp", case_insensitive: true) == 0
    end

    def run(list_of_parameters : Array(Value)) : Array(Array(Value))
      return NO_ROWS if @temp
      raise SQLError.new("cannot VACUUM from within a transaction") if @session.in_transaction?
      @session.begin_write_check
      NO_ROWS
    end
  end
end
