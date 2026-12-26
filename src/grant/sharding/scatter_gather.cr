require "./query_router"

module Grant::Sharding
  # Raised when an aggregate cannot be merged from per-shard results: a
  # DISTINCT aggregate, or one over a relation with LIMIT or OFFSET, across
  # more than one shard. The answer would be wrong, so Grant refuses it.
  class ScatterAggregateError < Grant::ErrorBase
  end

  # Orders two non-nil column values: numbers by value, times and strings
  # naturally, anything else by its text.
  def self.compare_column_values(left : Grant::Columns::Type, right : Grant::Columns::Type) : Int32
    Grant::Query::MergedPage.compare(left, right)
  end

  # Runs a query on several shards and merges what comes back.
  #
  # * Rows: each shard gets `LIMIT (limit + offset)` and no OFFSET. The rows
  #   are merge-sorted by the relation's ORDER BY, then the offset is dropped
  #   and the limit taken, so a global page is right. Deep pages cost
  #   `limit + offset` rows per shard: prefer keyset pagination
  #   (`find_each_shard`, or `where("id > ?", last_id).order(id: :asc).limit(n)`).
  # * Aggregates: sum adds the per-shard sums, min and max take the extremum of
  #   the per-shard extrema, count adds counts, and average divides the total
  #   of the per-shard sums by the total of the per-shard counts. It never
  #   averages the averages.
  #
  # With one shard the work runs inline; with several, one fiber per shard.
  class ScatterGatherExecution(Model) < QueryExecution(Model)
    alias SumValue = Grant::Query::Builder::SumValue
    alias SumResult = Grant::Query::Builder::SumResult
    alias AverageResult = Grant::Query::Builder::AverageResult
    alias ExtremumResult = Grant::Query::Builder::ExtremumResult
    alias CountResult = Grant::Query::Builder::CountResult

    @query : Grant::Query::Builder(Model)
    @shards : Array(Symbol)

    def initialize(@model : Model.class, query : Grant::Query::Builder(Model), shards : Array(Symbol))
      @query = query
      @shards = shards.uniq
    end

    def execute : Array(Model)
      return [] of Model if @query.limit == 0
      return gather { |_| local(@query).select_without_routing }.first if @shards.size == 1

      guard_order_mergeable!
      guard_distinct_order!
      page = merged_page
      guard_distinct_page!(page)
      fetch = shard_fetch_query(page)
      # Each fiber owns its keys. Publish them in shard order together with
      # their records, so scheduling cannot change the winner of a tie.
      batches = gather do |_|
        keys = [] of Array(Grant::Columns::Type)
        records = local(fetch).select_without_routing(page.list_of_columns, keys)
        {records, keys}
      end
      rows = [] of Model
      batches.each do |records, keys|
        rows.concat(records)
        page.list_of_keys.concat(keys)
      end
      page.finish(rows)
    end

    # COUNT(*) over the targeted shards. A LIMIT or OFFSET applies to the
    # merged rows: each shard counts at most `limit + offset` rows with no
    # OFFSET, and the offset and limit are applied to the total.
    def count : CountResult
      if paged_across_shards?
        guard_page_mergeable!("count")
        return 0_i64 if @query.limit == 0
        return page_count(merged_page)
      end

      results = gather { |_| local(@query).count_without_routing }
      merge_count_results(results)
    end

    # COUNT(column), or COUNT(DISTINCT column) when *distinct*.
    def count(column : Symbol | String, distinct : Bool) : CountResult
      guard_mergeable!("count", distinct)
      results = gather { |_| local(@query).count(column, distinct) }
      merge_count_results(results)
    end

    def exists? : Bool
      # An OFFSET skips rows of the merged result, so no single shard can
      # answer alone: count the first row past the offset instead.
      return false if @query.limit == 0
      if (@query.offset || 0_i64) > 0
        if @shards.size == 1
          result = gather { |_| local(@query).count_without_routing }.first
          return result.is_a?(Int64) ? result > 0 : !result.empty?
        end
        guard_page_mergeable!("exists?")
        return page_count(merged_page(1_u64)) > 0
      end

      # A shard that answers yes ends the search.
      @shards.each do |shard|
        found = Grant::ShardManager.route_to(shard) do
          local(@query).exists_without_routing
        end
        return true if found
      end
      false
    end

    # The values of *column* over the targeted shards. With an ORDER BY,
    # LIMIT or OFFSET, each shard returns *column* plus the ORDER BY columns
    # for `limit + offset` rows; the rows are merge-sorted, the page is cut
    # once, and NULL values are dropped afterward, as a single database does.
    def pluck(column : String | Symbol) : Array(Grant::Columns::Type)
      if merges_plucked_rows?
        values = [] of Grant::Columns::Type
        pluck_rows([column.to_s]).each do |row|
          value = row[0]
          values << value unless value.nil?
        end
        return values
      end

      results = gather { |_| local(@query).pluck_without_routing(column) }
      values = [] of Grant::Columns::Type
      results.each { |shard_values| values.concat(shard_values) }
      @query.distinct? ? values.uniq : values
    end

    # Rows of *field_names* over the targeted shards, ordered and paged like
    # `pluck(column)`.
    def pluck_rows(field_names : Array(String)) : Array(Array(Grant::Columns::Type))
      unless merges_plucked_rows?
        rows = [] of Array(Grant::Columns::Type)
        gather { |_| local(@query).pluck_rows_without_routing(field_names) }.each { |shard_rows| rows.concat(shard_rows) }
        return @query.distinct? ? rows.uniq : rows
      end

      guard_page_mergeable!("pluck")
      return [] of Array(Grant::Columns::Type) if @query.limit == 0
      paged_pluck_rows(field_names)
    end

    def sum(column : Symbol | String) : SumResult
      guard_mergeable!("sum", @query.distinct?)
      results = gather { |_| local(@query).sum(column) }
      merge_sums(results)
    end

    # The sum as exactly *type*; see `Builder#sum(column, as:)`.
    def sum(column : Symbol | String, as type : T.class) : T forall T
      guard_mergeable!("sum", @query.distinct?)
      results = gather { |_| local(@query).sum(column, as: type) }
      results.reduce { |total, value| total + value }
    end

    # The average from the per-shard sums and counts, `nil` when no rows match.
    def average(column : Symbol | String) : AverageResult
      guard_mergeable!("average", @query.distinct?)
      sums = gather { |_| local(@query).sum(column) }
      counts = gather { |_| local(@query).count(column) }
      merge_averages(merge_sums(sums), merge_count_results(counts))
    end

    # MIN or MAX of *column*: the best value any shard reports.
    def extremum(function : String, column : Symbol | String) : ExtremumResult
      results = gather do |_|
        function == "MIN" ? local(@query).min(column) : local(@query).max(column)
      end
      merge_extrema(results, function == "MIN")
    end

    # A copy of the relation that runs on the current shard without routing.
    private def local(query : Grant::Query::Builder(Model)) : Grant::Sharding::ShardedQueryBuilder(Model)
      query.as(Grant::Sharding::ShardedQueryBuilder(Model)).local_execution
    end

    private def merged_page(limit : UInt64? = @query.limit.try(&.to_u64)) : Grant::Query::MergedPage
      Grant::Query::MergedPage.new(@query.order_fields, Model.quoting_adapter.postgres?, (@query.offset || 0_i64).to_u64, limit)
    end

    # An offset applies once, after merging. Each shard contributes at most
    # the bounded prefix, even when the requested end exceeds Int64::MAX.
    private def shard_fetch_query(page : Grant::Query::MergedPage) : Grant::Query::Builder(Model)
      return @query unless @query.offset

      @query.dup.offset!(nil).limit!(page.prefix)
    end

    private def guard_mergeable!(operation : String, distinct : Bool) : Nil
      return if @shards.size < 2

      if distinct
        raise ScatterAggregateError.new("#{Model.name}: DISTINCT #{operation} across #{@shards.size} shards cannot be merged; the same value can live on several shards")
      end
      if @query.limit || @query.offset
        raise ScatterAggregateError.new("#{Model.name}: #{operation} over a relation with LIMIT or OFFSET across #{@shards.size} shards cannot be merged")
      end
    end

    # Whether the relation pages its rows (LIMIT or OFFSET) across more than
    # one shard, so the page has to be cut over the merged rows.
    private def paged_across_shards? : Bool
      @shards.size > 1 && !!(@query.limit || @query.offset)
    end

    # A page of grouped or DISTINCT rows cannot be rebuilt from per-shard
    # pages: a group or a value can span shards.
    private def guard_page_mergeable!(operation : String) : Nil
      return if @query.group_fields.empty? && !@query.distinct?

      raise ScatterAggregateError.new("#{Model.name}: #{operation} over a grouped or DISTINCT relation with LIMIT, OFFSET or ORDER BY across #{@shards.size} shards cannot be merged")
    end

    # An ORDER BY expression has no direction or NULL placement that the merge
    # could follow, so its rows cannot be put in order outside the database.
    private def guard_order_mergeable! : Nil
      term = @query.order_fields.find(&.[:direction].raw?)
      return unless term

      raise ScatterAggregateError.new("#{Model.name}: ORDER BY #{term[:field]} across #{@shards.size} shards cannot be merged; order by columns, or read one shard with on_shard")
    end

    # The merge reads each ORDER BY column beside the projection. In a DISTINCT
    # read a column outside the projection would make equal rows differ.
    private def guard_distinct_order! : Nil
      return unless @query.distinct?

      projected = (@query.select_columns || Model.fields).map { |name| own_column(name) }
      return if projected.includes?("*")
      term = @query.order_fields.find { |order| !projected.includes?(own_column(order[:field])) }
      return unless term

      raise ScatterAggregateError.new("#{Model.name}: DISTINCT rows ordered by #{term[:field]} across #{@shards.size} shards cannot be merged; select that column too")
    end

    # Each shard removes its own equal rows, so a row that two shards hold
    # would take two places in the page. Rows that carry the shard key differ
    # between shards, and a page of the first row alone cannot repeat one.
    private def guard_distinct_page!(page : Grant::Query::MergedPage) : Nil
      return unless @query.distinct? && paged_across_shards?
      return if page.prefix == 1 && (@query.offset || 0_i64) == 0_i64

      projected = (@query.select_columns || Model.fields).map { |name| own_column(name) }
      return if projected.includes?("*")
      config = Grant::ShardManager.shard_config(Model.name)
      return unless config
      missing = config.key_columns.map(&.to_s) - projected
      return if missing.empty?

      raise ScatterAggregateError.new("#{Model.name}: DISTINCT rows with LIMIT or OFFSET across #{@shards.size} shards cannot be merged; select the shard key (#{missing.join(", ")}) too, or read one shard with on_shard")
    end

    # *name* without the model's own table in front.
    private def own_column(name : String) : String
      name.lchop("#{Model.table_name}.")
    end

    # Counts the page without narrowing a SQL offset to an array index.
    private def page_count(page : Grant::Query::MergedPage) : Int64
      fetch = shard_fetch_query(page)
      total = 0_u64
      gather { |_| local(fetch).count_without_routing }.each do |result|
        next unless result.is_a?(Int64)
        # A capped per-shard prefix can still be smaller than the global
        # page end. Keep counting through offset + limit across shards.
        total += Math.min(UInt64::MAX - total, result.to_u64)
      end
      page.length(total).to_i64
    end

    # Whether plucked rows need a merge-sort and a global page cut.
    private def merges_plucked_rows? : Bool
      @shards.size > 1 && (paged_across_shards? || !@query.order_fields.empty?)
    end

    # Each shard plucks *plucked* plus the ORDER BY columns for
    # `limit + offset` rows; the rows are merge-sorted, the page is cut once,
    # and the ORDER BY columns are dropped again.
    private def paged_pluck_rows(plucked : Array(String)) : Array(Array(Grant::Columns::Type))
      guard_order_mergeable!
      page = merged_page
      fetch = shard_fetch_query(page)
      batches = gather do |_|
        keys = [] of Array(Grant::Columns::Type)
        rows = local(fetch).pluck_rows_without_routing(plucked, page.list_of_columns, keys)
        {rows, keys}
      end
      merged = [] of Array(Grant::Columns::Type)
      batches.each do |rows, keys|
        merged.concat(rows)
        page.list_of_keys.concat(keys)
      end
      page.finish(merged)
    end

    # Runs *block* on every shard and returns the results in shard order. The
    # calling fiber's role and write prevention carry into the shard fibers.
    private def gather(&block : Symbol -> T) : Array(T) forall T
      if @shards.size == 1
        shard = @shards.first
        return [Grant::ShardManager.route_to(shard) { block.call(shard) }]
      end

      role = @model.current_role
      prevent_writes = @model.preventing_writes?
      model = @model
      results = Grant::Async::ShardedExecutor.execute_and_wait(@shards) do |shard|
        Grant::Async::AsyncResult.new do
          Grant::ShardManager.route_to(shard) do
            if role != :primary || prevent_writes
              model.connected_to(role: role, prevent_writes: prevent_writes) { block.call(shard) }
            else
              block.call(shard)
            end
          end
        end
      end
      results.values
    end

    private def merge_count_results(results : Array(CountResult)) : CountResult
      case @query.group_fields.size
      when 0
        total = 0_i64
        results.each { |result| total += result if result.is_a?(Int64) }
        total
      when 1
        counts = {} of Grant::Columns::Type => Int64
        results.each do |result|
          next unless result.is_a?(Hash(Grant::Columns::Type, Int64))
          result.each { |key, count| counts[key] = counts.fetch(key, 0_i64) + count }
        end
        counts
      else
        counts = {} of Array(Grant::Columns::Type) => Int64
        results.each do |result|
          next unless result.is_a?(Hash(Array(Grant::Columns::Type), Int64))
          result.each { |key, count| counts[key] = counts.fetch(key, 0_i64) + count }
        end
        counts
      end
    end

    private def merge_sums(results : Array(SumResult)) : SumResult
      case @query.group_fields.size
      when 0
        total : SumValue = 0_i64
        results.each { |result| total = add_sums(total, result) if result.is_a?(SumValue) }
        total
      when 1
        sums = {} of Grant::Columns::Type => SumValue
        results.each do |result|
          next unless result.is_a?(Hash(Grant::Columns::Type, SumValue))
          result.each { |key, value| sums[key] = (existing = sums[key]?) ? add_sums(existing, value) : value }
        end
        sums
      else
        sums = {} of Array(Grant::Columns::Type) => SumValue
        results.each do |result|
          next unless result.is_a?(Hash(Array(Grant::Columns::Type), SumValue))
          result.each { |key, value| sums[key] = (existing = sums[key]?) ? add_sums(existing, value) : value }
        end
        sums
      end
    end

    private def add_sums(a : SumValue, b : SumValue) : SumValue
      if a.is_a?(Int64) && b.is_a?(Int64)
        a + b
      elsif a.is_a?(Float64) || b.is_a?(Float64)
        a.to_f64 + b.to_f64
      else
        {% if Grant::BIG_DECIMAL_SUPPORT %}
          BigDecimal.new(a.to_s) + BigDecimal.new(b.to_s)
        {% else %}
          a.to_f64 + b.to_f64
        {% end %}
      end
    end

    private def merge_averages(sums : SumResult, counts : CountResult) : AverageResult
      if sums.is_a?(SumValue) && counts.is_a?(Int64)
        return average_of(sums, counts)
      end

      if sums.is_a?(Hash(Grant::Columns::Type, SumValue)) && counts.is_a?(Hash(Grant::Columns::Type, Int64))
        averages = {} of Grant::Columns::Type => Float64?
        sums.each { |key, total| averages[key] = average_of(total, counts.fetch(key, 0_i64)) }
        return averages
      end

      averages = {} of Array(Grant::Columns::Type) => Float64?
      if sums.is_a?(Hash(Array(Grant::Columns::Type), SumValue)) && counts.is_a?(Hash(Array(Grant::Columns::Type), Int64))
        sums.each { |key, total| averages[key] = average_of(total, counts.fetch(key, 0_i64)) }
      end
      averages
    end

    private def average_of(total : SumValue, count : Int64) : Float64?
      return if count == 0
      total.to_f64 / count
    end

    private def merge_extrema(results : Array(ExtremumResult), minimum : Bool) : ExtremumResult
      case @query.group_fields.size
      when 0
        best : Grant::Columns::Type = nil
        results.each do |result|
          next if result.is_a?(Hash)
          best = better_extremum(best, result, minimum)
        end
        best
      when 1
        extrema = {} of Grant::Columns::Type => Grant::Columns::Type
        results.each do |result|
          next unless result.is_a?(Hash(Grant::Columns::Type, Grant::Columns::Type))
          result.each { |key, value| extrema[key] = better_extremum(extrema[key]?, value, minimum) }
        end
        extrema
      else
        extrema = {} of Array(Grant::Columns::Type) => Grant::Columns::Type
        results.each do |result|
          next unless result.is_a?(Hash(Array(Grant::Columns::Type), Grant::Columns::Type))
          result.each { |key, value| extrema[key] = better_extremum(extrema[key]?, value, minimum) }
        end
        extrema
      end
    end

    private def better_extremum(current : Grant::Columns::Type, candidate : Grant::Columns::Type, minimum : Bool) : Grant::Columns::Type
      return current if candidate.nil?
      return candidate if current.nil?

      ordering = Grant::Sharding.compare_column_values(candidate, current)
      (minimum ? ordering < 0 : ordering > 0) ? candidate : current
    end
  end
end
