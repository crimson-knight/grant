require "db"

module Grant
  # A point-in-time view of one connection pool, read without locking the
  # connection registry or the pool.
  #
  # `size` is the pool's maximum (0 means unlimited), `connections` the open
  # connections, `busy` those checked out, `idle` those available, and
  # `waiting` the fibers currently blocked in a checkout.
  #
  # Mirrors ActiveRecord's `connection_pool.stat`.
  record PoolStat,
    size : Int32,
    connections : Int32,
    busy : Int32,
    idle : Int32,
    waiting : Int32,
    in_flight : Int32 do
    # True when every connection the pool may open is checked out.
    def exhausted? : Bool
      size > 0 && idle == 0 && connections >= size
    end
  end

  module Adapter
    # Rules for when Grant may run a database call a second time.
    module PoolSupport
      # The longest pause between two attempts, so a pool stampede backs off
      # without ever sleeping for long.
      MAX_BACKOFF = 5.seconds

      private START = Time.instant

      private WORDS_WITHOUT_A_TRANSACTION = {"select", "insert", "update", "delete", "replace", "with", "show", "explain"}

      # Milliseconds since the process started, on the monotonic clock. Cheap to
      # store in an atomic and immune to wall-clock changes.
      def self.ticks : Int64
        (Time.instant - START).total_milliseconds.to_i64
      end

      # True when *sql* is a plain read that is safe to run again after the
      # connection dropped: `SELECT`, `SHOW`, `EXPLAIN` (but not
      # `EXPLAIN ANALYZE`), or `VALUES`. A `WITH` statement can hide a write,
      # so it never counts. A call without SQL is never retried.
      def self.idempotent_read?(sql : String?) : Bool
        return false unless sql

        start = 0
        while start < sql.bytesize && sql.byte_at(start).chr.ascii_whitespace?
          start += 1
        end
        return false if start >= sql.bytesize

        head = sql.byte_slice(start, Math.min(16, sql.bytesize - start)).downcase
        if head.starts_with?("select") || head.starts_with?("show") || head.starts_with?("values")
          true
        elsif head.starts_with?("explain")
          !sql.byte_slice(start, Math.min(40, sql.bytesize - start)).downcase.includes?("analyze")
        else
          false
        end
      end

      # True when *sql* begins with one of the words after which MySQL is not
      # asked for an open transaction, since none of these statements can begin
      # one that outlives it. Any other statement can, such as `CALL`.
      # :nodoc:
      # collar: none, driver_return_spec.cr checks each word and the inputs beside them.
      def self.leaves_no_transaction?(sql : String) : Bool
        start = 0
        while start < sql.bytesize && sql.byte_at(start).unsafe_chr.ascii_whitespace?
          start += 1
        end
        finish = start
        while finish < sql.bytesize && word_byte?(sql.byte_at(finish))
          finish += 1
        end
        WORDS_WITHOUT_A_TRANSACTION.includes?(sql.byte_slice(start, finish - start).downcase)
      end

      # A letter outside ASCII belongs to the word, so that word is unknown.
      # collar: none, .leaves_no_transaction? alone calls it; driver_return_spec.cr has a word with each kind of byte after it
      private def self.word_byte?(byte : UInt8) : Bool
        byte >= 0x80_u8 || byte === '_' || byte.unsafe_chr.ascii_alphanumeric?
      end

      # The pause before retry number *attempt* (0-based): *base* doubled per
      # attempt, capped at `MAX_BACKOFF`.
      def self.backoff(base : Time::Span, attempt : Int32) : Time::Span
        factor = 1_i64 << Math.min(attempt, 16)
        delay = base * factor
        delay > MAX_BACKOFF ? MAX_BACKOFF : delay
      end
    end
  end
end

# crystal-db keeps every prepared statement of a connection in an unbounded
# hash. Grant bounds it with `statement_limit`: once the cache holds that many
# statements the least recently used one is closed and dropped. A limit of 0
# (the default for a bare crystal-db connection) leaves the cache unbounded.
#
# Eviction is least recently used, not oldest inserted, because a statement
# can still be stepping a result set while its connection prepares others (a
# query issued per row inside a transaction). Closing that statement would
# finalize it under the open result set; recency keeps the statement in use
# at the young end of the cache.
#
# This reopens two crystal-db types on purpose; when the db shard is upgraded,
# compare `DB::StringKeyCache` and `DB::Connection#fetch_or_build_prepared_statement`.
class DB::StringKeyCache(T)
  # Maximum number of cached values; 0 means unbounded.
  property limit : Int32 = 0

  # Number of cached values.
  def size : Int32
    @cache.size
  end

  def fetch(key : String, &) : T
    limit = @limit
    value = @cache.fetch(key, nil)
    if value
      # A bounded cache keeps insertion order as recency order: move a hit to
      # the young end so eviction takes the least recently used statement.
      if limit > 0
        @cache.delete(key)
        @cache[key] = value
      end
      return value
    end

    value = yield
    if limit > 0
      while @cache.size >= limit
        oldest_key = @cache.first_key
        evicted = @cache.delete(oldest_key)
        evicted.close if evicted.responds_to?(:close)
      end
    end
    @cache[key] = value
  end
