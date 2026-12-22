require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"

# While our specs run, a page of a connection's files that is read without a
# lock raises, also one from the cache and one of a file with a rollback
# journal. In an app only a page read from a file in WAL mode does. A
# statement that forgets to name a file it reads fails here instead of
# answering with old rows. The TEMP database is left out by name: no other
# connection can reach it, so C and Grant read it without a lock.
class Grant::SQLiteEngine::Pager
  # Set for main and the attached files of a connection the driver opened.
  property? requires_a_lock = false

  def read_page(page_number : UInt32) : Bytes
    if @requires_a_lock && @file && @read_depth == 0 && !@in_write_transaction
      raise Grant::SQLiteEngine::Error.new("strict reads: page #{page_number} read without a lock")
    end
    previous_def
  end
end

class Grant::SQLiteEngine::Query::Session
  def attach(file : String, name : String) : Nil
    previous_def
    @list_of_attached.last[1].pager.requires_a_lock = true if @database.pager.requires_a_lock?
  end
end

class Grant::SQLite3::Engine::GrantEngine
  class Database
    def initialize(engine_database : Grant::SQLiteEngine::Database)
      previous_def
      engine_database.pager.requires_a_lock = true
    end
  end
end
