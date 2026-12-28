require "./journal_flags"

# The one declaration of when a write statement has a statement journal: the
# facts a statement and its table are made of, the rules in plain words, and
# the walk through every combination. The rules were written from C SQLite
# 3.55.0's source and are held against C itself (journal_walk_spec.cr), so
# they do not follow the code of Grant's engine.
module JournalWalk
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
    SetDefault
    SetNull
    Cascade
    DeferredCascade
    # CASCADE to a child that has a silent trigger of its own.
    CascadeToTrigger

    def in_child? : Bool
      child? || deferred_child?
    end

    def in_parent? : Bool
      self >= NoAction
    end
  end

  # The table a statement writes, with what hangs on it.
  record Schema, table : TableKind, trigger : Trigger, foreign_key : ForeignKey do
    ACTIONS = {
      ForeignKey::NoAction         => "",
      ForeignKey::DeferredNoAction => "DEFERRABLE INITIALLY DEFERRED",
      ForeignKey::Restrict         => "ON DELETE RESTRICT ON UPDATE RESTRICT",
      ForeignKey::SetDefault       => "ON DELETE SET DEFAULT ON UPDATE SET DEFAULT",
      ForeignKey::SetNull          => "ON DELETE SET NULL ON UPDATE SET NULL",
      ForeignKey::Cascade          => "ON DELETE CASCADE ON UPDATE CASCADE",
      ForeignKey::DeferredCascade  => "ON DELETE CASCADE ON UPDATE CASCADE DEFERRABLE INITIALLY DEFERRED",
      ForeignKey::CascadeToTrigger => "ON DELETE CASCADE ON UPDATE CASCADE",
    }

    # Every combination of a table, its triggers and its foreign key.
    def self.all : Array(Schema)
      TableKind.values.flat_map do |table|
        Trigger.values.flat_map do |trigger|
          ForeignKey.values.map { |foreign_key| new(table, trigger, foreign_key) }
        end
      end
    end

    def list_of_statements : Array(String)
      ["PRAGMA foreign_keys = ON", "PRAGMA recursive_triggers = #{trigger.on_delete? ? "ON" : "OFF"}",
       "CREATE TABLE p (id INTEGER PRIMARY KEY)", create_table] + child_table + list_of_triggers
    end

    private def create_table : String
      reference = case foreign_key
                  when .child?          then " REFERENCES p(id)"
                  when .deferred_child? then " REFERENCES p(id) DEFERRABLE INITIALLY DEFERRED"
                  else                       ""
                  end
      type = table.strict? ? " ANY" : ""
      suffix = case table
               when .without_rowid? then " WITHOUT ROWID"
               when .strict?        then " STRICT"
               else                      ""
               end
      "CREATE TABLE t (id INTEGER PRIMARY KEY, k#{type}#{table.rowid? ? "" : " UNIQUE"}, v#{type}#{reference})#{suffix}"
    end

    private def child_table : Array(String)
      return [] of String unless action = ACTIONS[foreign_key]?
      list = ["CREATE TABLE c (x REFERENCES t(id) #{action})"]
      return list unless foreign_key.cascade_to_trigger?
      list + ["CREATE TRIGGER c_delete AFTER DELETE ON c BEGIN SELECT 1; END",
              "CREATE TRIGGER c_update AFTER UPDATE ON c BEGIN SELECT 1; END"]
    end

    private def list_of_triggers : Array(String)
      list_of_events = case trigger
                       when .none?      then [] of String
                       when .on_delete? then ["DELETE"]
                       else                  ["INSERT", "UPDATE", "DELETE"]
                       end
      body = trigger.calls_a_function? ? "SELECT abs(1)" : "SELECT 1"
      list_of_events.map { |event| "CREATE TRIGGER t_#{event} AFTER #{event} ON t BEGIN #{body}; END" }
    end
  end

  # One statement on one schema, with the facts the rules speak of.
  record Case, schema : Schema, kind : Kind, target : Target, policy : Policy do
    delegate table, trigger, foreign_key, to: schema

    # Every statement that differs: a DELETE has no OR clause and sets no
    # column, and an INSERT gives the id or not.
    def self.all(schema : Schema) : Array(Case)
      Kind.values.flat_map do |kind|
        list_of_targets = kind.updates? ? Target.values : [Target::Value, Target::Id]
        next [new(schema, kind, Target::Value, Policy::None)] if kind.deletes?
        list_of_targets.flat_map { |target| Policy.values.map { |policy| new(schema, kind, target, policy) } }
      end
    end

    # The statement, which computes a value past C's limit when it runs. Its
    # WHERE compares that value with a column: a test of constants alone counts
    # as false in Grant's engine and gives the statement a journal it may do
    # without (`UniqueKeyTerm`).
    def statement : String
      policy_words = policy.none? ? "" : " OR #{policy.to_s.upcase}"
      long = JournalFlags::TOO_LONG
      names, values = target.id? ? {"id, k, v", "7, 7, #{long}"} : {"k, v", "7, #{long}"}
      where = "WHERE id #{kind.update_row? || kind.delete_row? ? "=" : ">"} 1 AND #{long} = v || 'y'"
      case kind
      in .insert_row?                then "INSERT#{policy_words} INTO t (#{names}) VALUES (#{values})"
      in .insert_rows?               then "INSERT#{policy_words} INTO t (#{names}) SELECT #{values}"
      in .upsert_row?                then "INSERT#{policy_words} INTO t (#{names}) VALUES (#{values}) ON CONFLICT (id) DO UPDATE SET v = excluded.v"
      in .update_row?, .update_rows? then "UPDATE#{policy_words} t SET #{column} = 7 #{where}"
      in .delete_row?, .delete_rows? then "DELETE FROM t #{where}"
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

    def writes_several_rows? : Bool
      kind.insert_rows? || kind.update_rows? || kind.delete_rows?
    end

    def fires_its_own_trigger? : Bool
      trigger.silent? || trigger.calls_a_function? || (trigger.on_delete? && kind.deletes?)
    end

    def sets_the_reference? : Bool
      kind.inserts? || (kind.updates? && target.value?)
    end

    def moves_the_id? : Bool
      kind.updates? && target.id?
    end

    # The statement gives the rowid as a value.
    def writes_a_rowid? : Bool
      !table.without_rowid? && target.id? && !kind.deletes?
    end

    # A row of a WITHOUT ROWID table gets a new PRIMARY KEY.
    def writes_a_primary_key? : Bool
      table.without_rowid? && (kind.inserts? || moves_the_id?)
    end

    # The UNIQUE column is looked up: an UPDATE of the id makes new entries
    # in every index.
    def looks_up_the_key? : Bool
      !table.rowid? && (kind.inserts? || (kind.updates? && !target.value?))
    end

    # The DO UPDATE takes a conflict on the id.
    def looks_up_the_id? : Bool
      !kind.upsert_row? && (writes_a_rowid? || writes_a_primary_key?)
    end

    def may_replace? : Bool
      policy.replace? && (looks_up_the_id? || looks_up_the_key?)
    end

    # Deleting a row of the table sets off a trigger or foreign key work.
    def replacing_runs_programs? : Bool
      trigger.on_delete? || !foreign_key.none?
    end

    def may_take_the_id_from_children? : Bool
      kind.deletes? || moves_the_id? || may_replace?
    end
  end

  # Which half of the decision a rule belongs to. A statement has a journal
  # when it may write more than one thing and may also fail.
  enum Half : UInt8
    WritesMore
    MayFail
  end

  record Rule, half : Half, sentence : String, holds : Case -> Bool

  RULES = [
    Rule.new(:writes_more, "The statement takes its rows from a query or a search, so there can be several.",
      ->(item : Case) { item.writes_several_rows? }),
    Rule.new(:writes_more, "The statement fires a trigger of its own.",
      ->(item : Case) { item.fires_its_own_trigger? }),
    Rule.new(:writes_more, "An UPDATE or DELETE touches a column of a foreign key.",
      ->(item : Case) do
        case item.kind
        when .delete_row? then !item.foreign_key.none?
        when .upsert_row? then item.foreign_key.in_child? && (item.target.id? || item.table.without_rowid?)
        when .update_row? then (item.foreign_key.in_child? && item.target.value?) || (item.foreign_key.in_parent? && item.target.id?)
        else                   false
        end
      end),
    Rule.new(:writes_more, "A REPLACE deletes a row, and the delete runs a trigger or foreign key work.",
      ->(item : Case) { item.may_replace? && item.replacing_runs_programs? }),
    Rule.new(:writes_more, "A REPLACE by the rowid also removes the old row's index entries.",
      ->(item : Case) { item.may_replace? && item.looks_up_the_id? && item.writes_a_rowid? && !item.table.rowid? }),
    Rule.new(:may_fail, "A program of the statement calls a function.",
      ->(item : Case) { item.trigger.calls_a_function? }),
    Rule.new(:may_fail, "The statement gives a rowid, which has to be an integer.",
      ->(item : Case) { item.writes_a_rowid? }),
    Rule.new(:may_fail, "The table is STRICT and the statement writes a value.",
      ->(item : Case) { item.table.strict? && !item.kind.deletes? }),
    Rule.new(:may_fail, "A key that is taken aborts the statement.",
      ->(item : Case) { (item.policy.none? || item.policy.abort?) && (item.looks_up_the_id? || item.looks_up_the_key?) }),
    Rule.new(:may_fail, "The PRIMARY KEY of a WITHOUT ROWID table takes no NULL, and a REPLACE has no other value for it.",
      ->(item : Case) { item.writes_a_primary_key? && (item.policy.none? || item.policy.abort? || item.policy.replace?) }),
    Rule.new(:may_fail, "The keys are looked up again after a REPLACE whose delete ran a trigger or foreign key work.",
      ->(item : Case) { item.may_replace? && item.replacing_runs_programs? }),
    Rule.new(:may_fail, "A new reference needs its parent at once.",
      ->(item : Case) { item.foreign_key.child? && item.sets_the_reference? }),
    Rule.new(:may_fail, "A parent goes, and its action leaves the child without one or can be stopped by a trigger.",
      ->(item : Case) do
        item.may_take_the_id_from_children? &&
        (item.foreign_key.no_action? || item.foreign_key.restrict? || item.foreign_key.set_default? || item.foreign_key.cascade_to_trigger?)
      end),
    Rule.new(:may_fail, "ON UPDATE CASCADE gives a child a new reference, which needs its parent at once.",
      ->(item : Case) { item.moves_the_id? && (item.foreign_key.cascade? || item.foreign_key.cascade_to_trigger?) }),
  ]

  # Whether *list_of_rules* give *item* a statement journal.
  def self.journal?(item : Case, list_of_rules : Array(Rule) = RULES) : Bool
    Half.values.all? { |half| list_of_rules.any? { |rule| rule.half == half && rule.holds.call(item) } }
  end

  # What *side*, `JournalFlags::Engine` or `JournalFlags::Reference`, answers
  # for every case. Each schema is built once.
  def self.answers(side : JournalFlags::Engine.class | JournalFlags::Reference.class) : Array({Case, Bool})
    Schema.all.flat_map do |schema|
      database = side.new(schema.list_of_statements)
      begin
        Case.all(schema).map { |item| {item, database.journal?(item.statement)} }
      ensure
        database.close
      end
    end
  end

  # The answers that differ from the rules', each with what was expected.
  # With *broken* left out of the rules, every line names it.
  def self.list_of_faults(list_of_answers : Array({Case, Bool}), broken : Rule? = nil) : Array(String)
    list_of_rules = RULES.reject { |rule| rule == broken }
    list_of_answers.compact_map do |item, answer|
      expected = journal?(item, list_of_rules)
      next if answer == expected
      "#{broken ? "Without \"#{broken.sentence}\"" : "By the rules"} #{expected ? "a" : "no"} journal is expected, but there is #{answer ? "one" : "none"}: #{item}"
    end
  end
end
