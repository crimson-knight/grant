module Grant::SQLiteEngine::Query
  # Where C codes a new-parent check (sqlite3FkCheck with regNew): the
  # statement itself, one step of a trigger program, or a foreign key
  # action's UPDATE, and whether it is the DO UPDATE of an upsert there.
  # The owner is the trigger or the foreign key (0 for the statement); the
  # variant is the program's conflict policy, -1 for an ON DELETE action,
  # -2 for ON UPDATE; the index is the trigger step.
  alias CheckSite = {UInt64, Int32, UInt32, Bool}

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
    # The programs coded: {trigger or foreign key, conflict policy or action}.
    getter coded = Set({UInt64, Int32}).new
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
    # The statement's own check site.
    TOP_SITE = {0_u64, 0, 0_u32, false}

    # The plan of the statement this run writes for (nil for a write that
    # is no statement of its own, such as DROP TABLE's delete).
    property top_plan : StatementPlan? = nil
    # The check site the rows being written now belong to.
    @check_site : CheckSite = TOP_SITE
    # Worked out at the first new-parent check, when foreign keys are on.
    @set_null_order : SetNullCodingOrder? = nil

    # The check site of step *index* of *trigger*'s program for *override*.
    def self.trigger_site(trigger : TriggerDefinition, override : ConflictAction, index : UInt32) : CheckSite
      {trigger.object_id, override.value, index, false}
    end

    # The check site of the UPDATE of *rule*'s ON UPDATE (or ON DELETE)
    # action.
    def self.action_site(rule : ForeignKeyRule, on_update : Bool) : CheckSite
      {rule.object_id, on_update ? -2 : -1, 0_u32, false}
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

    # The foreign key of *table* whose new parent C does not look up for
    # the rows written now (the upsert's DO UPDATE with *upsert*), or nil.
    def unchecked_new_parent(table : WriteTable, upsert : Bool = false) : ForeignKeyRule?
      site = @check_site
      unchecked_new_parent_at(upsert ? {site[0], site[1], site[2], true} : site, table)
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

    # sqlite3Insert: BEFORE INSERT triggers, the constraint checks (a
    # REPLACE delete, an upsert's DO UPDATE), the new-parent check, then
    # AFTER INSERT triggers.
    def code_insert_order(site : CheckSite, table : WriteTable, override : ConflictAction, codes_replace : Bool,
                          upsert : UpsertPlan?) : Nil
      code_triggers_order(table, SQL::TriggerEvent::Insert, nil, override, before: true)
      code_row_delete_order(table, ConflictAction::Replace, @session.recursive_triggers?) if codes_replace
      upsert.try &.list_of_clauses.each do |clause|
        next unless clause.do_update?
        # sqlite3UpsertDoUpdate codes an UPDATE with OE_Abort.
        code_update_order({site[0], site[1], site[2], true}, table, ConflictAction::Abort, clause.list_of_positions, nil, false)
      end
      note_check_site(site, table)
      code_triggers_order(table, SQL::TriggerEvent::Insert, nil, override, before: false)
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
        code_trigger_order(trigger, table, override)
      end
    end

    # codeRowTrigger: a program not coded yet is linked as the newest, then
    # its body is coded, each step with the program's conflict policy when
    # it has one (codeTriggerProgram's eOrconf, which the step plans hold).
    private def code_trigger_order(trigger : TriggerDefinition, table : WriteTable, override : ConflictAction) : Nil
      order = @set_null_order
      return unless order
      return unless order.coded.add?({trigger.object_id, override.value})
      order.newest_set_null = nil
      program = (@trigger_programs ||= TriggerProgramCache.new).program_for(@session, trigger, table.trigger_target, override)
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
      referencing(table).each do |child, rule, parent_positions|
        next if list_of_changed && !touches?(parent_positions, list_of_changed, table)
        action = on_update ? rule.on_update : rule.on_delete
        next unless action_program?(action)
        site = WriteRun.action_site(rule, on_update)
        next unless order.coded.add?({site[0], site[1]})
        order.newest_set_null = action == "SET NULL" ? rule : nil
        case action
        when "SET NULL", "SET DEFAULT"
          code_update_order(site, child, ConflictAction::Abort, rule.list_of_child_positions, nil, false)
        when "CASCADE"
          if on_update
            code_update_order(site, child, ConflictAction::Abort, rule.list_of_child_positions, nil, false)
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
