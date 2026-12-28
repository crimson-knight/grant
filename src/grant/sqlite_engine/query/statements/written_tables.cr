module Grant::SQLiteEngine::Query
  abstract class StatementPlan
    # Whether the plan itself, apart from its triggers, writes rows of *table*.
    def writes_rows_of?(table : TableInfo) : Bool
      false
    end

    # Whether running the plan can write rows of *table*, itself or through
    # a trigger.
    def writer_of?(table : TableInfo) : Bool
      false
    end
  end

  # The table an INSERT, UPDATE or DELETE writes, and those its triggers
  # write, as OP_NoWriter compares them: by database and root page.
  module WrittenTables
    def writes_rows_of?(table : TableInfo) : Bool
      target = @table.table_info
      target.database.same?(table.database) && target.entry.root_page == table.entry.root_page
    end

    def writer_of?(table : TableInfo) : Bool
      writes_rows_of?(table) || @trigger_programs.try(&.writer_of?(table)) || false
    end
  end

  class TriggerProgramCache
    # Whether a step of any program writes rows of *table*. All programs of
    # one statement share this cache, so a recursive trigger needs just one
    # visit, as in sqlite3VdbeOtherWriter.
    def writer_of?(table : TableInfo) : Bool
      @programs.each_value.any?(&.list_of_steps.any?(&.writes_rows_of?(table)))
    end
  end

  class PlanProducer < Producer
    # Whether the statement's plan can write rows of *table*.
    def writer_of?(table : TableInfo) : Bool
      @plan.writer_of?(table)
    end
  end

  class PreparedQuery
    # Whether the statement can write rows of *table*.
    def writer_of?(table : TableInfo) : Bool
      producer = @compiled.producer
      producer.is_a?(PlanProducer) && producer.writer_of?(table)
    end
  end

  class Session
    # OP_NoWriter: a statement that has started and not ended, and writes
    # *table*, refuses the change of that table's schema. The driver takes
    # a finished, reset or finalized query off the list.
    def check_no_other_writer(table : TableInfo) : Nil
      return unless @list_of_open_reads.any?(&.writer_of?(table))
      raise SQLError.new("database table is locked", SQLError::LOCKED)
    end
  end
end
