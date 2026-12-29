require "log/spec"
require "../../support/tenant_pool"

private ACME = TenantPool::ACME
private BETA = TenantPool::BETA

private LEFT_OPEN = "begin_transaction was still open when the block that lent its connection ended"

private class BlockError < Grant::ErrorBase
end

private enum Place
  BeforeTheBlocks
  Outer
  Inner
  AfterTheBlocks
end

private enum Ending
  Rollback
  Commit
  # A deferred foreign key fails at COMMIT, or a statement failed before it.
  CommitRefusedForAKey
  CommitRefusedAfterAFailure
end

private def end_handle(pool : TenantPool, handle : Grant::Transaction::Handle, ending : Ending) : Nil
  case ending
  in .rollback? then handle.rollback
  in .commit?   then handle.commit
  in .commit_refused_for_a_key?
    pool.execute(TenantPool::MISSING_PARENT)
    expect_raises(Grant::InvalidForeignKey, "tenant_path_parts") { handle.commit }
  in .commit_refused_after_a_failure?
    expect_raises(Grant::StatementInvalid, "division by zero") { pool.execute("SELECT 1/0") }
    if handle.savepoint?
      expect_raises(Grant::StatementInvalid, "current transaction is aborted") { handle.commit }
      handle.open?.should be_true
      handle.rollback
    else
      expect_raises(Grant::Transaction::AbortedError, "The transaction was rolled back") { handle.commit }
    end
  end
  handle.open?.should be_false
end

# Opens a handle at one place around or in BETA's block inside ACME's block and ends
# it at another, and stores a row after each step.
private def visit(pool : TenantPool, opened : Place, ended : Place, ending : Ending) : Nil
  handle = nil.as(Grant::Transaction::Handle?)
  step = ->(place : Place, schema : String, label : String) : Nil do
    if ended == place && (open = handle)
      end_handle(pool, open, ending)
    end
    pool.current_schema.should eq(schema)
    pool.store(label)
  end

  handle = pool.begin_transaction if opened.before_the_blocks?
  pool.in_tenant(ACME) do
    handle = pool.begin_transaction if opened.outer?
    pool.store("first")
    pool.in_tenant(BETA) do
      handle = pool.begin_transaction if opened.inner?
      pool.store("inner")
      step.call(Place::Inner, BETA, "end of inner")
    end
    step.call(Place::Outer, ACME, "end of outer")
  end
  step.call(Place::AfterTheBlocks, "public", "after")
end

# Takes every way to end the handle, with one connection and with two. A commit keeps
# all rows. Gives the rows of ACME and of BETA that each of the other endings leaves.
private def rows_after_undoing(opened : Place, ended : Place, savepoint : Bool = false) : Tuple(Array(String), Array(String))
  list_of_rows_left = [] of Tuple(Array(String), Array(String))
  {1_u8, 2_u8}.each do |connections|
    Ending.each do |ending|
      # A savepoint checks no deferred key.
      next if savepoint && ending.commit_refused_for_a_key?

      TenantPool.open(connections) do |pool|
        if savepoint
          pool.transaction { visit(pool, opened, ended, ending) }
        else
          visit(pool, opened, ended, ending)
        end
        rows = {pool.stored(ACME), pool.stored(BETA)}
        if ending.commit?
          rows.should eq({["first", "end of outer"], ["inner", "end of inner"]})
        else
          list_of_rows_left << rows
        end
        pool.stored("public").should eq(["after"])
        pool.should_have_default_paths
      end
    end
  end
  list_of_rows_left.uniq!.size.should eq(1)
  list_of_rows_left.first
end

# Runs *work* in a fiber of its own, and gives what it raised.
private def in_a_fiber(&work : ->) : Channel(::Exception?)
  finished = Channel(::Exception?).new(1)
  spawn do
    work.call
    finished.send(nil)
  rescue error
    finished.send(error)
  end
  finished
end

private def wait_for(finished : Channel(::Exception?)) : Nil
  select
  when error = finished.receive
    raise error if error
  when timeout(5.seconds)
    fail "the other fiber did not end"
  end
end

