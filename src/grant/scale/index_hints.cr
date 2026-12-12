require "../strict_annotations"

module Grant
  # Raised when an index hint cannot be honored and
  # `Grant.settings.index_hint_mode` is `:strict`.
  #
  # In the default `:warn` mode this is never raised — the query is re-run
  # without the hint instead (hints change the query plan, never the results).
  class UnsupportedIndexHintError < Grant::ErrorBase
  end
end

# A single index hint attached to a query: its *kind* (`:use` / `:force` /
# `:ignore`) and the index names it applies to.
struct Grant::Query::IndexHint
  getter kind : Symbol
  getter names : Array(String)

  def initialize(@kind : Symbol, @names : Array(String))
  end
end

class Grant::Query::Builder(Model)
  # Index hints attached to this query, rendered per-adapter in the FROM clause.
  getter index_hints : Array(Grant::Query::IndexHint) = Grant::Query::EmptyClauses::INDEX_HINTS

  # Suggest the query planner *consider* the named index(es).
  #
  # Renders `USE INDEX (...)` on MySQL and `INDEXED BY ...` on SQLite. On
  # PostgreSQL (no core planner hints) or any adapter that can't honor it, the
  # hint degrades per `Grant.settings.index_hint_mode` — the query still runs
  # and returns identical results.
  #
  # ```
  # User.where(tenant_id: t).use_index("idx_users_tenant").to_a
  # ```
  def use_index(*names : String) : self
    copy = chain_copy
    copy.own_index_hints << Grant::Query::IndexHint.new(:use, names.to_a)
    copy
  end

  # Force the planner to use the named index (MySQL `FORCE INDEX`). On SQLite
  # `INDEXED BY` already forces a choice, so `force_index` maps to it. PG and
  # unsupported adapters degrade per `index_hint_mode`. Returns `self` so it
  # chains like any other query method.
  #
  # ```
  # User.where(tenant_id: t).force_index("idx_users_tenant").to_a
  # ```
  def force_index(*names : String) : self
    copy = chain_copy
    copy.own_index_hints << Grant::Query::IndexHint.new(:force, names.to_a)
    copy
  end

  # Tell the planner to avoid the named index (MySQL `IGNORE INDEX`). SQLite and
  # PG have no equivalent and degrade per `index_hint_mode`. Returns `self` so it
  # chains like any other query method.
  #
  # ```
  # User.where(status: "active").ignore_index("idx_users_status").to_a
  # ```
  def ignore_index(*names : String) : self
    copy = chain_copy
    copy.own_index_hints << Grant::Query::IndexHint.new(:ignore, names.to_a)
    copy
  end

  # Returns `true` when this query carries one or more index hints (added via
  # `#use_index`, `#force_index`, or `#ignore_index`), `false` otherwise.
  #
  # Useful for introspection in specs or tooling; the query's results are never
  # affected by whether a hint is present.
  #
  # ```
  # User.where(tenant_id: t).index_hints?                    # => false
  # User.where(tenant_id: t).use_index("idx_t").index_hints? # => true
  # ```
  @[TypeOnce]
  def index_hints? : Bool
    !@index_hints.empty?
  end

  # Returns a `dup` of this query with all index hints stripped.
  #
  # Internal to the safe-fallback path (`#with_index_hint_fallback`), which uses
  # it to re-run a hinted query plainly after an adapter rejects an unknown
  # index. The original query is left untouched. `protected` — not part of the
  # public query API.
  #
  # ```
  # # internal use within Grant::Query::Builder:
  # plain = use_index("idx_t").without_index_hints
  # plain.index_hints? # => false
  # ```
  protected def without_index_hints : self
    copy = chain_copy
    copy.clear_index_hints
    copy
  end

  # Runs *block* (a terminal query execution) with index-hint safe fallback,
  # yielding `self` for the first attempt.
  #
  # If the block raises an adapter "no such index" / unknown-key error AND this
  # query carries index hints, the behavior depends on
  # `Grant.settings.index_hint_mode`:
  #
  # - `:warn`   — log a warning and re-run the block with hints stripped.
  # - `:ignore` — silently re-run the block with hints stripped.
  # - `:strict` — re-raise the original error.
  #
  # On a retry the block is yielded a hint-stripped copy of this query (from
  # `#without_index_hints`). Any error that is not an index-missing error, and
  # any error raised when no hints are present, propagates unchanged. Returns the
  # value of the (last) block invocation. `protected` — used internally by
  # streaming and other terminals.
  #
  # ```
  # # internal use within Grant::Query::Builder:
  # with_index_hint_fallback do |q|
  #   q.stream_rows { |record| yield record }
  # end
  # ```
  protected def with_index_hint_fallback(&)
    target = self
    retried = false
    loop do
      return yield target
    rescue ex : ::Exception
      if retried || !retryable_index_hint_error?(target, ex)
        raise ex
      end

      mode = Grant.settings.index_hint_mode
      if mode == :strict
        raise ex
      end
      unless mode == :ignore
        Grant::Logs::Query.warn { "Index hint failed (#{ex.message}); re-running #{Model.name} query without hint" }
      end
      target = target.without_index_hints
      retried = true
    end
  end

  private def retryable_index_hint_error?(relation : Grant::Query::Builder(Model), error : ::Exception) : Bool
    relation.index_hints? && Model.adapter.index_missing_error?(error)
  end
