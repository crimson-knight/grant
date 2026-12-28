module Grant::SQLiteEngine::Query
  # PRAGMA fullfsync and PRAGMA checkpoint_fullfsync (pragma.html): the
  # two flags of a connection that make its syncs `SyncMode::Full` ones.
  # Both are off by default on every platform, as in upstream's build
  # (`Pager::DEFAULT_CHECKPOINT_FULLFSYNC`). Both read as one row
  # named after the PRAGMA, and act on the main database and every attached
  # one (setAllPagerFlags).
  module DurabilityPragmas
    FULLFSYNC            = "fullfsync"
    CHECKPOINT_FULLFSYNC = "checkpoint_fullfsync"

    # The column names of `PRAGMA name`, or nil for another PRAGMA: a row
    # when the flag is read, none when it is set.
    def self.columns(name : String, value : String?) : Array(String)?
      return unless name == FULLFSYNC || name == CHECKPOINT_FULLFSYNC
      value ? [] of String : [name]
    end

    # Reads the flag *name*, or sets it from *value* and hands both flags
    # to the pagers. Inside a transaction the new value is kept and read
    # back, and reaches the pagers with the next setting made outside one,
    # as in C.
    def self.rows(session : Session, name : String, value : String?) : Array(Array(Value))
      return [[on?(session, name) ? 1_i64 : 0_i64] of Value] unless value
      session.pragma_values[name] = flag?(value) ? 1_i64 : 0_i64
      unless session.in_transaction?
        share_with(session, session.database.pager)
        session.list_of_attached.each { |(_name, database)| share_with(session, database.pager) }
      end
      [] of Array(Value)
    end

    # Hands the session's two flags to *pager* (a database just attached
    # starts with them, as attachFunc passes db->flags).
    def self.share_with(session : Session, pager : Pager) : Nil
      pager.fullfsync = on?(session, FULLFSYNC)
      pager.checkpoint_fullfsync = on?(session, CHECKPOINT_FULLFSYNC)
    end

    # The session's setting of *name*, or the pager's default when the
    # session has not set it.
    private def self.on?(session : Session, name : String) : Bool
      value = session.pragma_values[name]?
      return value == 1_i64 unless value.nil?
      name == CHECKPOINT_FULLFSYNC && Pager::DEFAULT_CHECKPOINT_FULLFSYNC
    end

    # Reads both flags with the same numeric and keyword rules as query_only.
    def self.flag?(text : String) : Bool
      PragmaValue.boolean(text, false)
    end
  end
end
