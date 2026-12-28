require "../spec_helper"
require "../../src/grant/spec_support/*"
require "../../src/grant/schema/loader"
require "../grant/transaction/early_exit_note"

private def adapter : Grant::Adapter::Base
  Parent.adapter
end

private def serial_key : String
  if adapter.postgres?
    "BIGSERIAL PRIMARY KEY"
  elsif adapter.mysql?
    "BIGINT AUTO_INCREMENT PRIMARY KEY"
  else
    "INTEGER PRIMARY KEY AUTOINCREMENT"
  end
end

private def run(statement : String) : Nil
  adapter.open(&.exec(statement))
end

private def count(table : String) : Int64
  adapter.open(&.scalar("SELECT COUNT(*) FROM #{table}")).to_s.to_i64
end

private def insert_author(name : String) : Int64
  run "INSERT INTO o01_authors (name) VALUES ('#{name}')"
  adapter.open(&.scalar("SELECT MAX(id) FROM o01_authors")).to_s.to_i64
end

# The adapter of the database under test. It counts the statements that switch
# the checks on again, and can be told to send one the server rejects.
{% begin %}
  {% parent = {"pg" => "Grant::Adapter::Pg", "mysql" => "Grant::Adapter::Mysql"}[env("CURRENT_ADAPTER") || "sqlite"] || "Grant::Adapter::Sqlite" %}
  private class ForeignKeyProbe < {{ parent.id }}
    getter restores : UInt8 = 0_u8
    property? restore_fails : Bool = false

    protected def referential_integrity_on_sql : String?
      restore_fails? ? "SWITCH THE CHECKS ON" : super
    end

    protected def exec_control_statement(statement : String) : Nil
      @restores += 1_u8 if statement == referential_integrity_on_sql
      super
    end
  end
{% end %}

private def with_probe(& : ForeignKeyProbe ->) : Nil
  EarlyExitDatabase.prepare do
    probe = ForeignKeyProbe.new(name: "foreign_key_probe", url: EarlyExitDatabase.url)
    begin
      yield probe
    ensure
      probe.database.close
    end
  end
end

# Whether *connection* checks foreign keys as each statement runs.
private def checks_on?(connection : DB::Connection) : Bool
  case CURRENT_ADAPTER
  when "pg"    then connection.scalar("SHOW session_replication_role").to_s == "origin"
  when "mysql" then connection.scalar("SELECT @@FOREIGN_KEY_CHECKS").to_s == "1"
  else              connection.scalar("PRAGMA defer_foreign_keys").to_s == "0"
  end
end

private def open_connection_of(probe : ForeignKeyProbe) : DB::Connection
  Grant::Transaction.current_connection?(probe) || raise "no open transaction"
end

# Each way out of a block, as the last line of it.
{% begin %}
  {% ways_out = {value: ":left", next: "next :left", return: "return :left", break: "break :left", exception: "raise ArgumentError.new(\"in block\")"} %}
  {% for way_out, code in ways_out %}
    private def integrity_off_{{ way_out.id }}(probe : ForeignKeyProbe, held : Array(DB::Connection), & : DB::Connection ->) : Symbol?
      probe.disable_referential_integrity do
        held << open_connection_of(probe)
        yield held.last
        {{ code.id }}
      end
    end

    # The block of the transaction and the one inside have the same type, and
    # `return` leaves both of them.
    private def transaction_and_integrity_off_{{ way_out.id }}(probe : ForeignKeyProbe, held : Array(DB::Connection)) : Symbol?
      Grant::Transaction.run(probe, Grant::Transaction::Options.new) do
        probe.disable_referential_integrity do
          held << open_connection_of(probe)
          {{ code.id }}
        end
      end
    end
  {% end %}
{% end %}

# Two blocks of this method, one right inside the other, of the same type:
# Crystal 1.22.3 skips the switch of the inner one at `break`.
private def integrity_off_twice(probe : ForeignKeyProbe, held : Array(DB::Connection), restores_between : Array(UInt8)) : Symbol?
  probe.disable_referential_integrity do
    probe.disable_referential_integrity do
      held << open_connection_of(probe)
      break :left if restores_between.empty?
      :value
    end
    restores_between << probe.restores
    :outer
  end
end

# The block's own `rescue` takes the error of the restore, which arrives at the
# `return`, and the block goes on to its end.
private def integrity_off_rescuing_restore(probe : ForeignKeyProbe, taken : Array(::Exception)) : Symbol?
  probe.disable_referential_integrity do
    begin
      return :left
    rescue error
      taken << error
    end
    :went_on
  end
end

