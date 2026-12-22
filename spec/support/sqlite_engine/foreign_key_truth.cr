require "../../../src/grant/sqlite_engine"

# Judges the engine's foreign keys by the rows it stores and not by C SQLite,
# which stores some orphans itself (#382): a statement or COMMIT that ends a
# transaction leaves no orphan, and one that is refused would have left one.
# A plain query for rows without a parent and foreign_key_check must both say so.
module ForeignKeyTruth
  alias Session = Grant::SQLiteEngine::Query::Session
  REFUSED = "FOREIGN KEY constraint failed"

  # Runs a script that starts from valid rows in a database in memory; returns
  # what is wrong with the first statement judged wrongly, or nil.
  def self.check(list_of_statements : Array(String)) : String?
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Session.new(Grant::SQLiteEngine::Database.new(pager))
    list_of_statements.each_with_index do |sql, position|
      wrong = fault_of(session, sql)
      return "#{wrong}\nafter the last statement of:\n#{list_of_statements[0..position].map { |line| "  #{line};" }.join('\n')}" if wrong
    end
    nil
  end

  private def self.fault_of(session : Session, sql : String) : String?
    error, _ = step(session, sql)
    if error.nil?
      return if session.in_transaction? || violations(session).empty?
      "stored an orphan: #{violations(session).join(", ")}"
    elsif error == REFUSED
      if sql == "COMMIT"
        found = violations(session)
        step(session, "ROLLBACK")
        return "refused a COMMIT that leaves no orphan" if found.empty?
      elsif valid_when_deferred?(session, sql)
        "refused a statement that leaves no orphan"
      end
    end
  end

  # Runs *sql* again with its checks put off, looks for orphans, and undoes it.
  private def self.valid_when_deferred?(session : Session, sql : String) : Bool
    was_deferred = session.defer_foreign_keys?
    step(session, "SAVEPOINT truth")
    step(session, "PRAGMA defer_foreign_keys = ON")
    error, _ = step(session, sql)
    valid = error.nil? && violations(session).empty?
    step(session, "ROLLBACK TO truth")
    step(session, "RELEASE truth")
    step(session, "PRAGMA defer_foreign_keys = #{was_deferred ? "ON" : "OFF"}")
    valid
  end

  private def self.violations(session : Session) : Array(String)
    error, reported = step(session, "PRAGMA foreign_key_check")
    return [error] if error
    found = list_of_orphans(session)
    return reported if found.size == reported.size
    raise "foreign_key_check reports #{reported.inspect}, but the rows without a parent are #{found.inspect}"
  end

  # The rows whose foreign key, of one column, is not NULL and has no parent,
  # compared with the parent column's collation and type and without its index:
  # the + takes the child column's own type out of the comparison, so the
  # parent's is applied to the value alone.
  private def self.list_of_orphans(session : Session) : Array(String)
    _, list_of_tables = step(session, "SELECT name FROM sqlite_schema WHERE type = 'table'")
    list_of_tables.flat_map do |child|
      _, list_of_keys = step(session, "SELECT \"from\", \"table\", \"to\" FROM pragma_foreign_key_list('#{child}')")
      list_of_keys.flat_map do |key|
        column, parent, parent_column = key.split('|')
        error, rows = step(session, "SELECT '#{child}.#{column}', #{column} FROM #{child} WHERE #{column} IS NOT NULL AND NOT EXISTS " \
                                    "(SELECT 1 FROM #{parent} AS parent NOT INDEXED WHERE parent.#{parent_column} = +#{child}.#{column})")
        error ? raise(error) : rows
      end
    end
  end

  private def self.step(session : Session, sql : String) : {String?, Array(String)}
    rows = [] of String
    query = session.prepare(sql)
    while query.step
      rows << query.row.join('|')
    end
    {nil.as(String?), rows}
  rescue error : Grant::SQLiteEngine::SQLError
    {error.message, rows || [] of String}
  end
end
