require "./journal_flags"

# Generates schemas and statements only. JournalCoding owns the predicates,
# including those for nested writes. C's transaction state after failure
# supplies the independent answer for every statement it can compile.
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
    DeferredRestrict
    SetDefault
    SetNull
    Cascade
    DeferredCascade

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
      return false if child_trigger.calls_a_function?
      return false unless KEYS_BESIDE_A_DETAIL.includes?(foreign_key)
      fits_trigger?
    end

    private def fits_trigger? : Bool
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
        "INSERT#{policy_words} INTO #{name} (#{names}) VALUES (#{values}) ON CONFLICT (#{detail.upsert_on_key? ? "k" : "id"}) DO UPDATE SET v = excluded.v#{returning}"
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
  end

  # A full pass through the production predicates and a separate pass
  # through the fast path. Each schema belongs to a single iteration.
  def self.each_answer(& : Case, Bool, Array(Reason), Bool? ->) : Nil
    Schema.all.each do |schema|
      statements = schema.list_of_statements
      engine = JournalFlags::Engine.new(statements)
      begin
        reference = JournalFlags::Reference.new(statements) if schema.compiles_in_c? && SQLiteEngineReferenceLibrary.linked?
        Case.all(schema).each do |item|
          sql = item.statement
          yield item, engine.journal?(sql), engine.reasons(sql), reference.try(&.journal?(sql))
        end
      ensure
        reference.try(&.close)
        engine.close
      end
    end
  end
end