end

# crystal-db closes a pool by walking its list of connections. A closing
# connection takes itself off that list, so the walk skips every other one and
# leaves it open, and the first error ends it.
#
# This reopens `DB::Pool` on purpose. It was written against crystal-db 0.15.0;
# when the db shard is upgraded, compare `DB::Pool#close`, `#release`, `#delete`
# and `#build_resource`, then name the new version here and in
# `pool_close_spec.cr`.
class DB::Pool(T)
  # Connections that were checked out when the pool was closed.
  @closing_on_release = Set(T).new

  # Set by `#retire`.
  @retired = false

  # Says that the owner of the pool drops it, so nobody can close it later. From
  # now on every connection closes when it is released, also one that the pool
  # opens afterward for a checkout that still waits. The idle connections stay
  # open until `#close`, which the owner calls next.
  def retire : Nil
    sync { @retired = true }
  end

  # Closes every connection of the pool: the idle ones now, and one that is
  # checked out when it is released, so the work on it can finish. The pool
  # stops counting all of them at once and opens new ones for later checkouts.
  #
  # When closing a connection raises, the others are still closed. The first
  # error is raised at the end and any further one is logged. A connection that
  # stays open after its error stays in the pool, so another `close` tries it
  # again. The owner that called `#retire` makes no such call: there, only a
  # checkout that still waits can take that connection and release it again.
  def close : Nil
    # The idle connections are closed without the pool's lock: a closing
    # connection calls back into the pool, and the lock cannot be taken twice.
    closing = sync do
      idle = @idle.to_a
      @total.each do |resource|
        @closing_on_release << resource unless @idle.includes?(resource)
        mark_out_of_pool(resource, true)
      end
      @total.clear
      @idle.clear
      idle
    end

    # A checkout that waits for a full pool has room now. More than
    # @max_pool_size of them would only wait again.
    @max_pool_size.times { break unless wake_waiting_checkout }

    close_each(closing)
  end

  # crystal-db's version, with the first two branches added.
  def release(resource : T) : Nil
    idle_pushed = false
    outlived_its_pool = false

    sync do
      if @closing_on_release.delete(resource)
        outlived_its_pool = true
      elsif @retired
        @total.delete(resource)
        mark_out_of_pool(resource, true)
        outlived_its_pool = true
      elsif resource.responds_to?(:closed?) && resource.closed?
        @total.delete(resource)
      elsif can_increase_idle_pool
        @idle << resource
        if resource.responds_to?(:after_release)
          resource.after_release
        end
        idle_pushed = true
      else
        resource.close
        @total.delete(resource)
      end
    end

    if outlived_its_pool
      begin
        close_or_put_back(resource)
      ensure
        # The connection made room, and more checkouts than `#close` woke may wait.
        wake_waiting_checkout if @retired
      end
    elsif idle_pushed
      select
      when @availability_channel.send(nil)
      else
      end
    end
  end

  # crystal-db's version, for a resource that is still on the pool's lists. A
  # closing connection calls this without the pool's lock. Once Grant took it off
  # the lists there is nothing left to do, and another thread may be changing them
  # for a new connection at that moment.
  def delete(resource : T) : Nil
    return if resource.responds_to?(:grant_out_of_pool?) && resource.grant_out_of_pool?
    previous_def
  end

  # Opens a connection for this pool. crystal-db's version also lists one that is
  # opened for a checkout as idle, until that checkout takes it. Here it belongs
  # to the checkout from the start, so a `#close` in between leaves it open until
  # its release. `@inflight` counts the checkouts that are opening one; it is 0
  # while a new pool fills up. Public like `#delete`, for the examples.
  def build_resource : T
    resource = @factory.call
    sync do
      @total << resource
      @idle << resource if @inflight == 0
    end
    resource
  end

  private def mark_out_of_pool(resource : T, out_of_pool : Bool) : Nil
    resource.grant_out_of_pool = out_of_pool if resource.responds_to?(:grant_out_of_pool=)
  end

  # Tells one checkout that waits for a connection to look again. Returns
  # `false` when none is waiting.
  private def wake_waiting_checkout : Bool
    select
    when @availability_channel.send(nil)
      true
    else
      false
    end
  end

  # Closes every resource of *closing*, also after one raised. The first error is
  # raised at the end; a later one, with *first* false, is logged.
  private def close_each(closing : Array(T), first : Bool = true) : Nil
    while resource = closing.shift?
      close_or_put_back(resource)
    end
  rescue error : ::Exception
    close_each(closing, first: false)
    raise error if first
    Grant::Log.warn(exception: error) { "Closing another connection of the same pool failed" }
  end

  # Closes *resource*, which is on no list of the pool. When that raises and
  # leaves it open, it goes back into the pool as an idle connection.
  private def close_or_put_back(resource : T) : Nil
    resource.close
  rescue error : ::Exception
    unless resource.responds_to?(:closed?) && resource.closed?
      sync do
        mark_out_of_pool(resource, false)
        @total << resource
        @idle << resource
      end
    end
    raise error
  end
