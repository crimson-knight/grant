module Grant::SQLiteEngine::Query
  # Why C SQLite keeps a statement journal for a write: each place where
  # sqlite3MultiWrite or sqlite3MayAbort marks the statement while C
  # generates its code, once, as a sentence. `JournalCoding` records the
  # reasons that hold for a statement. The statement has a journal when one
  # of them lets it write more than one thing and one lets it fail
  # (`usesStmtJournal = isMultiWrite && mayAbort`).
  enum JournalReason : UInt8
    # What lets the statement write more than one thing (isMultiWrite).
    SeveralRows
    Returning
    OwnTrigger
    ForeignKeyWork
    ViewWrite
    ReplaceRunsPrograms
    ReplaceRemovesEntries
    IndexComputedAfterReplace
    # What lets it fail (mayAbort).
    FunctionCall
    AggregateFunction
    WindowFunction
    RaiseAbort
    LimitCheck
    RowidGiven
    StrictTable
    StrictVirtualColumn
    NotNull
    Check
    KeyTaken
    KeyRecheck
    UpsertThroughOtherKey
    ParentRemoved
    NewReference
    RestrictAction
    ProgramFiresItself
    StepDoesNotCompile
    LateProgramFails

    # Whether the reason lets the statement write more than one thing.
    def writes_more? : Bool
      self <= IndexComputedAfterReplace
    end

    # Whether the reason lets the statement fail while it runs.
    def may_fail? : Bool
      !writes_more?
    end

    # The reason in plain words.
    def sentence : String
      case self
      in .several_rows?                 then "The statement can write several rows."
      in .returning?                    then "RETURNING reads each row the statement wrote."
      in .own_trigger?                  then "The statement fires a trigger of the table it writes."
      in .foreign_key_work?             then "An UPDATE or DELETE touches a column of a foreign key."
      in .view_write?                   then "The statement writes a view through its INSTEAD OF triggers."
      in .replace_runs_programs?        then "A REPLACE deletes a row, and the delete runs a trigger or foreign key work."
      in .replace_removes_entries?      then "A REPLACE by the rowid also removes the old row's index entries."
      in .index_computed_after_replace? then "The entry of an index with a WHERE or an expression is computed after a REPLACE."
      in .function_call?                then "A function is called."
      in .aggregate_function?           then "An aggregate function is computed."
      in .window_function?              then "A window function is computed."
      in .raise_abort?                  then "A trigger holds RAISE(ABORT)."
      in .limit_check?                  then "A LIMIT that is no plain number, or an OFFSET, has to be an integer."
      in .rowid_given?                  then "The statement gives a rowid, which has to be an integer."
      in .strict_table?                 then "The table is STRICT, so every value written has to have its column's type."
      in .strict_virtual_column?        then "A VIRTUAL column of a STRICT table is computed and has to have its type."
      in .not_null?                     then "A NOT NULL column refuses the row."
      in .check?                        then "A CHECK refuses the row."
      in .key_taken?                    then "A key that is taken aborts the statement."
      in .key_recheck?                  then "The keys are looked up again after a REPLACE whose delete ran a trigger or foreign key work."
      in .upsert_through_other_key?     then "An upsert finds a WITHOUT ROWID row through a key that is not its PRIMARY KEY."
      in .parent_removed?               then "A parent goes, and its action leaves the child without one or can be stopped by a trigger."
      in .new_reference?                then "A new reference needs its parent at once."
      in .restrict_action?              then "RESTRICT refuses to change a parent that has children."
      in .program_fires_itself?         then "A trigger or foreign key action sets itself off again, which can nest too deep."
      in .step_does_not_compile?        then "A step of a trigger or an action cannot be compiled."
      in .late_program_fails?           then "A program that is compiled when it fires cannot be compiled."
      end
    end
  end
end
