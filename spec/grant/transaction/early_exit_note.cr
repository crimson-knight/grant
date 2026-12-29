require "file_utils"

# A model on a connection of its own. On SQLite every example gets a new file.
# The committed rows are read through a second adapter with its own pool, so a
# row that only the first connection can see does not count as stored.
class EarlyExitNote < Grant::Base
  connection early_exit
  table early_exit_notes

  column id : Int64, primary: true
  column body : String

  def self.add(body : String) : Bool
    new(body: body).save
  end
end

module EarlyExitDatabase
  ADAPTER_CLASS = {
    "pg"     => Grant::Adapter::Pg,
    "mysql"  => Grant::Adapter::Mysql,
    "sqlite" => Grant::Adapter::Sqlite,
  }[CURRENT_ADAPTER]

  class_getter url : String = ADAPTER_URL

  def self.prepare(& : ->) : Nil
    directory = nil.as(String?)
    if CURRENT_ADAPTER == "sqlite"
      directory = File.tempname("grant-early-exit")
      Dir.mkdir_p(directory)
      @@url = "sqlite3:#{File.join(directory, "notes.sqlite3")}"
    end
    Grant::ConnectionRegistry.establish_connection(database: "early_exit", adapter: ADAPTER_CLASS, url: url, role: :primary)
    EarlyExitNote.migrator.drop_and_create
    begin
      yield
    ensure
      # An example that fails can leave its transaction on this fiber's stack
      # and its locks on the connection, for which the DROP TABLE would wait.
      left_open = Grant::Transaction.current_connection?(EarlyExitNote.adapter)
      Grant::Transaction.clear_fiber_stack
      left_open.close if left_open
      EarlyExitNote.adapter.database.close
      if directory
        FileUtils.rm_rf(directory)
      else
        with_second_connection(&.exec("DROP TABLE early_exit_notes"))
      end
    end
  end

  def self.with_second_connection(& : DB::Database -> T) : T forall T
    second = ADAPTER_CLASS.new(name: "early_exit_second", url: url)
    begin
      yield second.database
    ensure
      second.database.close
    end
  end

  # The committed bodies, oldest first.
  def self.stored(table : String = "early_exit_notes") : Array(String)
    with_second_connection(&.query_all("SELECT body FROM #{table} ORDER BY id", as: String))
  end

  # Runs *statement* on the open transaction's own connection.
  def self.send_raw(statement : String) : Nil
    connection = open_connection
    CURRENT_ADAPTER == "mysql" ? connection.unprepared.exec(statement) : connection.exec(statement)
  end

  # The connection that the open transaction holds.
  def self.open_connection : DB::Connection
    Grant::Transaction.current_connection?(EarlyExitNote.adapter) || raise "no open transaction"
  end

  # Nothing is left open: the stack is empty, a save commits at once, and a new
  # transaction is a real one.
  def self.should_be_settled : Nil
    EarlyExitNote.transaction_open?.should be_false
    before = stored
    EarlyExitNote.add("after").should be_true
    stored.should eq(before + ["after"])
    EarlyExitNote.transaction { EarlyExitNote.add("next transaction") }
    stored.should eq(before + ["after", "next transaction"])
  end
end
