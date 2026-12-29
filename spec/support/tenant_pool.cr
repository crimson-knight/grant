require "../spec_helper"

# A PostgreSQL pool of a fixed size with two tenants, for the examples about the
# search_path of its connections.
class TenantPool
  ACME    = "grant_tenant_path_acme"
  BETA    = "grant_tenant_path_beta"
  SCHEMAS = {ACME, BETA, "public"}

  # A row whose parent is missing, which PostgreSQL finds at COMMIT.
  MISSING_PARENT = "INSERT INTO tenant_path_parts (row_id) VALUES (-1)"

  getter adapter : Grant::Adapter::Base

  # Runs the block with a new pool of *connections*. A checkout that finds none free
  # raises after a second. The block is captured, so that the pool closes after its
  # last statement (see `Grant::Transaction.run` about `ensure` around a `yield`).
  def self.open(connections : UInt8 = 1_u8, &block : TenantPool ->) : Nil
    pool = new(connections)
    begin
      block.call(pool)
    ensure
      pool.close
    end
  end

  def self.create_tenants : Nil
    drop_tenants
    observe do |observer|
      {ACME, BETA}.each { |schema| observer.exec("CREATE SCHEMA #{schema}") }
      SCHEMAS.each do |schema|
        observer.exec("CREATE TABLE #{schema}.tenant_path_rows (id BIGSERIAL PRIMARY KEY, label TEXT NOT NULL)")
        observer.exec("CREATE TABLE #{schema}.tenant_path_parts (row_id BIGINT REFERENCES #{schema}.tenant_path_rows (id) DEFERRABLE INITIALLY DEFERRED)")
      end
    end
  end

  def self.drop_tenants : Nil
    observe do |observer|
      {ACME, BETA}.each { |schema| observer.exec("DROP SCHEMA IF EXISTS #{schema} CASCADE") }
      observer.exec("DROP TABLE IF EXISTS public.tenant_path_parts, public.tenant_path_rows")
    end
  end

  # Runs the block with a connection of another pool.
  def self.observe(& : DB::Connection -> T) : T forall T
    Grant::ConnectionRegistry.get_adapter(CURRENT_ADAPTER, :writing).open_pool_connection { |connection| yield connection }
  end

  def initialize(@connections : UInt8)
    separator = ADAPTER_URL.includes?('?') ? '&' : '?'
    @adapter = Grant::Adapter::Pg.new("tenant_pool", "#{ADAPTER_URL}#{separator}initial_pool_size=1&max_pool_size=#{@connections}&max_idle_pool_size=#{@connections}&checkout_timeout=1")
    @adapter.verify_idle_after = nil
    TenantPool.observe do |observer|
      SCHEMAS.each { |schema| observer.exec("TRUNCATE #{schema}.tenant_path_rows, #{schema}.tenant_path_parts") }
    end
  end

  def in_tenant(schema : String, & : -> T) : T forall T
    Grant::SchemaTenant.with(schema, adapter: @adapter) { yield }
  end

  def begin_transaction : Grant::Transaction::Handle
    Grant::Transaction.begin_manual(@adapter, Grant::Transaction::Options.new)
  end

  def transaction(independent : Bool = false, & : ->) : Nil
    Grant::Transaction.run(@adapter, Grant::Transaction::Options.new(independent: independent)) { yield }
  end

  def execute(sql : String) : Nil
    @adapter.open(&.exec(sql))
  end

  def store(label : String) : Nil
    execute("INSERT INTO tenant_path_rows (label) VALUES ('#{label}')")
  end

  # The schema that the server looks in first.
  def current_schema : String
    @adapter.open(&.query_one("SELECT current_schema()", as: String))
  end

  def connection : Grant::PG::Connection
    @adapter.open(&.as(Grant::PG::Connection))
  end

  # The labels stored in *schema*, as another connection sees them.
  def stored(schema : String) : Array(String)
    TenantPool.observe(&.query_all("SELECT label FROM #{schema}.tenant_path_rows ORDER BY id", as: String))
  end

  # Every connection is back, has the default path and no transaction, and stores a
  # row in `public`.
  def should_have_default_paths(file = __FILE__, line = __LINE__) : Nil
    before = {stored(ACME), stored(BETA)}
    list_of_connections = Array.new(@connections) { @adapter.database.checkout }
    begin
      list_of_connections.each do |connection|
        connection.query_one("SHOW search_path", as: String).should eq(%("$user", public)), file: file, line: line
        backend = connection.query_one("SELECT pg_backend_pid()", as: Int32)
        TenantPool.observe(&.query_one("SELECT state FROM pg_stat_activity WHERE pid = $1", backend, as: String)).should eq("idle"), file: file, line: line
        connection.exec("INSERT INTO tenant_path_rows (label) VALUES ('next user')")
      end
    ensure
      list_of_connections.each(&.release)
    end
    {stored(ACME), stored(BETA)}.should eq(before), file: file, line: line
    stored("public").count("next user").should eq(@connections), file: file, line: line
    TenantPool.observe(&.exec("DELETE FROM public.tenant_path_rows WHERE label = 'next user'"))
  end

  # Closes the connections, also one that a failed example left in a transaction.
  def close : Nil
    if stack = Fiber.current.grant_transaction_stack
      stack.each(&.raw_connection.close)
      Grant::Transaction.clear_fiber_stack
    end
    @adapter.disconnect!
  end
end

# A server that refuses to set a path, with the error the driver raises for a refused
# statement. No PostgreSQL refuses these, so this stands in for one.
class Grant::PG::Connection
  property refused_statement : String?

  def build(query)
    if (refused = refused_statement) && query.is_a?(String) && query.starts_with?(refused)
      raise Grant::PQ::PQError.new([Grant::PQ::Frame::ErrorResponse::Field.new(:message, "refused by the example", 'M'.ord.to_u8)])
    end
    super
  end
end
