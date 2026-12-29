require "file_utils"

# A model on a connection of its own, which notes the callbacks that ran. On
# SQLite every example gets a new file.
class DriverTransactionNote < Grant::Base
  connection driver_transaction
  table driver_transaction_notes

  column id : Int64, primary: true
  column body : String

  # The bodies whose callback ran, in the order they ran.
  class_getter list_of_committed = [] of String
  class_getter list_of_rolled_back = [] of String

  # Runs inside `after_commit`.
  class_property on_commit : Proc(String, Nil)? = nil

  after_commit :note_commit
  after_rollback :note_rollback

  def note_commit : Nil
    DriverTransactionNote.list_of_committed << body
    DriverTransactionNote.on_commit.try(&.call(body))
  end

  def note_rollback : Nil
    DriverTransactionNote.list_of_rolled_back << body
  end
end

module DriverTransactionDatabase
  ADAPTER_CLASS = {
    "pg"     => Grant::Adapter::Pg,
    "mysql"  => Grant::Adapter::Mysql,
    "sqlite" => Grant::Adapter::Sqlite,
  }[CURRENT_ADAPTER]

  # What the database says of a COMMIT after `.write_row_without_owner`.
  BROKEN_KEY = CURRENT_ADAPTER == "pg" ? %(violates foreign key constraint "driver_transaction_owned_owner_id_fkey") : "FOREIGN KEY constraint failed"

  class_getter url : String = ADAPTER_URL

  def self.adapter : Grant::Adapter::Base
    DriverTransactionNote.adapter
  end

  # A new table, and an empty record of callbacks. With *in_memory*, SQLite keeps
  # the table on the one connection of the pool, where `.stored` cannot read it.
  def self.prepare(in_memory : Bool = false, & : ->) : Nil
    directory = nil.as(String?)
    in_memory &&= CURRENT_ADAPTER == "sqlite"
    if in_memory
      @@url = "sqlite3::memory:"
    elsif CURRENT_ADAPTER == "sqlite"
      directory = File.tempname("grant-driver-transaction")
      Dir.mkdir_p(directory)
      @@url = "sqlite3:#{File.join(directory, "notes.sqlite3")}"
    end
    Grant::ConnectionRegistry.establish_connection(database: "driver_transaction", adapter: ADAPTER_CLASS, url: url, role: :primary, pool_size: 2, initial_pool_size: 1, max_idle_pool_size: 1)
    DriverTransactionNote.migrator.drop_and_create
    DriverTransactionNote.list_of_committed.clear
    DriverTransactionNote.list_of_rolled_back.clear
    DriverTransactionNote.on_commit = nil
    begin
      yield
    ensure
      close_what_a_failed_example_left_open
      adapter.database.close
      if directory
        FileUtils.rm_rf(directory)
      elsif !in_memory
        with_second_connection(&.exec("DROP TABLE IF EXISTS driver_transaction_notes"))
      end
    end
  end

  # An example that fails can leave its transaction on this fiber's stack and its
  # locks on the connection, for which a DROP would wait.
  private def self.close_what_a_failed_example_left_open : Nil
    left_open = Grant::Transaction.current_connection?(adapter)
    Grant::Transaction.clear_fiber_stack
    left_open.close if left_open
  end

  # The connections of the pool that someone holds.
  def self.number_of_held_connections : UInt8
    stats = adapter.database.pool.stats
    (stats.open_connections - stats.idle_connections).to_u8
  end

  def self.with_second_connection(& : DB::Database -> T) : T forall T
    second = ADAPTER_CLASS.new(name: "driver_transaction_second", url: url)
    begin
      yield second.database
    ensure
      second.database.close
    end
  end

  # The committed bodies, read through another connection. Sorted here, by bytes,
  # because each server sorts text by its own collation.
  def self.stored : Array(String)
    with_second_connection(&.query_all("SELECT body FROM driver_transaction_notes", as: String)).sort
  end

  def self.write_raw(connection : DB::Connection, body : String) : Nil
    connection.exec("INSERT INTO driver_transaction_notes (body) VALUES ('#{body}')")
  end

  # A table whose foreign key the database checks at COMMIT. MySQL has no such key.
  def self.with_deferred_key(& : ->) : Nil
    database = adapter.database
    database.exec("CREATE TABLE driver_transaction_owners (id INTEGER PRIMARY KEY)")
    database.exec("CREATE TABLE driver_transaction_owned (owner_id INTEGER REFERENCES driver_transaction_owners(id) DEFERRABLE INITIALLY DEFERRED)")
    begin
      yield
    ensure
      with_second_connection do |second|
        second.exec("DROP TABLE driver_transaction_owned")
        second.exec("DROP TABLE driver_transaction_owners")
      end
    end
  end

  # What the database says of a savepoint that it does not have.
  def self.no_savepoint(name : String) : String
    case CURRENT_ADAPTER
    when "pg"    then %(savepoint "#{name}" does not exist)
    when "mysql" then "SAVEPOINT #{name} does not exist"
    else              "no such savepoint: #{name}"
    end
  end

  # Releases *savepoint* with SQL text, so the database refuses each statement
  # about it that Grant sends. Returns its name.
  def self.take_savepoint_away(connection : DB::Connection, savepoint : Grant::Transaction::Handle) : String
    name = savepoint.savepoint?.should_not(be_nil).name
    # MySQL takes it only unprepared, and the SQLite driver has no such statements.
    release = "RELEASE SAVEPOINT #{name}"
    CURRENT_ADAPTER == "mysql" ? connection.unprepared.exec(release) : connection.exec(release)
    name
  end

  # Expects the error of the first statement about a transaction after
  # `.lose_connection`, which is *on_sqlite* there.
  def self.expect_lost_connection(on_sqlite : String, & : ->) : Nil
    if CURRENT_ADAPTER == "sqlite"
      expect_raises(Grant::StatementInvalid, on_sqlite) { yield }
    else
      expect_raises(Grant::ConnectionFailed, "Could not connect to the database") { yield }
    end
  end

  # A row that `with_deferred_key` lets in and COMMIT refuses.
  def self.write_row_without_owner(connection : DB::Connection) : Nil
    connection.exec("INSERT INTO driver_transaction_owned (owner_id) VALUES (42)")
  end

  # A PostgreSQL schema with a table of its own for the model.
  def self.with_tenant_schema(& : String ->) : Nil
    schema = "driver_transaction_tenant"
    Grant::SchemaTenant.drop_schema(schema, adapter: adapter, cascade: true)
    Grant::SchemaTenant.create_schema(schema, adapter: adapter)
    Grant::SchemaTenant.create_tables(schema, DriverTransactionNote)
    begin
      yield schema
    ensure
      close_what_a_failed_example_left_open
      Grant::SchemaTenant.drop_schema(schema, adapter: adapter, cascade: true)
    end
  end

  # Makes the database refuse the next statement about a transaction: a server
  # because the connection is gone, SQLite because *statement* came before it.
  def self.lose_connection(connection : DB::Connection, statement : String) : Nil
    if CURRENT_ADAPTER == "pg"
      process_id = connection.scalar("SELECT pg_backend_pid()").as(Int32)
      with_second_connection(&.scalar("SELECT pg_terminate_backend(#{process_id}, 10000)")).should be_true
    elsif CURRENT_ADAPTER == "mysql"
      expect_raises(MySql::Connection::PacketError, "Error 1317: Query execution was interrupted") { connection.unprepared.exec("KILL CONNECTION_ID()") }
    else
      connection.exec(statement)
    end
  end

  # Nothing is left open: *connection* takes a new crystal-db transaction and a
  # save, each of which is stored at once.
  def self.should_take_new_work(connection : DB::Connection) : Nil
    DriverTransactionNote.transaction_open?.should be_false
    before = stored
    connection.transaction { write_raw(connection, "~next raw") }
    stored.should eq(before + ["~next raw"])
    DriverTransactionNote.create!(body: "~next save")
    stored.should eq(before + ["~next raw", "~next save"])
  end
end