end

abstract class DB::Connection
  # True from the moment Grant takes this connection off its pool's lists to
  # close it. `DB::Pool#delete` reads it.
  # :nodoc:
  property? grant_out_of_pool : Bool = false

  # When this connection was opened, on `Grant::Adapter::PoolSupport.ticks`.
  # :nodoc:
  getter grant_opened_ticks : Int64 = Grant::Adapter::PoolSupport.ticks

  # When this connection was last returned to the pool (or opened), on
  # `Grant::Adapter::PoolSupport.ticks`. The adapter compares it with
  # `verify_idle_after` at checkout.
  # :nodoc:
  property grant_last_used_ticks : Int64 = Grant::Adapter::PoolSupport.ticks

  # The text of the statement most recently built on this connection. The
  # adapter reads it when a statement fails and its caller passed no SQL (a
  # helper that calls `Adapter#open` bare), so the error still names the
  # statement. One reference store per statement; nothing is copied.
  # :nodoc:
  getter grant_last_sql : String? = nil

  # The error at which the server rolled back the whole Grant transaction open
  # on this connection, or `nil`. Until that transaction ends, its further
  # statements are refused, since the server would store each on its own.
  # :nodoc:
  getter grant_transaction_ended_by : ::Exception? = nil

  # Reserved before the first BEGIN can yield, including a deferred BEGIN.
  # :nodoc:
  property grant_transaction_owner : Fiber?
  # :nodoc:
  property grant_transaction_state : Grant::Transaction::TransactionState?
  # :nodoc:
  property? grant_lent : Bool = false
  # :nodoc:
  property? grant_needs_probe : Bool = false
  # :nodoc:
  property? grant_discarded : Bool = false

  # True between the `BEGIN` and the end of a Grant transaction.
  # :nodoc:
  getter? grant_in_transaction : Bool = false

  # :nodoc:
  def grant_enter_transaction : Nil
    @grant_transaction_ended_by = nil
    @grant_in_transaction = true
  end

  # :nodoc:
  def grant_leave_transaction : Nil
    @grant_transaction_ended_by = nil
    @grant_in_transaction = false
    @grant_needs_probe = false
  end

  # Notes that the server rolled back the open transaction at *error*. Results in
  # a query cache may hold rows that are gone now.
  # :nodoc:
  def grant_end_transaction_by(error : ::Exception) : Nil
    @grant_transaction_ended_by = error
    Grant::QueryCache.invalidate!
  end

  # Runs *block*, whose statements are sent also after the server ended the
  # transaction: for what belongs to the session, such as a lock it holds. For
  # Grant's own use.
  #
  # :nodoc:
  # collar: none, AdvisoryLock.release, #disable_referential_integrity and the schema loader call it; "#grant_with_session_statements" in deadlock_ends_transaction_spec.cr covers its boundary.
  def grant_with_session_statements(& : -> T) : T forall T
    ended_by = @grant_transaction_ended_by
    @grant_transaction_ended_by = nil
    begin
      yield
    ensure
      @grant_transaction_ended_by ||= ended_by
    end
  end

  # :nodoc:
  # collar: none, driver_return_spec.cr tests raw.exec before and after discard.
  def build(query)
    raise DB::Error.new("Connection discarded after transaction cleanup") if grant_discarded?
    @grant_last_sql = query if query.is_a?(String)
    super
  end

  # Bounds this connection's prepared statement cache; 0 means unbounded.
  def statement_cache_limit=(limit : Int32) : Int32
    @statements_cache.limit = limit
  end

  # Number of prepared statements currently cached on this connection.
  def statement_cache_size : Int32
    @statements_cache.size
  end
end

class Fiber
  # Fiber-local map from an adapter to the connection that its `#with_connection`
  # pinned.
  # :nodoc:
  property grant_pinned_connections : Hash(Grant::Adapter::Base, DB::Connection)?
end
