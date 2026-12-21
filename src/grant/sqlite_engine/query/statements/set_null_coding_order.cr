module Grant::SQLiteEngine::Query
  # What kind of program a new-parent check is coded in.
  enum CheckSiteKind : UInt8
    # The statement itself.
    Statement
    # One step of a trigger program.
    TriggerStep
    # The UPDATE of a foreign key's ON DELETE action.
    OnDeleteAction
    # The UPDATE of a foreign key's ON UPDATE action.
    OnUpdateAction
  end

  # Where C codes a new-parent check (sqlite3FkCheck with regNew): the
  # *kind* of program, its *owner* (the trigger or the foreign key, 0 for
  # the statement), the conflict *policy* a trigger program was coded for,
  # the trigger *step*, and *upsert_constraint*: `WriteRun::NO_UPSERT`, or
  # the constraint an upsert DO UPDATE there was coded for
  # (`WriteRun.upsert_constraint`; C codes one for each constraint the
  # clause takes, sqlite3UpsertDoUpdate).
  record CheckSite, kind : CheckSiteKind, owner : UInt64, policy : ConflictAction, step : UInt32, upsert_constraint : UInt16 do
    # This site, for the DO UPDATE coded for *constraint*.
    def for_upsert(constraint : UInt16) : CheckSite
      copy_with(upsert_constraint: constraint)
    end
  end

  # The trigger programs one statement codes, in the order C codes them,
  # and which foreign key's new-parent check each check site skips
  # (fkey.c isSetNullAction).
  #
  # C decides that skip while it generates code: a site skips the check of
  # a foreign key when the newest trigger program the statement has linked
  # (pTop->pTriggerPrg) is that key's own SET NULL action. A program is
  # linked the first time it is coded (codeRowTrigger, before its body);
  # coding it again reuses it (getRowTrigger) and links nothing. So the
  # skip depends on every program coded before the site: the triggers an
  # UPDATE codes for its column mask, BEFORE triggers, a REPLACE delete's
  # triggers and actions, trigger bodies in turn, and actions' bodies (#155).
  class SetNullCodingOrder
    # The programs coded: {kind, trigger or foreign key, conflict policy}.
    getter coded = Set({CheckSiteKind, UInt64, ConflictAction}).new
    # The foreign key whose SET NULL action is the newest program, or nil
    # when the newest is another program (or none is coded).
    property newest_set_null : ForeignKeyRule? = nil
    # The foreign key each check site does not look up.
    getter skips = {} of CheckSite => ForeignKeyRule
  end

  abstract class StatementPlan
    # Codes this statement as one step of a trigger body at *site*, as C's
    # codeTriggerProgram codes it. A SELECT step codes no program.
    def code_set_null_order(run : WriteRun, site : CheckSite) : Nil
    end
  end

  class WriteRun
    # The last part of a check site that is no upsert's DO UPDATE.
    NO_UPSERT = 0_u16
    # The statement's own check site.
    TOP_SITE = CheckSite.new(CheckSiteKind::Statement, 0_u64, ConflictAction::Default, 0_u32, NO_UPSERT)

    # The plan of the statement this run writes for (nil for a write that
    # is no statement of its own, such as DROP TABLE's delete).
    property top_plan : StatementPlan? = nil
    # The check site the rows being written now belong to.
    @check_site : CheckSite = TOP_SITE
    # Worked out at the first new-parent check, when foreign keys are on.
    @set_null_order : SetNullCodingOrder? = nil

    # The check site of step *index* of *trigger*'s program for *override*.
    def self.trigger_site(trigger : TriggerDefinition, override : ConflictAction, index : UInt32) : CheckSite
      CheckSite.new(CheckSiteKind::TriggerStep, trigger.object_id, override, index, NO_UPSERT)
    end

    # The check site of the UPDATE of *rule*'s ON UPDATE (or ON DELETE)
    # action.
    def self.action_site(rule : ForeignKeyRule, on_update : Bool) : CheckSite
      kind = on_update ? CheckSiteKind::OnUpdateAction : CheckSiteKind::OnDeleteAction
      # fkActionTrigger's program runs with OE_Abort.
      CheckSite.new(kind, rule.object_id, ConflictAction::Abort, 0_u32, NO_UPSERT)
    end

    # Runs the block with the rows it writes at *site*.
    def with_check_site(site : CheckSite, & : ->) : Nil
      saved = @check_site
      @check_site = site
      begin
        yield
      ensure
        @check_site = saved
      end
    end

    # Which constraint of *table* an upsert's DO UPDATE was coded for:
    # 1 for the rowid (or a WITHOUT ROWID table's PRIMARY KEY, *rule*
    # nil), 2 and up for the unique indexes in `list_of_indexes` order.
    def self.upsert_constraint(table : WriteTable, rule : IndexRule?) : UInt16
      return 1_u16 unless rule
      position = table.list_of_indexes.index(&.same?(rule)) || raise Error.new("index rule not of table #{table.name}")
      (position + 2).to_u16
    end

    # The foreign key of *table* whose new parent C does not look up for
    # the rows written now (with *upsert_constraint*, the upsert's DO
    # UPDATE coded for that constraint), or nil.
    def unchecked_new_parent(table : WriteTable, upsert_constraint : UInt16 = NO_UPSERT) : ForeignKeyRule?
      site = @check_site
      unchecked_new_parent_at(site.for_upsert(upsert_constraint), table)
    end

    # The foreign key of *table* whose new parent C does not look up for
    # rows written at *site*, or nil.
    def unchecked_new_parent_at(site : CheckSite, table : WriteTable) : ForeignKeyRule?
      return unless foreign_keys?
      order = @set_null_order || coding_order
      rule = order.skips[site]?
      return unless rule
      rule if table.list_of_foreign_keys.any? { |candidate| WriteRun.same_rule?(candidate, rule) }
    end

    private def coding_order : SetNullCodingOrder
      order = SetNullCodingOrder.new
      @set_null_order = order
      @top_plan.try(&.code_set_null_order(self, TOP_SITE))
      order
    end

    # sqlite3Insert: BEFORE INSERT triggers, the constraint checks (each
    # REPLACE delete and upsert DO UPDATE in C's order), the new-parent
    # check, then AFTER INSERT triggers. *codes_rowid_check* is C's pkChng:
    # the INSERT gives the rowid.
    def code_insert_order(site : CheckSite, table : WriteTable, override : ConflictAction, codes_rowid_check : Bool,
                          upsert : UpsertPlan?) : Nil
      code_triggers_order(table, SQL::TriggerEvent::Insert, nil, override, before: true)
      code_constraint_checks_order(site, table, override, codes_rowid_check, upsert)
      note_check_site(site, table)
      code_triggers_order(table, SQL::TriggerEvent::Insert, nil, override, before: false)
    end

    # The INSTEAD OF triggers a write of a view codes (sqlite3Insert,
    # sqlite3Update and sqlite3DeleteFrom on a view code them as BEFORE
    # triggers), in list order, with the statement's *override*.
    def code_view_write_order(list_of_triggers : Array(TriggerDefinition), target : TriggerTarget, event : SQL::TriggerEvent,
                              list_of_changed_names : Array(String)?, override : ConflictAction) : Nil
      return if @silent || @triggers_disabled
      list_of_triggers.each do |trigger|
        next unless trigger.event == event && trigger.fires_for?(list_of_changed_names)
        code_trigger_order(trigger, target, override)
      end
    end

    # sqlite3GenerateConstraintChecks codes (A) the rowid check, then each
    # unique index in its iterator's order: the indexes upsert clauses
    # target first (in clause order), then the rest in list order, which
    # puts REPLACE indexes last (sqlite3CreateIndex). A constraint an upsert
    # clause takes codes its DO UPDATE (sqlite3UpsertDoUpdate, an UPDATE with
    # OE_Abort) or nothing for DO NOTHING; otherwise a REPLACE codes the
    # conflicting row's delete. The run may defer the rowid check
    # (ipkTop, upsertIpkDelay), but C codes it first.
    private def code_constraint_checks_order(site : CheckSite, table : WriteTable, override : ConflictAction,
                                             codes_rowid_check : Bool, upsert : UpsertPlan?) : Nil
      if codes_rowid_check && !table.without_rowid?
        code_conflict_order(site, table, override, table.rowid_conflict, upsert.try(&.clause_for_rowid), nil)
      end
      ordered = upsert ? upsert.list_of_rules_in_check_order(table) : table.list_of_rules_in_check_order
      ordered.each do |rule|
        if rule
          next unless rule.unique?
          code_conflict_order(site, table, override, rule.conflict, upsert.try(&.clause_for(rule)), rule)
        else
          code_conflict_order(site, table, override, table.primary_key_conflict, upsert.try(&.clause_for_rowid), nil)
        end
      end
    end

    # What one constraint check codes: the DO UPDATE of *clause*, or the
    # REPLACE delete when the constraint resolves to REPLACE.
    private def code_conflict_order(site : CheckSite, table : WriteTable, override : ConflictAction, conflict : ConflictAction,
                                    clause : UpsertClause?, rule : IndexRule?) : Nil
      if clause
        return unless clause.do_update?
        upsert_site = site.for_upsert(WriteRun.upsert_constraint(table, rule))
        code_update_order(upsert_site, table, ConflictAction::Abort, clause.list_of_positions, nil, false)
      elsif (override.default? ? conflict : override).replace?
        code_row_delete_order(table, ConflictAction::Replace, @session.recursive_triggers?)
      end
    end

    # sqlite3Update: the UPDATE triggers its column mask codes (BEFORE and
    # AFTER, in list order), a REPLACE delete, the new-parent check, then
    # the ON UPDATE actions.
    def code_update_order(site : CheckSite, table : WriteTable, override : ConflictAction, list_of_changed : Array(Int32),
                          list_of_changed_names : Array(String)?, codes_replace : Bool) : Nil
      names = list_of_changed_names || list_of_changed.map do |position|
        position < 0 ? "rowid" : table.list_of_columns[position].column_name
      end
      code_triggers_order(table, SQL::TriggerEvent::Update, names, override, before: nil)
      code_row_delete_order(table, ConflictAction::Replace, @session.recursive_triggers?) if codes_replace
      note_check_site(site, table)
      code_actions_order(table, list_of_changed)
    end

    # sqlite3DeleteFrom: sqlite3GenerateRowDelete with OE_Default.
    def code_delete_order(table : WriteTable) : Nil
      code_row_delete_order(table, ConflictAction::Default, true)
    end

    # sqlite3GenerateRowDelete: the DELETE triggers its column mask codes,
    # then the ON DELETE actions. A REPLACE delete codes the triggers only
    # with recursive_triggers on.
    private def code_row_delete_order(table : WriteTable, override : ConflictAction, with_triggers : Bool) : Nil
      code_triggers_order(table, SQL::TriggerEvent::Delete, nil, override, before: nil) if with_triggers
      code_actions_order(table, nil)
    end

    # The triggers of *table* for *event* (at the time *before* names, nil
    # for both) whose UPDATE OF columns *names* touches, in list order.
    private def code_triggers_order(table : WriteTable, event : SQL::TriggerEvent, names : Array(String)?,
                                    override : ConflictAction, before : Bool?) : Nil
      return if @silent || @triggers_disabled
      table.list_of_triggers(@session).each do |trigger|
        next unless trigger.event == event && (before.nil? || trigger.before? == before) && trigger.fires_for?(names)
        code_trigger_order(trigger, table.trigger_target, override)
      end
    end

    # codeRowTrigger: a program not coded yet is linked as the newest, then
    # its body is coded, each step with the program's conflict policy when
    # it has one (codeTriggerProgram's eOrconf, which the step plans hold).
    private def code_trigger_order(trigger : TriggerDefinition, target : TriggerTarget, override : ConflictAction) : Nil
      order = @set_null_order
      return unless order
      return unless order.coded.add?({CheckSiteKind::TriggerStep, trigger.object_id, override})
      order.newest_set_null = nil
      program = (@trigger_programs ||= TriggerProgramCache.new).program_for(@session, trigger, target, override)
      program.list_of_steps.each_with_index do |step, index|
        step.code_set_null_order(self, WriteRun.trigger_site(trigger, override, index.to_u32))
      end
    end

    # sqlite3FkActions: the action program of each foreign key that names
    # *table* (newest key first), for a DELETE (*list_of_changed* nil) or
    # an UPDATE of a parent key. fkActionTrigger's body is an UPDATE of the
    # child (SET NULL, SET DEFAULT, CASCADE on update), a DELETE (CASCADE on
    # delete) or a SELECT (RESTRICT); the program runs with OE_Abort.
    private def code_actions_order(table : WriteTable, list_of_changed : Array(Int32)?) : Nil
      order = @set_null_order
      return unless order
      on_update = !list_of_changed.nil?
      referencing(table, list_of_changed).each do |child, rule, lookup|
        next if list_of_changed && !touches?(lookup.list_of_parent_positions, list_of_changed, table)
        action = on_update ? rule.on_update : rule.on_delete
        next unless action_program?(action)
        site = WriteRun.action_site(rule, on_update)
        next unless order.coded.add?({site.kind, site.owner, site.policy})
        order.newest_set_null = action == "SET NULL" ? rule : nil
        case action
        when "SET NULL", "SET DEFAULT"
          code_update_order(site, child, ConflictAction::Abort, lookup.list_of_child_positions, nil, false)
        when "CASCADE"
          if on_update
            code_update_order(site, child, ConflictAction::Abort, lookup.list_of_child_positions, nil, false)
          else
            code_row_delete_order(child, ConflictAction::Default, true)
          end
        end
      end
    end

    # Records the skip of the new-parent check at *site* on *table*: the
    # newest program is the SET NULL action of one of *table*'s keys.
    private def note_check_site(site : CheckSite, table : WriteTable) : Nil
      order = @set_null_order
      rule = order.try(&.newest_set_null)
      return unless order && rule
      order.skips[site] = rule if table.list_of_foreign_keys.any? { |candidate| WriteRun.same_rule?(candidate, rule) }
    end
  end
end