# The block's own `rescue` sees the error of the restore and raises its own.
private def integrity_off_replacing_restore_error(probe : ForeignKeyProbe) : Symbol?
  probe.disable_referential_integrity do
    begin
      return :left
    rescue error
      raise ArgumentError.new("the block's own")
    end
  end
end

private def integrity_off_with_return : Symbol?
  EarlyExitNote.adapter.disable_referential_integrity do
    EarlyExitNote.add("unchecked")
    return :left
  end
end

# The loader's own switch, which `load_definition` and `load_snapshot` use.
class Grant::Schema::Loader
  def referential_integrity_off_for_spec(& : -> T) : T forall T
    referential_integrity_off { yield }
  end
end

{% begin %}
  {% ways_out = {value: ":left", next: "next :left", return: "return :left", break: "break :left", exception: "raise ArgumentError.new(\"in block\")"} %}
  {% for way_out, code in ways_out %}
    private def loader_off_{{ way_out.id }}(held : Array(DB::Connection), close : Bool = false) : Symbol
      Grant::Schema::Loader.new(adapter).referential_integrity_off_for_spec do
        if connection = adapter.pinned_connection?
          held << connection
          connection.close if close
        end
        {{ code.id }}
      end
    end
  {% end %}
{% end %}

describe "Adapter test helpers" do
  before_all do
    run "DROP TABLE IF EXISTS o01_books"
    run "DROP TABLE IF EXISTS o01_authors"
    run "CREATE TABLE o01_authors (id #{serial_key}, name VARCHAR(50))"
    # A table-level FOREIGN KEY clause: MySQL 8.0 parses and ignores an
    # inline column REFERENCES clause.
    run "CREATE TABLE o01_books (id #{serial_key}, author_id BIGINT NOT NULL, title VARCHAR(50), FOREIGN KEY (author_id) REFERENCES o01_authors (id))"
  end

  after_all do
    run "DROP TABLE IF EXISTS o01_books"
    run "DROP TABLE IF EXISTS o01_authors"
  end

  before_each do
    adapter.truncate_tables("o01_books", "o01_authors")
  end

  describe "#truncate_tables" do
    it "empties several tables in one call and restarts their ids" do
      3.times { |index| insert_author("a#{index}") }
      run "INSERT INTO o01_books (author_id, title) VALUES (1, 'b')"

      adapter.truncate_tables("o01_books", "o01_authors")

      count("o01_books").should eq(0)
      count("o01_authors").should eq(0)
      insert_author("fresh").should eq(1)
    end

    it "is a single TRUNCATE ... RESTART IDENTITY CASCADE on PostgreSQL" do
      statements = Grant::Spec.capture_queries { adapter.truncate_tables("o01_books", "o01_authors") }.map(&.sql)

      if adapter.postgres?
        statements.size.should eq(1)
        statements.first.should contain("TRUNCATE TABLE")
        statements.first.should contain("RESTART IDENTITY CASCADE")
      else
        statements.size.should be >= 2
      end
    end

    it "does nothing for an empty list" do
      insert_author("kept")
      adapter.truncate_tables([] of String)
      count("o01_authors").should eq(1)
    end
  end

  describe "#reset_pk_sequence!" do
    it "moves the counter back to one past the highest id" do
      3.times { |index| insert_author("a#{index}") }
      run "DELETE FROM o01_authors WHERE id > 1"

      adapter.reset_pk_sequence!("o01_authors")

      insert_author("next").should eq(2)
    end

    it "moves the counter past rows loaded with explicit ids" do
      run "INSERT INTO o01_authors (id, name) VALUES (50, 'explicit')"

      adapter.reset_pk_sequence!("o01_authors")

      insert_author("after").should eq(51)
    end

    it "restarts at 1 for an empty table" do
      2.times { |index| insert_author("a#{index}") }
      run "DELETE FROM o01_authors"

      adapter.reset_pk_sequence!("o01_authors")

      insert_author("first").should eq(1)
    end
  end

  describe "#disable_referential_integrity" do
    it "allows a child row before its parent exists" do
      adapter.disable_referential_integrity do
        run "INSERT INTO o01_books (author_id, title) VALUES (77, 'early')"
        run "INSERT INTO o01_authors (id, name) VALUES (77, 'late')"
      end

      count("o01_books").should eq(1)
      count("o01_authors").should eq(1)
    end

    it "returns the block's value" do
      adapter.disable_referential_integrity { 42 }.should eq(42)
    end

    it "enforces foreign keys again after the block" do
      adapter.disable_referential_integrity { }

      expect_raises(Grant::InvalidForeignKey, /foreign key/i) do
        run "INSERT INTO o01_books (author_id, title) VALUES (999, 'orphan')"
      end
    end

    it "enforces foreign keys again after the block raised" do
      expect_raises(ArgumentError, "in block") do
        adapter.disable_referential_integrity { raise ArgumentError.new("in block") }
      end

      expect_raises(Grant::InvalidForeignKey, /foreign key/i) do
        run "INSERT INTO o01_books (author_id, title) VALUES (999, 'orphan')"
      end
    end

    it "joins an open transaction and undoes its work with it" do
      Parent.transaction do
        adapter.disable_referential_integrity do
          run "INSERT INTO o01_books (author_id, title) VALUES (5, 'joined')"
          run "INSERT INTO o01_authors (id, name) VALUES (5, 'joined')"
        end
        raise Grant::Transaction::Rollback.new
      end

      count("o01_books").should eq(0)
    end

    {% for way_out in ["value", "next", "return", "break", "exception"] %}
      it "switches the checks on again, once, after {{ way_out.id }}" do
        with_probe do |probe|
          held = [] of DB::Connection
          {% if way_out == "exception" %}
            expect_raises(ArgumentError, "in block") { integrity_off_exception(probe, held) { } }
          {% else %}
            integrity_off_{{ way_out.id }}(probe, held) { }.should eq(:left)
          {% end %}
          probe.restores.should eq(1_u8)
          checks_on?(held.first).should be_true
        end
      end

      it "switches the checks on again inside an open transaction after {{ way_out.id }}" do
        with_probe do |probe|
          held = [] of DB::Connection
          Grant::Transaction.run(probe, Grant::Transaction::Options.new) do
            {% if way_out == "exception" %}
              expect_raises(ArgumentError, "in block") { integrity_off_exception(probe, held) { } }
            {% else %}
              integrity_off_{{ way_out.id }}(probe, held) { }.should eq(:left)
            {% end %}
            held.first.should be(open_connection_of(probe))
            checks_on?(held.first).should be_true
          end
          probe.restores.should eq(1_u8)
        end
      end

      it "switches the checks on again when {{ way_out.id }} stands right inside a transaction block" do
        with_probe do |probe|
          held = [] of DB::Connection
          {% if way_out == "exception" %}
            expect_raises(ArgumentError, "in block") { transaction_and_integrity_off_exception(probe, held) }
          {% else %}
            transaction_and_integrity_off_{{ way_out.id }}(probe, held).should eq(:left)
          {% end %}
          probe.restores.should eq(1_u8)
          checks_on?(held.first).should be_true
          Grant::Transaction.current_connection?(probe).should be_nil
        end
      end
    {% end %}

    it "has the checks on again after a block around it, when break left the inner one" do
      with_probe do |probe|
        held = [] of DB::Connection
        restores_between = [] of UInt8
        integrity_off_twice(probe, held, restores_between).should eq(:outer)
        probe.restores.should eq(restores_between.first + 1_u8)
        checks_on?(held.first).should be_true
      end
    end

    it "keeps the type of the block's value" do
      with_probe do |probe|
        typeof(probe.disable_referential_integrity { 42 }).should eq(Union(Int32, Nil))
        probe.disable_referential_integrity { nil }.should be_nil
        probe.disable_referential_integrity { raise Grant::Transaction::Rollback.new }.should be_nil
        probe.restores.should eq(2_u8)
      end
    end

    context "at the boundary: the switch back fails" do
      {% for way_out in ["value", "next", "return", "break"] %}
        it "raises its error after {{ way_out.id }}" do
          with_probe do |probe|
            probe.restore_fails = true
            held = [] of DB::Connection
            expect_raises(Grant::StatementInvalid, "SWITCH") { integrity_off_{{ way_out.id }}(probe, held) { } }
            probe.restores.should eq(1_u8)
          end
        end
      {% end %}

      it "gives the caller the block's own error when the block raised" do
        with_probe do |probe|
          probe.restore_fails = true
          held = [] of DB::Connection
          expect_raises(ArgumentError, "in block") { integrity_off_exception(probe, held) { } }
          probe.restores.should eq(1_u8)
        end
      end
    end

    context "just past the boundary: the block's own rescue meets the failed switch at return" do
      it "raises the error again when the rescue took it" do
        with_probe do |probe|
          probe.restore_fails = true
          taken = [] of ::Exception
          expect_raises(Grant::StatementInvalid, "SWITCH") { integrity_off_rescuing_restore(probe, taken) }
          taken.size.should eq(1)
          probe.restores.should eq(1_u8)
        end
      end

      it "switches once when the rescue raises an error of its own" do
        with_probe do |probe|
          probe.restore_fails = true
          expect_raises(ArgumentError, "the block's own") { integrity_off_replacing_restore_error(probe) }
          probe.restores.should eq(1_u8)
        end
      end
    end

    # PostgreSQL refuses every statement after a failed one, the switch too.
    if CURRENT_ADAPTER == "pg"
      {% for way_out in ["value", "next", "return", "break"] %}
        it "raises the refused switch after a block that rescued a failed statement, on {{ way_out.id }}" do
          with_probe do |probe|
            held = [] of DB::Connection
            fail_one = ->(connection : DB::Connection) { expect_raises(Grant::PQ::PQError, "no_such_column") { connection.exec("SELECT no_such_column") }; nil }
            expect_raises(Grant::StatementInvalid, "aborted") { integrity_off_{{ way_out.id }}(probe, held, &fail_one) }
            probe.restores.should eq(1_u8)
            checks_on?(held.first).should be_true
          end
        end
      {% end %}

      it "gives the caller the block's own error after a rescued failed statement" do
        with_probe do |probe|
          held = [] of DB::Connection
          fail_one = ->(connection : DB::Connection) { expect_raises(Grant::PQ::PQError, "no_such_column") { connection.exec("SELECT no_such_column") }; nil }
          expect_raises(ArgumentError, "in block") { integrity_off_exception(probe, held, &fail_one) }
          probe.restores.should eq(1_u8)
          checks_on?(held.first).should be_true
        end
      end
    end

    # The mark that a deadlock leaves refuses every statement of the block.
    if CURRENT_ADAPTER == "mysql"
      {% for way_out in ["value", "next", "return", "break", "exception"] %}
        it "reaches the server after a deadlock ended the transaction, on {{ way_out.id }}" do
          with_probe do |probe|
            held = [] of DB::Connection
            deadlock = ->(connection : DB::Connection) { connection.grant_end_transaction_by(Grant::Deadlocked.new("Deadlock found")) }
            {% if way_out == "exception" %}
              expect_raises(ArgumentError, "in block") { integrity_off_exception(probe, held, &deadlock) }
            {% else %}
              expect_raises(Grant::Transaction::AbortedError, "Deadlock found") { integrity_off_{{ way_out.id }}(probe, held, &deadlock) }
            {% end %}
            probe.restores.should eq(1_u8)
            checks_on?(held.first).should be_true
          end
        end
      {% end %}
    end

    it "stores the work of a block left with return" do
      EarlyExitDatabase.prepare do
        integrity_off_with_return.should eq(:left)
        EarlyExitDatabase.stored.should eq(["unchecked"])
        EarlyExitDatabase.should_be_settled
      end
    end
  end

  describe "#run_then_restore_referential_integrity" do
    it "returns the block's value and restores once, after the block" do
      steps = [] of ::String
      value = adapter.run_then_restore_referential_integrity(-> { steps << "restore"; nil }) do
        steps << "block"
        42
      end
      value.should eq(42)
      steps.should eq(["block", "restore"])
    end

    context "at the boundary: the restore fails" do
      it "raises the restore's error" do
        expect_raises(IO::Error, "restore") do
          adapter.run_then_restore_referential_integrity(Proc(Nil).new { raise IO::Error.new("restore") }) { 42 }
        end
      end
    end

    context "just past the boundary: the block raised as well" do
      it "raises the block's error" do
        expect_raises(ArgumentError, "in block") do
          adapter.run_then_restore_referential_integrity(Proc(Nil).new { raise IO::Error.new("restore") }) { raise ArgumentError.new("in block") }
        end
      end
    end
  end

  # The loader switches the checks off on MySQL only.
  describe "the schema loader's foreign key switch" do
    {% for way_out in ["value", "next", "return", "break", "exception"] %}
      it "switches the checks on again after {{ way_out.id }}" do
        held = [] of DB::Connection
        {% if way_out == "exception" %}
          expect_raises(ArgumentError, "in block") { loader_off_exception(held) }
        {% else %}
          loader_off_{{ way_out.id }}(held).should eq(:left)
        {% end %}
        held.size.should eq(adapter.mysql? ? 1 : 0)
        held.each { |connection| checks_on?(connection).should be_true }
      end
    {% end %}

    if CURRENT_ADAPTER == "mysql"
      it "gives the caller the block's own error when the switch back fails" do
        expect_raises(ArgumentError, "in block") { loader_off_exception([] of DB::Connection, close: true) }
      end

      it "raises when the switch back fails after a block that succeeded" do
        expect_raises(Grant::ConnectionFailed, "Could not connect to the database") { loader_off_value([] of DB::Connection, close: true) }
      end
    end
  end
end
