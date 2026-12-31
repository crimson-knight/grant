module Grant::SQLiteEngine::Query
  # What changes a row, which decides whether the row fires its triggers. This
  # is the one place that says which triggers a DROP TABLE fires: with foreign
  # keys on, it deletes the rows of its table, so that the ON DELETE actions of
  # the tables that refer to them run (sqlite3FkDropTable).
  #
  # 1. A row that DROP TABLE deletes itself fires no trigger.
  # 2. A row that a foreign key action, or a step of a trigger, changes for it
  #    fires its triggers.
  # 3. Every trigger that such a row can fire compiles before the first row
  #    goes, whether or not there is a row. One that does not compile refuses
  #    the DROP, and the rows, changes() and total_changes() stay as they were.
  #
  # The work of a DROP starts with `DropTable`. A row it deletes leads to a
  # `ForeignKeyAction`, and a row that an action or a trigger step changes leads
  # to either of the two. `WriteRun` fires the triggers by `#fires_triggers?`,
  # and `ForeignKeyPreparation` compiles them by it.
  enum RowWriter : UInt8
    # An INSERT, UPDATE or DELETE of its own.
    Statement
    # DROP TABLE, for the rows of the table it drops.
    DropTable
    # ON DELETE or ON UPDATE CASCADE, SET NULL or SET DEFAULT.
    ForeignKeyAction
    # An INSERT, UPDATE or DELETE in the body of a trigger.
    TriggerStep

    # Whether the rows it changes fire their triggers.
    def fires_triggers? : Bool
      !drop_table?
    end
  end
end
