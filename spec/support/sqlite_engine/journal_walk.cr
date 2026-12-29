require "./journal_flags"

# The one declaration of the facts that decide whether a write statement has
# a statement journal, and the walk through every combination of them. The
# reasons are the engine's own (`JournalReason`); when each one holds is
# written here a second time, from C SQLite 3.55.0's source and held against
# C itself (journal_walk_spec.cr), so it does not follow the engine's code.
module JournalWalk
  alias Reason = JournalFlags::Query::JournalReason

  # What the statement does. `UpsertRow` is an INSERT of one row whose
  # conflict on the id becomes an UPDATE of `v`; a rowid that SQLite picks
  # itself is new, so such a row has no conflict and no UPDATE.
  enum Kind : UInt8
    InsertRow
    InsertRows
    UpsertRow
    UpdateRow
    UpdateRows
    DeleteRow
    DeleteRows

    def inserts? : Bool
      self <= UpsertRow
    end

    def updates? : Bool
      update_row? || update_rows?
    end

    def deletes? : Bool
      delete_row? || delete_rows?
    end
  end

  # The column an UPDATE sets. An INSERT gives the id only with `Id`.
  enum Target : UInt8
    Value
    Key
    Id
  end

  # The statement's OR clause.
  enum Policy : UInt8
    None
    Abort
    Fail
    Ignore
    Replace
    Rollback

    # A constraint without a policy of its own aborts the statement.
    def aborts? : Bool
      none? || abort?
    end
  end

  enum TableKind : UInt8
    # A rowid and no other key.
    Rowid
    # A rowid and a UNIQUE column.
    RowidAndKey
    WithoutRowid
    Strict
  end

  # The triggers on the table: on each event, or on DELETE alone with
  # recursive_triggers ON, where a REPLACE fires them too.
  enum Trigger : UInt8
    None
    Silent
    CallsAFunction
    OnDelete
  end

  # The one foreign key the table takes part in: `v` refers to a parent, or
  # a child refers to the id with the action named, on DELETE and on UPDATE.
  enum ForeignKey : UInt8
    None
    Child
    DeferredChild
    NoAction
    DeferredNoAction
    Restrict
    DeferredRestrict
    SetDefault
    SetNull
    Cascade
    DeferredCascade

    def in_child? : Bool
      child? || deferred_child?
    end

    def in_parent? : Bool
      self >= NoAction
    end
  end

  # The triggers of the child table, on its DELETE and UPDATE.
  enum ChildTrigger : UInt8
    None
    Silent
    CallsAFunction
  end

  # One thing more that the statement, its table or its triggers hold.
  enum Detail : UInt8
    None
    Returning
    # The statement writes a view through INSTEAD OF triggers.
    View
    # `v` is NOT NULL, or has a CHECK.
    NotNull
    Check
    # An index holds an expression, and the UNIQUE index is newer.
    IndexOnExpression
    # A VIRTUAL column with an index.
    VirtualColumn
    # The statement computes one of these.
    CallsAFunction
    Aggregate
    Window
    Offset
    # What the table's triggers do.
    TriggerRaises
    TriggerFiresItself
    # A step of every trigger writes with a conflict target that is gone, or
    # reads a column that is gone. C refuses such a statement.
    TriggerIsBroken
    TriggerReadsTooMuch
    # The upsert names the UNIQUE column.
    UpsertOnKey

    def in_a_trigger? : Bool
      trigger_raises? || trigger_fires_itself? || in_a_broken_trigger?
    end

    def in_a_broken_trigger? : Bool
      trigger_is_broken? || trigger_reads_too_much?
    end
  end

  # The table a statement writes, with what hangs on it.
  record Schema, table : TableKind, trigger : Trigger, foreign_key : ForeignKey, child_trigger : ChildTrigger, detail : Detail do
    ACTIONS = {
      ForeignKey::NoAction         => "",
      ForeignKey::DeferredNoAction => "DEFERRABLE INITIALLY DEFERRED",
      ForeignKey::Restrict         => "ON DELETE RESTRICT ON UPDATE RESTRICT",
      ForeignKey::DeferredRestrict => "ON DELETE RESTRICT ON UPDATE RESTRICT DEFERRABLE INITIALLY DEFERRED",
      ForeignKey::SetDefault       => "ON DELETE SET DEFAULT ON UPDATE SET DEFAULT",
      ForeignKey::SetNull          => "ON DELETE SET NULL ON UPDATE SET NULL",
      ForeignKey::Cascade          => "ON DELETE CASCADE ON UPDATE CASCADE",
      ForeignKey::DeferredCascade  => "ON DELETE CASCADE ON UPDATE CASCADE DEFERRABLE INITIALLY DEFERRED",
    }

    # The foreign keys a detail is combined with.
    KEYS_BESIDE_A_DETAIL = {ForeignKey::None, ForeignKey::Child, ForeignKey::Cascade}

    # Every combination of a table, its triggers, its foreign key and the
    # child's triggers; then each detail with those of `KEYS_BESIDE_A_DETAIL`.
    def self.all : Array(Schema)
      Detail.values.flat_map do |detail|
        TableKind.values.flat_map do |table|
          Trigger.values.flat_map do |trigger|
            ForeignKey.values.flat_map do |foreign_key|
              list_of_child_triggers = foreign_key.in_parent? ? ChildTrigger.values : [ChildTrigger::None]
              list_of_child_triggers.map { |child_trigger| new(table, trigger, foreign_key, child_trigger, detail) }
            end
          end
        end
      end.select(&.fits_together?)
    end

    def fits_together? : Bool
      return true if detail.none?
      return false unless KEYS_BESIDE_A_DETAIL.includes?(foreign_key) && !child_trigger.calls_a_function?
      case detail
      when .view?                                   then foreign_key.none? && (trigger.silent? || trigger.calls_a_function?)
      when .trigger_raises?, .trigger_fires_itself? then trigger.silent? || trigger.on_delete?
      when .in_a_broken_trigger?                    then !trigger.calls_a_function? && !(trigger.none? && child_trigger.none?)
      when .upsert_on_key?                          then !table.rowid?
      else                                               true
      end
    end

    # Whether C runs a statement on this schema at all.
    def compiles_in_c? : Bool
      !detail.in_a_broken_trigger?
    end

    def list_of_statements : Array(String)
      ["PRAGMA foreign_keys = ON", "PRAGMA recursive_triggers = #{trigger.on_delete? ? "ON" : "OFF"}",
       "CREATE TABLE p (id INTEGER PRIMARY KEY)", create_table] + list_of_objects + child_table + list_of_triggers
    end

    private def create_table : String
      reference = case foreign_key
                  when .child?          then " REFERENCES p(id)"
                  when .deferred_child? then " REFERENCES p(id) DEFERRABLE INITIALLY DEFERRED"
                  else                       ""
                  end
      constraint = case detail
                   when .not_null? then " NOT NULL"
                   when .check?    then " CHECK (v IS NOT 0)"
                   else                 ""
                   end
      type = table.strict? ? " ANY" : ""
      suffix = case table
               when .without_rowid? then " WITHOUT ROWID"
               when .strict?        then " STRICT"
               else                      ""
               end
      unique = table.rowid? || detail.index_on_expression? ? "" : " UNIQUE"
      generated = detail.virtual_column? ? ", w#{type} AS (v) VIRTUAL" : ""
      "CREATE TABLE t (id INTEGER PRIMARY KEY, k#{type}#{unique}, v#{type}#{constraint}#{reference}#{generated})#{suffix}"
    end

    private def list_of_objects : Array(String)
      case detail
      when .index_on_expression?
        list = ["CREATE INDEX t_v ON t (v || 'a')"]
        table.rowid? ? list : list << "CREATE UNIQUE INDEX t_k ON t (k)"
      when .virtual_column? then ["CREATE INDEX t_w ON t (w)"]
      when .view?           then ["CREATE VIEW w AS SELECT id, k, v FROM t"]
      when .trigger_fires_itself?
        ["CREATE TABLE u (x)", "CREATE TRIGGER u_insert AFTER INSERT ON u WHEN new.x > 100 BEGIN INSERT INTO u VALUES (1); END"]
      when .in_a_broken_trigger? then ["CREATE TABLE u (x)"]
      else                            [] of String
      end
    end

    private def child_table : Array(String)
      return [] of String unless action = ACTIONS[foreign_key]?
      list = ["CREATE TABLE c (x REFERENCES t(id) #{action})"]
      return list if child_trigger.none?
      list + {"DELETE", "UPDATE"}.map { |event| "CREATE TRIGGER c_#{event} AFTER #{event} ON c BEGIN #{body(child_trigger.calls_a_function?)}; END" }.to_a
    end

    private def list_of_triggers : Array(String)
      list_of_events = case trigger
                       when .none?      then [] of String
                       when .on_delete? then ["DELETE"]
                       else                  ["INSERT", "UPDATE", "DELETE"]
                       end
      time, name = detail.view? ? {"INSTEAD OF", "w"} : {"AFTER", "t"}
      list_of_events.map { |event| "CREATE TRIGGER t_#{event} #{time} #{event} ON #{name} BEGIN #{body(trigger.calls_a_function?)}; END" }
    end

    private def body(calls_a_function : Bool) : String
      case detail
      when .trigger_raises?         then "SELECT RAISE(ABORT, 'no') WHERE 7 > 8"
      when .trigger_fires_itself?   then "INSERT INTO u VALUES (1)"
      when .trigger_is_broken?      then "INSERT INTO u VALUES (1) ON CONFLICT (gone) DO NOTHING"
      when .trigger_reads_too_much? then "SELECT gone FROM u"
      else                               calls_a_function ? "SELECT abs(1)" : "SELECT 1"
      end
    end
  end

  # One statement on one schema, with the facts the rules speak of.
  record Case, schema : Schema, kind : Kind, target : Target, policy : Policy do
    delegate table, trigger, foreign_key, child_trigger, detail, to: schema

    # Every statement that differs: a DELETE has no OR clause and sets no
    # column, and an INSERT gives the id or not.
    def self.all(schema : Schema) : Array(Case)
      list_of_kinds = Kind.values
      list_of_kinds = [Kind::UpsertRow] if schema.detail.upsert_on_key?
      # C has no upsert into a view.
      list_of_kinds.delete(Kind::UpsertRow) if schema.detail.view?
      list_of_kinds.flat_map do |kind|
        list_of_targets = kind.updates? ? Target.values : [Target::Value, Target::Id]
        next [new(schema, kind, Target::Value, Policy::None)] if kind.deletes?
        list_of_targets.flat_map { |target| Policy.values.map { |policy| new(schema, kind, target, policy) } }
      end
    end

    # What a detail makes the statement compute.
    VALUES = {
      Detail::CallsAFunction => "abs(7)",
      Detail::Aggregate      => "(SELECT max(7))",
      Detail::Window         => "(SELECT row_number() OVER ())",
      Detail::Offset         => "(SELECT 7 LIMIT 1 OFFSET 0)",
    }

    # The statement, which computes a value past C's limit when it runs.
    def statement : String
      policy_words = policy.none? ? "" : " OR #{policy.to_s.upcase}"
      long = JournalFlags::TOO_LONG
      name = detail.view? ? "w" : "t"
      value = VALUES[detail]?
      names, values = target.id? ? {"id, k, v", "7, #{value || 7}, #{long}"} : {"k, v", "#{value || 7}, #{long}"}
      where = "WHERE id #{kind.update_row? || kind.delete_row? ? "=" : ">"} 1 AND #{long} = v || 'y'"
      where += " AND #{value} > 0" if value
      returning = detail.returning? ? " RETURNING id" : ""
      case kind
      in .insert_row?  then "INSERT#{policy_words} INTO #{name} (#{names}) VALUES (#{values})#{returning}"
      in .insert_rows? then "INSERT#{policy_words} INTO #{name} (#{names}) SELECT #{values}#{returning}"
      in .upsert_row?
        "INSERT#{policy_words} INTO #{name} (#{names}) VALUES (#{values}) ON CONFLICT (#{takes_the_key? ? "k" : "id"}) DO UPDATE SET v = excluded.v#{returning}"
      in .update_row?, .update_rows? then "UPDATE#{policy_words} #{name} SET #{column} = 7 #{where}#{returning}"
      in .delete_row?, .delete_rows? then "DELETE FROM #{name} #{where}#{returning}"
      end
    end

    def to_s(io : IO) : Nil
      io << statement.gsub(JournalFlags::TOO_LONG, "long") << " with " << schema.list_of_statements.skip(3).join("; ")
      io << " (recursive_triggers ON)" if trigger.on_delete?
    end

    private def column : String
      {Target::Value => "v", Target::Key => "k", Target::Id => "id"}[target]
    end

    # -------------------------------------------------------------- facts

    # What the statement does to the table itself; a write of a view does
    # none of it.
    def inserts? : Bool
      kind.inserts? && !detail.view?
    end

    def updates? : Bool
      kind.updates? && !detail.view?
    end

    def deletes? : Bool
      kind.deletes? && !detail.view?
    end

    def writes_several_rows? : Bool
      (kind.insert_rows? || kind.update_rows? || kind.delete_rows?) && !detail.view?
    end

    def fires_its_own_trigger? : Bool
      !detail.view? && (trigger.silent? || trigger.calls_a_function? || (trigger.on_delete? && deletes?))
    end

    # A program of the table's triggers runs, a REPLACE's among them.
    def runs_its_own_program? : Bool
      fires_its_own_trigger? || (trigger.on_delete? && may_replace?)
    end

    def moves_the_id? : Bool
      updates? && target.id?
    end

    # The statement gives the rowid as a value.
    def writes_a_rowid? : Bool
      !table.without_rowid? && target.id? && (inserts? || updates?)
    end

    # A row of a WITHOUT ROWID table gets a new PRIMARY KEY.
    def writes_a_primary_key? : Bool
      table.without_rowid? && (inserts? || moves_the_id?)
    end

    def writes_v? : Bool
      inserts? || (updates? && target.value?)
    end

    # Which conflict the DO UPDATE takes.
    def takes_the_key? : Bool
      detail.upsert_on_key?
    end

    def takes_the_id? : Bool
      kind.upsert_row? && !takes_the_key?
    end

    # The DO UPDATE can run. It sets v, under ABORT.
    def upsert_updates? : Bool
      takes_the_key? || (takes_the_id? && (writes_a_rowid? || writes_a_primary_key?))
    end

    # The UNIQUE column is looked up: an UPDATE of the id makes new entries
    # in every index.
    def looks_up_the_key? : Bool
      !table.rowid? && !takes_the_key? && (inserts? || (updates? && !target.value?))
    end

    def looks_up_the_id? : Bool
      !takes_the_id? && (writes_a_rowid? || writes_a_primary_key?)
    end

    def may_replace? : Bool
      policy.replace? && (looks_up_the_id? || looks_up_the_key?)
    end

    # A REPLACE by the rowid, which puts the new row in the old one's place.
    def may_replace_by_rowid? : Bool
      policy.replace? && looks_up_the_id? && writes_a_rowid?
    end

    # Deleting a row of the table sets off a trigger or foreign key work.
    def replacing_runs_programs? : Bool
      trigger.on_delete? || !foreign_key.none?
    end

    def has_an_index? : Bool
      !table.rowid? || detail.index_on_expression? || detail.virtual_column?
    end

    # The id leaves the table, by a DELETE or a REPLACE.
    def removes_the_id? : Bool
      deletes? || may_replace?
    end

    # The foreign key's action writes the child rows.
    def deletes_children? : Bool
      removes_the_id? && (foreign_key.cascade? || foreign_key.deferred_cascade?)
    end

    def updates_children? : Bool
      ((removes_the_id? || moves_the_id?) && (foreign_key.set_null? || foreign_key.set_default?)) ||
        (moves_the_id? && (foreign_key.cascade? || foreign_key.deferred_cascade?))
    end

    def fires_a_child_trigger? : Bool
      !child_trigger.none? && (deletes_children? || updates_children?)
    end

    # The table's triggers fire in a program the statement's plan leaves to
    # the moment it runs: a REPLACE's delete or an upsert's UPDATE.
    def fires_its_own_trigger_late? : Bool
      (trigger.on_delete? && may_replace?) || ((trigger.silent? || trigger.calls_a_function?) && upsert_updates?)
    end
  end

  # When one reason holds for a case.
  record Rule, reason : Reason, holds : Proc(Case, Bool) do
    delegate sentence, to: reason
  end

  RULES = [
    Rule.new(:several_rows, ->(item : Case) { item.writes_several_rows? || item.updates_children? }),
    Rule.new(:returning, ->(item : Case) { item.detail.returning? }),
    Rule.new(:own_trigger, ->(item : Case) do
      item.fires_its_own_trigger? || (item.updates_children? && !item.child_trigger.none?) ||
      (item.detail.trigger_fires_itself? && (item.runs_its_own_program? || item.fires_a_child_trigger?))
    end),
    Rule.new(:foreign_key_work, ->(item : Case) do
      (item.deletes? && !item.foreign_key.none?) || (item.foreign_key.in_child? && ((item.updates? && item.target.value?) || item.upsert_updates?)) ||
      (item.foreign_key.in_parent? && item.moves_the_id?) || item.updates_children?
    end),
    Rule.new(:view_write, ->(item : Case) { item.detail.view? }),
    Rule.new(:replace_runs_programs, ->(item : Case) { item.may_replace? && item.replacing_runs_programs? }),
    Rule.new(:replace_removes_entries, ->(item : Case) { item.may_replace_by_rowid? && !item.replacing_runs_programs? && item.has_an_index? }),
    Rule.new(:index_computed_after_replace, ->(item : Case) do
      item.detail.index_on_expression? && (item.inserts? || item.moves_the_id?) && (item.may_replace_by_rowid? || (item.policy.replace? && item.looks_up_the_key?))
    end),
    Rule.new(:function_call, ->(item : Case) do
      item.detail.calls_a_function? || (item.trigger.calls_a_function? && (item.detail.view? || item.runs_its_own_program?)) ||
      (item.child_trigger.calls_a_function? && item.fires_a_child_trigger?)
    end),
    Rule.new(:aggregate_function, ->(item : Case) { item.detail.aggregate? }),
    Rule.new(:window_function, ->(item : Case) { item.detail.window? }),
    Rule.new(:raise_abort, ->(item : Case) { item.detail.trigger_raises? && (item.runs_its_own_program? || item.fires_a_child_trigger?) }),
    Rule.new(:limit_check, ->(item : Case) { item.detail.offset? }),
    Rule.new(:rowid_given, ->(item : Case) { item.writes_a_rowid? }),
    Rule.new(:strict_table, ->(item : Case) { item.table.strict? && (item.inserts? || item.updates?) }),
    Rule.new(:strict_virtual_column, ->(item : Case) { item.table.strict? && item.detail.virtual_column? }),
    Rule.new(:not_null, ->(item : Case) do
      ((item.policy.aborts? || item.policy.replace?) && (item.writes_a_primary_key? || (item.detail.not_null? && item.writes_v?))) ||
      (item.detail.not_null? && item.upsert_updates?)
    end),
    Rule.new(:check, ->(item : Case) do
      item.detail.check? && (((item.policy.aborts? || item.policy.replace?) && item.writes_v?) || item.upsert_updates?)
    end),
    Rule.new(:key_taken, ->(item : Case) { item.policy.aborts? && (item.looks_up_the_id? || item.looks_up_the_key?) }),
    # C checks the key again for an upsert that takes its conflict as well.
    Rule.new(:key_recheck, ->(item : Case) { (item.may_replace? || (item.policy.replace? && item.takes_the_key?)) && item.replacing_runs_programs? }),
    Rule.new(:upsert_through_other_key, ->(item : Case) { item.takes_the_key? && item.table.without_rowid? }),
    Rule.new(:parent_removed, ->(item : Case) do
      (item.removes_the_id? || item.moves_the_id?) &&
      (item.foreign_key.no_action? || item.foreign_key.restrict? || item.foreign_key.set_default? ||
       (!item.child_trigger.none? && (item.foreign_key.set_null? || item.foreign_key.cascade?)))
    end),
    Rule.new(:new_reference, ->(item : Case) do
      (item.foreign_key.child? && item.writes_v?) || (item.updates_children? && (item.foreign_key.set_default? || item.foreign_key.cascade?))
    end),
    Rule.new(:restrict_action, ->(item : Case) { (item.foreign_key.restrict? || item.foreign_key.deferred_restrict?) && (item.removes_the_id? || item.moves_the_id?) }),
    Rule.new(:program_fires_itself, ->(item : Case) do
      item.detail.trigger_fires_itself? && (item.runs_its_own_program? || item.fires_a_child_trigger?)
    end),
    Rule.new(:step_does_not_compile, ->(item : Case) do
      item.detail.trigger_is_broken? && (item.runs_its_own_program? || item.fires_a_child_trigger?)
    end),
    Rule.new(:late_program_fails, ->(item : Case) do
      item.detail.in_a_broken_trigger? && (item.fires_its_own_trigger_late? || item.fires_a_child_trigger?)
    end),
  ]

  # The reasons that hold for *item*.
  def self.reasons(item : Case) : Array(Reason)
    RULES.select(&.holds.call(item)).map(&.reason)
  end

  # Whether *list_of_reasons* give a statement a journal.
  def self.journal?(list_of_reasons : Array(Reason)) : Bool
    list_of_reasons.any?(&.writes_more?) && list_of_reasons.any?(&.may_fail?)
  end

  # Yields each case with Grant's engine over its schema. Each schema is
  # built once.
  def self.each_engine_case(& : JournalFlags::Engine, Case ->) : Nil
    Schema.all.each do |schema|
      engine = JournalFlags::Engine.new(schema.list_of_statements)
      begin
        Case.all(schema).each { |item| yield engine, item }
      ensure
        engine.close
      end
    end
  end

  # The same with C, for the schemas it runs statements on.
  def self.each_reference_case(& : JournalFlags::Reference, Case ->) : Nil
    Schema.all.each do |schema|
      next unless schema.compiles_in_c?
      database = JournalFlags::Reference.new(schema.list_of_statements)
      begin
        Case.all(schema).each { |item| yield database, item }
      ensure
        database.close
      end
    end
  end
end