end

module Grant::Query::OptimizerHint
  # Removes comment markers from *hint* until none remain, so text such as
  # `"**//"` cannot re-form a terminator once the inner `*/` is gone.
  def self.sanitize(hint : String) : String
    cleaned = hint
    loop do
      stripped = cleaned.gsub("*/", "").gsub("/*", "")
      break if stripped == cleaned
      cleaned = stripped
    end
    cleaned.strip
  end
end

class Grant::Query::Builder(Model)
  # Optimizer hints placed in a `/*+ ... */` comment right after `SELECT`. Kept
  # as an array that is replaced, never mutated, so copies share it safely.
  @optimizer_hints : Array(String) = Grant::Query::EmptyClauses::OPTIMIZER_HINTS

  # The hints in the order they were added.
  def optimizer_hint_list : Array(String)
    @optimizer_hints
  end

  # Adds optimizer hints, rendered as `SELECT /*+ hint hint */ ...`. MySQL reads
  # them as optimizer hints (`MAX_EXECUTION_TIME(1000)`), PostgreSQL with
  # `pg_hint_plan` reads them as plan hints, and SQLite ignores the comment.
  #
  # Comment markers are stripped from each hint so a hint cannot end the comment
  # early and inject SQL. Blank hints are dropped. `unscope(:optimizer_hints)`
  # removes them. Returns `self`.
  #
  # ```
  # Post.optimizer_hints("MAX_EXECUTION_TIME(1000)").select
  # # => SELECT /*+ MAX_EXECUTION_TIME(1000) */ ... FROM posts
  # ```
  def optimizer_hints!(*hints : String) : self
    add_optimizer_hints(hints.map { |hint| Grant::Query::OptimizerHint.sanitize(hint) }.reject(&.empty?))
  end

  # Appends already sanitized hints (from a merged or scoped relation).
  #
  # :nodoc:
  def add_optimizer_hints(cleaned : Array(String)) : self
    return self if cleaned.empty?

    reset_load_state
    @optimizer_hints = @optimizer_hints | cleaned
    self
  end

  def optimizer_hints(*hints : String) : self
    chain_copy.optimizer_hints!(*hints)
  end
end

# Assembler-side rendering of the FROM clause with any index hint, via virtual
# dispatch on the adapter (no hard-coded adapter constants).
module Grant::Query::Assembler
  abstract class Base(Model)
    # `FROM <table> [<index hint>]`. When the query carries index hints, asks the
    # adapter to render them; an adapter that cannot honor a hint returns nil and
    # the hint degrades per `Grant.settings.index_hint_mode`.
    def from_clause : String
      if source = from_source_sql
        return "FROM #{source}"
      end

      hint = index_hint_sql
      quoted_table = table_name.downcase == "select" ? Model.quote(table_name) : table_name
      hint ? "FROM #{quoted_table} #{hint}" : "FROM #{quoted_table}"
    end

    # Renders the adapter-specific index-hint SQL, or nil if there is no hint /
    # it degrades. In `:strict` mode, an unsupported hint raises
    # `Grant::UnsupportedIndexHintError`.
    @[TypeOnce]
    def index_hint_sql : String?
      hints = @query.index_hints
      return if hints.empty?

      adapter = Model.adapter
      rendered = [] of String

      hints.each do |hint|
        clause = adapter.supports_index_hints? ? adapter.index_hint_clause(hint.kind, hint.names) : nil
        if clause
          rendered << clause
        else
          handle_unsupported_index_hint(hint)
        end
      end

      rendered.empty? ? nil : rendered.join(" ")
    end

    private def handle_unsupported_index_hint(hint : Grant::Query::IndexHint)
      case Grant.settings.index_hint_mode
      when :strict
        raise Grant::UnsupportedIndexHintError.new(
          "Adapter #{Model.adapter.class} cannot honor #{hint.kind.to_s.upcase} INDEX #{hint.names.join(", ")}")
      when :ignore
        # silently drop
      else # :warn
        Grant::Logs::Query.warn do
          "Index hint #{hint.kind.to_s.upcase} (#{hint.names.join(", ")}) not supported by " \
          "#{Model.adapter.class}; running #{Model.name} query without it"
        end
      end
    end
  end
end