private def returned_handle(pool : TenantPool) : Grant::Transaction::Handle
  pool.in_tenant(ACME) do
    handle = pool.begin_transaction
    pool.store("of acme")
    return handle
  end
end

if {{ (env("CURRENT_ADAPTER") || "sqlite") == "pg" }}
  describe Grant::SchemaTenant do
    before_all { TenantPool.create_tenants }
    after_all { TenantPool.drop_tenants }

    describe "a transaction handle" do
      it "opened and ended in the inner block" do
        rows_after_undoing(Place::Inner, Place::Inner).should eq({["first", "end of outer"], ["end of inner"]})
      end

      it "opened in the inner block and ended in the outer block" do
        rows_after_undoing(Place::Inner, Place::Outer).should eq({["first", "end of outer"], [] of String})
      end

      it "opened in the inner block and ended after the blocks" do
        rows_after_undoing(Place::Inner, Place::AfterTheBlocks).should eq({["first"], [] of String})
      end

      it "opened in the outer block and ended in the inner block" do
        rows_after_undoing(Place::Outer, Place::Inner).should eq({["end of outer"], ["end of inner"]})
      end

      it "opened and ended in the outer block" do
        rows_after_undoing(Place::Outer, Place::Outer).should eq({["end of outer"], [] of String})
      end

      it "opened in the outer block and ended after the blocks" do
        rows_after_undoing(Place::Outer, Place::AfterTheBlocks).should eq({[] of String, [] of String})
      end

      it "opened before the blocks and ended after them" do
        rows_after_undoing(Place::BeforeTheBlocks, Place::AfterTheBlocks).should eq({[] of String, [] of String})
      end
    end

    describe "a savepoint handle" do
      it "of the inner block, ended in the inner block" do
        rows_after_undoing(Place::Inner, Place::Inner, savepoint: true).should eq({["first", "end of outer"], ["end of inner"]})
      end

      it "of the inner block, ended in the outer block" do
        rows_after_undoing(Place::Inner, Place::Outer, savepoint: true).should eq({["first", "end of outer"], [] of String})
      end

      it "of the inner block, ended after the blocks" do
        rows_after_undoing(Place::Inner, Place::AfterTheBlocks, savepoint: true).should eq({["first"], [] of String})
      end

      it "of the outer block, ended in the inner block" do
        rows_after_undoing(Place::Outer, Place::Inner, savepoint: true).should eq({["end of outer"], ["end of inner"]})
      end

      it "of the outer block, ended in the outer block" do
        rows_after_undoing(Place::Outer, Place::Outer, savepoint: true).should eq({["end of outer"], [] of String})
      end

      it "of the outer block, ended after the blocks" do
        rows_after_undoing(Place::Outer, Place::AfterTheBlocks, savepoint: true).should eq({[] of String, [] of String})
      end

      it "from before the blocks, ended in the inner block" do
        rows_after_undoing(Place::BeforeTheBlocks, Place::Inner, savepoint: true).should eq({["end of outer"], ["end of inner"]})
      end

      it "from before the blocks, ended in the outer block" do
        rows_after_undoing(Place::BeforeTheBlocks, Place::Outer, savepoint: true).should eq({["end of outer"], [] of String})
      end

      it "from before the blocks, ended after them" do
        rows_after_undoing(Place::BeforeTheBlocks, Place::AfterTheBlocks, savepoint: true).should eq({[] of String, [] of String})
      end

      it "of the block, ended after a savepoint that began after the block" do
        TenantPool.open do |pool|
          pool.transaction do
            first = pool.in_tenant(ACME) { pool.begin_transaction }
            second = pool.begin_transaction
            second.rollback
            first.rollback
            pool.current_schema.should eq("public")
            pool.store("of public")
          end
          pool.stored(ACME).should be_empty
          pool.stored("public").should eq(["of public"])
          pool.should_have_default_paths
        end
      end

      it "runs its after_rollback block in the block that uses the connection" do
        TenantPool.open do |pool|
          pool.in_tenant(ACME) do
            pool.transaction do
              handle = pool.in_tenant(BETA) { pool.begin_transaction }
              handle.after_rollback { pool.store("told") }
              handle.rollback
            end
          end
          pool.stored(ACME).should eq(["told"])
          pool.stored(BETA).should be_empty
          pool.should_have_default_paths
        end
      end
    end

    describe "a transaction that owns the connection of the block" do
      it "refuses commit and rollback in the block, and accepts them after it" do
        {Ending::Commit, Ending::Rollback}.each do |ending|
          TenantPool.open do |pool|
            handle = pool.begin_transaction
            pool.store("before")
            pool.in_tenant(ACME) do
              expect_raises(Grant::Transaction::TenantBlockOpenError, %(the tenant block of "#{ACME}" still uses its connection)) do
                ending.commit? ? handle.commit : handle.rollback
              end
              handle.open?.should be_true
              pool.current_schema.should eq(ACME)
              pool.store("of acme")
            end
            end_handle(pool, handle, ending)
            pool.stored(ACME).should eq(ending.commit? ? ["of acme"] : [] of String)
            pool.stored("public").should eq(ending.commit? ? ["before"] : [] of String)
            pool.should_have_default_paths
          end
        end
      end

      it "names the innermost of nested blocks" do
        TenantPool.open do |pool|
          handle = pool.begin_transaction
          pool.in_tenant(ACME) do
            pool.in_tenant(BETA) do
              expect_raises(Grant::Transaction::TenantBlockOpenError, %(the tenant block of "#{BETA}" still uses its connection)) { handle.commit }
              pool.store("of beta")
            end
            pool.store("of acme")
          end
          handle.commit
          pool.stored(ACME).should eq(["of acme"])
          pool.stored(BETA).should eq(["of beta"])
          pool.should_have_default_paths
        end
      end

      it "that outlived one tenant's block, refuses to end in the next one" do
        TenantPool.open do |pool|
          handle = pool.in_tenant(ACME) { pool.begin_transaction.tap { pool.store("of acme") } }
          pool.in_tenant(BETA) do
            expect_raises(Grant::Transaction::TenantBlockOpenError, %(the tenant block of "#{BETA}" still uses its connection)) { handle.commit }
            pool.store("of beta")
          end
          handle.commit
          pool.stored(ACME).should eq(["of acme"])
          pool.stored(BETA).should eq(["of beta"])
          pool.should_have_default_paths
        end
      end

      it "ends in a block that uses another connection" do
        TenantPool.open(2_u8) do |pool|
          handle = pool.begin_transaction
          pool.store("before")
          pool.transaction(independent: true) do
            pool.in_tenant(ACME) do
              handle.commit
              pool.current_schema.should eq(ACME)
              pool.store("of acme")
            end
          end
          pool.stored(ACME).should eq(["of acme"])
          pool.stored("public").should eq(["before"])
          pool.should_have_default_paths
        end
      end

      it "keeps the connection from another fiber that waits for one" do
        TenantPool.open do |pool|
          handle = pool.begin_transaction
          finished = nil.as(Channel(::Exception?)?)
          pool.in_tenant(ACME) do
            finished = in_a_fiber { pool.in_tenant(BETA) { pool.store("of beta") } }
            expect_raises(Grant::Transaction::TenantBlockOpenError, ACME) { handle.rollback }
            sleep 50.milliseconds
            pool.stored(BETA).should be_empty
            pool.store("of acme")
          end
          handle.commit
          finished.try { |channel| wait_for(channel) }
          pool.stored(ACME).should eq(["of acme"])
          pool.stored(BETA).should eq(["of beta"])
          pool.should_have_default_paths
        end
      end
    end

    describe "a failed statement before the end" do
      it "leaves the inner block, and the outer block goes on after the handle's rollback" do
        TenantPool.open do |pool|
          pool.in_tenant(ACME) do
            handle = nil.as(Grant::Transaction::Handle?)
            expect_raises(Grant::PQ::PQError, "current transaction is aborted") do
              pool.in_tenant(BETA) do
                handle = pool.begin_transaction
                pool.store("undone")
                pool.execute("SELECT 1/0")
              end
            end
            handle.try(&.rollback)
            pool.current_schema.should eq(ACME)
            pool.store("of acme")
          end
          pool.stored(ACME).should eq(["of acme"])
          pool.stored(BETA).should be_empty
          pool.should_have_default_paths
        end
      end

      it "does the same with a savepoint handle, and the transaction keeps its other work" do
        TenantPool.open do |pool|
          pool.in_tenant(ACME) do
            pool.transaction do
              pool.store("kept")
              handle = nil.as(Grant::Transaction::Handle?)
              expect_raises(Grant::PQ::PQError, "current transaction is aborted") do
                pool.in_tenant(BETA) do
                  handle = pool.begin_transaction
                  pool.store("undone")
                  pool.execute("SELECT 1/0")
                end
              end
              handle.try(&.rollback)
              pool.current_schema.should eq(ACME)
              pool.store("of acme")
            end
          end
          pool.stored(ACME).should eq(["kept", "of acme"])
          pool.stored(BETA).should be_empty
          pool.should_have_default_paths
        end
      end

      it "does the same when the inner block rescued the statement's error" do
        TenantPool.open do |pool|
          pool.in_tenant(ACME) do
            handle = nil.as(Grant::Transaction::Handle?)
            expect_raises(Grant::PQ::PQError, "current transaction is aborted") do
              pool.in_tenant(BETA) do
                handle = pool.begin_transaction
                expect_raises(Grant::StatementInvalid, "division by zero") { pool.execute("SELECT 1/0") }
              end
            end
            handle.try(&.rollback)
            pool.current_schema.should eq(ACME)
            pool.store("of acme")
          end
          pool.stored(ACME).should eq(["of acme"])
          pool.stored(BETA).should be_empty
          pool.should_have_default_paths
        end
      end

      it "leaves the only block, and the handle's rollback gives the connection back" do
        TenantPool.open do |pool|
          handle = nil.as(Grant::Transaction::Handle?)
          expect_raises(Grant::StatementInvalid, "current transaction is aborted") do
            pool.in_tenant(ACME) do
              handle = pool.begin_transaction
              pool.store("undone")
              pool.execute("SELECT 1/0")
            end
          end
          handle.try(&.rollback)
          pool.stored(ACME).should be_empty
          pool.should_have_default_paths
        end
      end

      it "leaves a block inside the transaction, and the handle's rollback gives the connection back" do
        TenantPool.open do |pool|
          handle = pool.begin_transaction
          expect_raises(Grant::PQ::PQError, "current transaction is aborted") do
            pool.in_tenant(ACME) do
              pool.store("undone")
              pool.execute("SELECT 1/0")
            end
          end
          handle.rollback
          pool.stored(ACME).should be_empty
          pool.should_have_default_paths
        end
      end
    end

    describe "a path that cannot be set after the rollback" do
      it "closes the connection, and the block refuses every further statement" do
        TenantPool.open do |pool|
          used = nil.as(Grant::PG::Connection?)
          expect_raises(Grant::SchemaTenantResetError, "Could not reset PostgreSQL search_path before returning the tenant connection") do
            pool.in_tenant(ACME) do
              handle = pool.in_tenant(BETA) { pool.begin_transaction }
              used = pool.connection
              pool.connection.refused_statement = %(SET search_path TO "#{ACME}")
              expect_raises(Grant::SchemaTenantResetError, "Could not set PostgreSQL search_path after a rollback: refused by the example") { handle.rollback }
              handle.open?.should be_false
              expect_raises(Grant::SchemaTenantResetError, "is no longer usable") { pool.store("lost") }
            end
          end
          used.try(&.closed?).should be_true
          pool.stored(ACME).should be_empty
          pool.stored(BETA).should be_empty
          pool.should_have_default_paths
        end
      end

      it "leaves a block on another connection in use" do
        TenantPool.open(2_u8) do |pool|
          used = nil.as(Grant::PG::Connection?)
          expect_raises(Grant::ConnectionFailed, "Could not connect to the database") do
            pool.transaction do
              pool.in_tenant(BETA) { pool.store("undone") }
              handle = pool.begin_transaction
              used = pool.connection
              pool.connection.refused_statement = "RESET search_path"
              pool.transaction(independent: true) do
                pool.in_tenant(ACME) do
                  expect_raises(Grant::SchemaTenantResetError, "Could not set PostgreSQL search_path after a rollback: refused by the example") { handle.rollback }
                  pool.current_schema.should eq(ACME)
                  pool.store("of acme")
                end
              end
            end
          end
          used.try(&.closed?).should be_true
          pool.stored(ACME).should eq(["of acme"])
          pool.stored(BETA).should be_empty
          pool.should_have_default_paths
        end
      end

      it "closes the connection when it goes back to the pool" do
        TenantPool.open do |pool|
          handle = pool.in_tenant(ACME) { pool.begin_transaction }
          used = pool.connection
          used.refused_statement = "RESET search_path"
          handle.rollback
          used.closed?.should be_true
          pool.should_have_default_paths
        end
      end

      it "gives the closed connection back when the server ends the session before the ROLLBACK" do
        TenantPool.open do |pool|
          handle = pool.in_tenant(ACME) { pool.begin_transaction.tap { pool.store("undone") } }
          used = pool.connection
          pool.execute("SET LOCAL idle_in_transaction_session_timeout = '20ms'")
          sleep 200.milliseconds
          expect_raises(Grant::ConnectionFailed, "Could not connect to the database") { handle.rollback }
          handle.open?.should be_false
          used.closed?.should be_true
          pool.stored(ACME).should be_empty
          pool.should_have_default_paths
        end
      end

      it "logs no refusal for a connection that the pool closes because of its age" do
        TenantPool.open do |pool|
          pool.adapter.max_age = Time::Span.zero
          used = nil.as(Grant::PG::Connection?)
          ::Log.capture("grant.*", :warn) do |logs|
            pool.transaction { pool.in_tenant(ACME) { used = pool.connection } }
            logs.empty
          end
          used.try(&.closed?).should be_true
          pool.should_have_default_paths
        end
      end
    end

    describe "a savepoint of another connection than the block's" do
      it "leaves both paths alone when it is rolled back" do
        TenantPool.open(2_u8) do |pool|
          pool.transaction do
            handle = pool.begin_transaction
            pool.transaction(independent: true) do
              pool.in_tenant(ACME) do
                handle.rollback
                pool.current_schema.should eq(ACME)
                pool.store("of acme")
              end
            end
            pool.current_schema.should eq("public")
            pool.store("of public")
          end
          pool.stored(ACME).should eq(["of acme"])
          pool.stored("public").should eq(["of public"])
          pool.should_have_default_paths
        end
      end
    end

    describe "a handle that nobody ended" do
      it "goes on after the block when Grant opened it, and is rolled back there when crystal-db did" do
        TenantPool.open(2_u8) do |pool|
          list_of_kept = [] of Grant::Transaction::Handle
          list_of_undone = [] of DB::Transaction
          pool.in_tenant(ACME) do
            list_of_kept << pool.begin_transaction
            pool.store("of Grant's handle")
          end
          pool.adapter.pool_stat.busy.should eq(1)

          # The transaction on the fiber is Grant's, so another fiber takes the other connection.
          error = in_a_fiber do
            pool.in_tenant(ACME) do
              list_of_undone << pool.connection.begin_transaction
              pool.store("of the driver")
            end
          end.receive
          error.should be_a(Grant::Transaction::LeftOpenError)
          error.try(&.message).to_s.should contain(LEFT_OPEN)
          list_of_undone.map(&.closed?).should eq([true])
          pool.adapter.pool_stat.busy.should eq(1)

          list_of_kept.map(&.open?).should eq([true])
          list_of_kept.each(&.commit)
          pool.stored(ACME).should eq(["of Grant's handle"])
          pool.should_have_default_paths
        end
      end

      it "keeps its connection out of the pool, and the others have the default path" do
        TenantPool.open(2_u8) do |pool|
          handle = pool.in_tenant(ACME) { pool.begin_transaction.tap { pool.store("not committed") } }
          pool.adapter.pool_stat.busy.should eq(1)
          pool.adapter.open_pool_connection(&.query_one("SHOW search_path", as: String)).should eq(%("$user", public))
          pool.stored(ACME).should be_empty
          handle.rollback
          pool.should_have_default_paths
        end
      end

      it "gives a closed connection back" do
        TenantPool.open do |pool|
          handle = nil.as(Grant::Transaction::Handle?)
          expect_raises(Grant::SchemaTenantResetError, "Could not reset PostgreSQL search_path before returning the tenant connection") do
            pool.in_tenant(ACME) do
              handle = pool.begin_transaction
              pool.connection.close
            end
          end
          pool.adapter.pool_stat.busy.should eq(0)
          expect_raises(Grant::ConnectionFailed, "Could not connect to the database") { handle.try(&.rollback) }
          handle.try(&.open?).should be_false
          pool.should_have_default_paths
        end
      end
    end

    describe "SQL text that opens or ends a transaction" do
      it "gives the default path back after a savepoint that outlived its block" do
        TenantPool.open do |pool|
          pool.transaction do
            pool.in_tenant(ACME) { pool.execute("SAVEPOINT by_text") }
            pool.execute("ROLLBACK TO SAVEPOINT by_text")
          end
          pool.stored(ACME).should be_empty
          pool.should_have_default_paths
        end
      end

      it "closes the connection when the server refuses the default path then" do
        TenantPool.open do |pool|
          used = nil.as(Grant::PG::Connection?)
          pool.transaction do
            pool.in_tenant(ACME) { pool.execute("SAVEPOINT by_text") }
            pool.execute("ROLLBACK TO SAVEPOINT by_text")
            used = pool.connection
            pool.connection.refused_statement = "RESET search_path"
          end
          used.try(&.closed?).should be_true
          pool.should_have_default_paths
        end
      end

      it "closes the connection for a transaction that is still open when it goes back to the pool" do
        TenantPool.open do |pool|
          used = nil.as(Grant::PG::Connection?)
          # The tenant's block has ended. This BEGIN belongs to `with_connection`.
          expect_raises(Grant::Transaction::LeftOpenError, "A SQL transaction was still open when the block ended. The connection was closed.") do
            pool.adapter.with_connection do
              pool.transaction { pool.in_tenant(ACME) { pool.store("of acme") } }
              used = pool.connection
              pool.execute("BEGIN")
              pool.store("undone")
            end
          end
          used.try(&.closed?).should be_true
          pool.stored(ACME).should eq(["of acme"])
          pool.stored("public").should be_empty
          pool.should_have_default_paths
        end
      end

      it "gives the default path back after a transaction that the block ended" do
        {"COMMIT", "ROLLBACK"}.each do |ending|
          TenantPool.open do |pool|
            pool.in_tenant(ACME) do
              pool.execute("BEGIN")
              pool.store("of acme")
              pool.execute(ending)
            end
            pool.stored(ACME).should eq(ending == "COMMIT" ? ["of acme"] : [] of String)
            pool.should_have_default_paths
          end
        end
      end

      it "gives the default path back after a ROLLBACK in another block than the BEGIN" do
        TenantPool.open do |pool|
          pool.in_tenant(ACME) do
            pool.in_tenant(BETA) do
              pool.execute("BEGIN")
              pool.store("undone")
            end
            pool.execute("ROLLBACK")
          end
          pool.stored(ACME).should be_empty
          pool.stored(BETA).should be_empty
          pool.should_have_default_paths
        end
      end

      it "raises for a transaction that is still open at the end of the block, and undoes it" do
        TenantPool.open do |pool|
          expect_raises(Grant::SchemaTenantResetError, "a transaction that began with SQL text in the block is still open") do
            pool.in_tenant(ACME) do
              pool.execute("BEGIN")
              pool.store("undone")
            end
          end
          pool.stored(ACME).should be_empty
          pool.should_have_default_paths
        end
      end

      it "raises the block's own error then, with the other beside it" do
        TenantPool.open do |pool|
          raised = expect_raises(BlockError, "of the block") do
            pool.in_tenant(ACME) do
              pool.execute("BEGIN")
              pool.store("undone")
              raise BlockError.new("of the block")
            end
          end
          raised.cleanup_error.should be_a(Grant::SchemaTenantResetError)
          pool.stored(ACME).should be_empty
          pool.should_have_default_paths
        end
      end

      it "closes the connection when a statement failed in that transaction" do
        TenantPool.open do |pool|
          used = nil.as(Grant::PG::Connection?)
          expect_raises(Grant::StatementInvalid, "current transaction is aborted") do
            pool.in_tenant(ACME) do
              used = pool.connection
              pool.execute("BEGIN")
              pool.store("undone")
              pool.execute("SELECT 1/0")
            end
          end
          used.try(&.closed?).should be_true
          pool.stored(ACME).should be_empty
          pool.should_have_default_paths
        end
      end
    end

    describe "`with_connection` and a tenant's block" do
      it "gives the block's connection inside such a transaction, before and after its end" do
        TenantPool.open do |pool|
          pool.in_tenant(ACME) do
            handle = pool.in_tenant(BETA) { pool.begin_transaction }
            pool.adapter.with_connection do |connection|
              connection.query_one("SELECT current_schema()", as: String).should eq(ACME)
              handle.rollback
              connection.query_one("SELECT current_schema()", as: String).should eq(ACME)
              pool.store("of acme")
            end
          end
          pool.stored(ACME).should eq(["of acme"])
          pool.stored(BETA).should be_empty
          pool.should_have_default_paths
        end
      end

      it "holds the connection of a transaction that ends in a tenant's block" do
        TenantPool.open do |pool|
          pool.adapter.with_connection do
            handle = pool.begin_transaction
            pool.in_tenant(ACME) do
              handle.rollback
              pool.current_schema.should eq(ACME)
              handle = pool.begin_transaction
              pool.store("undone")
            end
            handle.rollback
            pool.current_schema.should eq("public")
            pool.store("of public")
          end
          pool.stored(ACME).should be_empty
          pool.stored("public").should eq(["of public"])
          pool.should_have_default_paths
        end
      end

      it "keeps the app's own path on a connection that no tenant's block used" do
        TenantPool.open do |pool|
          pool.adapter.with_connection do
            pool.execute("SET search_path TO #{BETA}")
            pool.begin_transaction.rollback
            pool.current_schema.should eq(BETA)
          end
          pool.current_schema.should eq(BETA)
        end
      end

      it "rolls back a transaction that a tenant's block used and that is still open at its end" do
        TenantPool.open do |pool|
          expect_raises(Grant::Transaction::LeftOpenError, LEFT_OPEN) do
            pool.adapter.with_connection do
              pool.begin_transaction
              pool.in_tenant(ACME) { pool.store("undone") }
            end
          end
          pool.adapter.pool_stat.busy.should eq(0)
          pool.stored(ACME).should be_empty
          pool.should_have_default_paths
        end
      end
    end

    describe "a block that is left early" do
      it "keeps the outer path after `break`" do
        TenantPool.open do |pool|
          pool.in_tenant(ACME) do
            handle = nil.as(Grant::Transaction::Handle?)
            pool.in_tenant(BETA) do
              handle = pool.begin_transaction
              pool.store("undone")
              break
            end
            handle.try(&.rollback)
            pool.current_schema.should eq(ACME)
            pool.store("of acme")
          end
          pool.stored(ACME).should eq(["of acme"])
          pool.stored(BETA).should be_empty
          pool.should_have_default_paths
        end
      end

      it "gives the connection back once after `return`" do
        TenantPool.open do |pool|
          handle = returned_handle(pool)
          pool.stored(ACME).should be_empty
          handle.commit
          pool.stored(ACME).should eq(["of acme"])
          pool.should_have_default_paths
        end
      end
    end

    describe "two fibers" do
      it "keep their own tenants when each ends a handle in another block" do
        TenantPool.open(2_u8) do |pool|
          list_of_fibers = { {ACME, BETA}, {BETA, ACME} }.map do |(outer, inner)|
            in_a_fiber do
              pool.in_tenant(outer) do
                handle = pool.in_tenant(inner) { pool.begin_transaction.tap { pool.store("undone") } }
                sleep 10.milliseconds
                handle.rollback
                sleep 10.milliseconds
                pool.current_schema.should eq(outer)
                pool.store("of #{outer}")
              end
            end
          end
          list_of_fibers.each { |finished| wait_for(finished) }
          pool.stored(ACME).should eq(["of #{ACME}"])
          pool.stored(BETA).should eq(["of #{BETA}"])
          pool.should_have_default_paths
        end
      end

      it "keep the block's path when the other fiber rolls the savepoint back" do
        TenantPool.open do |pool|
          pool.transaction do
            pool.in_tenant(ACME) do
              handle = pool.begin_transaction
              pool.in_tenant(BETA) do
                wait_for(in_a_fiber { handle.rollback })
                pool.current_schema.should eq(BETA)
                pool.store("of beta")
              end
            end
          end
          pool.stored(ACME).should be_empty
          pool.stored(BETA).should eq(["of beta"])
          pool.should_have_default_paths
        end
      end

      it "get the refusal also in the other fiber while a block uses the connection" do
        TenantPool.open do |pool|
          handle = pool.begin_transaction
          pool.in_tenant(ACME) do
            expect_raises(Grant::Transaction::TenantBlockOpenError, %(the tenant block of "#{ACME}" still uses its connection)) do
              wait_for(in_a_fiber { handle.rollback })
            end
            pool.store("of acme")
          end
          handle.commit
          pool.stored(ACME).should eq(["of acme"])
          pool.should_have_default_paths
        end
      end
    end
  end

  describe Grant::Adapter::Pg do
    before_all { TenantPool.create_tenants }
    after_all { TenantPool.drop_tenants }

    describe "#transaction_open?" do
      it "is false outside a transaction" do
        TenantPool.open do |pool|
          pool.adapter.transaction_open?(pool.connection).should be_false
        end
      end

      context "at the boundary: a transaction whose last statement failed" do
        it "is true, before and after that statement" do
          TenantPool.open do |pool|
            pool.adapter.with_connection do |connection|
              connection.exec("BEGIN")
              pool.adapter.transaction_open?(connection).should be_true
              expect_raises(Grant::PQ::PQError, "division by zero") { connection.exec("SELECT 1/0") }
              pool.adapter.transaction_open?(connection).should be_true
              connection.exec("ROLLBACK")
            end
            pool.should_have_default_paths
          end
        end
      end

      context "just past the boundary: after the ROLLBACK" do
        it "is false again" do
          TenantPool.open do |pool|
            pool.adapter.with_connection do |connection|
              connection.exec("BEGIN")
              connection.exec("ROLLBACK")
              pool.adapter.transaction_open?(connection).should be_false
            end
          end
        end
      end
    end
  end

  describe Grant::Transaction do
    before_all { TenantPool.create_tenants }
    after_all { TenantPool.drop_tenants }

    describe ".keep_connection?" do
      it "is true while a handle of this fiber is open on the connection, which its end gives back" do
        TenantPool.open do |pool|
          handle = pool.in_tenant(ACME) do
            pool.begin_transaction.tap do
              pool.store("undone")
              Grant::Transaction.keep_connection?(pool.connection).should be_true
            end
          end
          pool.adapter.pool_stat.busy.should eq(1)
          handle.rollback
          pool.should_have_default_paths
        end
      end

      context "at the boundary: the handle has ended" do
        it "is false for the ended handle" do
          TenantPool.open do |pool|
            pool.adapter.with_connection do |connection|
              pool.begin_transaction.rollback
              Grant::Transaction.keep_connection?(connection).should be_false
            end
            pool.should_have_default_paths
          end
        end
      end

      context "just past the boundary: crystal-db opened the transaction" do
        it "is false, and the end of the block undoes it" do
          TenantPool.open do |pool|
            expect_raises(Grant::Transaction::LeftOpenError, LEFT_OPEN) do
              pool.in_tenant(ACME) do
                pool.connection.begin_transaction
                pool.store("undone")
                Grant::Transaction.keep_connection?(pool.connection).should be_false
              end
            end
            pool.stored(ACME).should be_empty
            pool.should_have_default_paths
          end
        end
      end

      context "just past the boundary: the connection is closed" do
        it "is false, and the handle cannot commit" do
          TenantPool.open do |pool|
            pool.adapter.with_connection do |connection|
              handle = pool.begin_transaction
              pool.store("lost")
              connection.close
              Grant::Transaction.keep_connection?(connection).should be_false
              expect_raises(Grant::ConnectionFailed, "Could not connect to the database") { handle.commit }
            end
            pool.stored("public").should be_empty
            pool.should_have_default_paths
          end
        end
      end
    end
  end
end
