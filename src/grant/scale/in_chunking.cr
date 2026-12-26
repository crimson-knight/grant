require "../strict_annotations"

module Grant::Query::InChunks
  # Runs *work* in one transaction on *adapter*, as `Model.transaction` does.
  # `Transaction.run` yields, so every call site gets its own copy of the
  # transaction machinery; going through a `Proc` here keeps a single copy for
  # all models and the chunked write terminals.
  def self.in_transaction(adapter : Grant::Adapter::Base, work : Proc(Nil)) : Nil
    Grant::Transaction.run(adapter, Grant::Transaction::Options.new) { work.call }
  end
end

# :nodoc:
# Merges sorted records or projections from IN chunks and database shards.
# Positions break complete ties in input order. Text compares byte by byte, so
# merged text follows one table only where the database orders text that way
# too: SQLite's BINARY, PostgreSQL's "C", a `_bin` collation on MySQL.
class Grant::Query::MergedPage
  # Compares non-null values in their native precision for both ORDER and extrema.
  # NaN is equal to itself and above every number, as PostgreSQL sorts it.
  # collar: none, ScatterGatherExecution#execute, #pluck_rows and #extremum call it; sharded_page_parity_spec.cr covers numbers, decimals and NaN.
  def self.compare(left : Grant::Columns::Type, right : Grant::Columns::Type) : Int32
    if left.is_a?(Grant::Decimal128) && right.is_a?(Grant::Decimal128)
      return left <=> right
    end
    if left.is_a?(Number) && right.is_a?(Number)
      return (left <=> right) || nan_rank(left) <=> nan_rank(right)
    end
    if left.is_a?(Time) && right.is_a?(Time)
      return left <=> right
    end
    left.to_s <=> right.to_s
  end

  # collar: none, only .compare calls it; sharded_page_parity_spec.cr covers NaN in both directions.
  private def self.nan_rank(value : Number) : UInt8
    value.is_a?(Float) && value.nan? ? 1_u8 : 0_u8
  end

  alias Value = Grant::Columns::Type
  alias Term = Grant::Query::OrderSupport::Term

  getter list_of_keys = [] of Array(Value)
  getter list_of_columns : Array(String)
  getter prefix : UInt64?

  # Computes the largest useful prefix for each input.
  # collar: none, ScatterGatherExecution#execute and #count exercise this internal type through sharded_page_parity_spec.cr, scatter_page_merge_spec.cr and real_shard_routing_spec.cr.
  def initialize(@order : Array(Term), @postgres : Bool, @offset : UInt64, @limit : UInt64?)
    @list_of_columns = @order.map(&.[:field])
    # Each input is at most Int64::MAX. Their sum fits UInt64, while the
    # SQL LIMIT is bounded by the positive signed range.
    if limit = @limit
      @prefix = Math.min(@offset + limit, Int64::MAX.to_u64)
    end
  end

  # Counts rows in the page without narrowing the requested offset.
  def length(total : UInt64) : UInt64
    return 0_u64 if total <= @offset
    available = total - @offset
    Math.min(@limit || available, available)
  end

  # Retains the original position as the last tie breaker, then slices once.
  def finish(rows : Array(T)) : Array(T) forall T
    return rows if @order.empty? && @offset.zero? && @limit.nil?
    positions = Array(UInt32).new(rows.size, &.to_u32)
    positions.sort! { |left, right| compare(left, right) } unless @order.empty?
    count = length(positions.size.to_u64)
    return [] of T if count.zero?
    positions[@offset.to_i32, count.to_i32].map { |position| rows[position] }
  end

  private def compare(left : UInt32, right : UInt32) : Int32
    @order.each_with_index do |term, index|
      comparison = compare_key(@list_of_keys[left][index], @list_of_keys[right][index], term[:direction])
      return comparison unless comparison.zero?
    end
    left <=> right
  end

  # collar: none, ScatterGatherExecution#execute and #pluck_rows cover key placement in sharded_page_parity_spec.cr across all adapters.
  private def compare_key(left : Value, right : Value, direction : Grant::Query::Builder::Sort) : Int32
    if left.nil? || right.nil?
      return 0 if left.nil? && right.nil?
      placement = direction.nulls_placement
      first = placement ? placement == :first : @postgres == direction.sorts_descending?
      return left.nil? == first ? -1 : 1
    end
    comparison = Grant::Query::MergedPage.compare(left, right)
    direction.sorts_descending? ? -comparison : comparison
  end
end

class Grant::Query::Builder(Model)
  # Per-query override of `Grant.settings.in_clause_limit`. When set, a
  # `where(col: array)` whose array exceeds this size is split into chunks of
  # this many values instead of the global default.
  @in_chunk_size : UInt32? = nil

  # The list that PostgreSQL gets as one array, set by `one_array_query` on the
  # copy it returns and nowhere else. The predicate stays an ordinary `:in`, so
  # every reader of `where_fields` sees the condition the caller wrote. A query
  # that repeats the condition has no such mark, so it gets the statement that
  # `one_array_statement` writes.
  #
  # :nodoc:
  protected property one_array : Grant::Query::OneArray? = nil

  # Overrides the IN-list chunk size for this query, returning `self` to chain.
  #
  # When a `where(col: array)` carries more values than *size*, an independent
  # read runs one statement for each partition of at most *size* values. A
  # database-wide operation such as DISTINCT, GROUP BY or collated ordering
  # needs the whole list in one statement, in one of two forms:
  #
  # - On PostgreSQL a list of integers, texts, UUIDs or decimals, for a column
  #   that holds one such value, is one array (`= ANY($1)`): one bind for any
  #   number of values.
  # - Every other list keeps one bind for each value, in partitions joined with
  #   OR.
  #
  # Grant raises `ArgumentError` if the binds of that statement exceed the
  # adapter limit. Without this call the global `Grant.settings.in_clause_limit`
  # is used. Raises `ArgumentError` if *size* falls outside 1 through
  # Int32::MAX, the Array size bound.
  #
  # ```
  # # split a 10_000-element IN list into queries of 500 values each
  # User.where(id: huge_array).in_chunks(of: 500).to_a
  # ```
  def in_chunks(of size : UInt32) : self
    raise ArgumentError.new("in_chunks size must be positive") if size.zero?
    raise ArgumentError.new("in_chunks size exceeds 2147483647") if size > Int32::MAX
    copy = chain_copy
    copy.set_in_chunk_size(size)
    copy
  end

  # Accepts existing signed caller input after checking its lower bound.
  def in_chunks(of size : Int32) : self
    raise ArgumentError.new("in_chunks size must be positive") if size <= 0
    in_chunks(of: size.to_u32)
  end

  # :nodoc:
  protected def set_in_chunk_size(size : UInt32) : Nil
    reset_load_state
    @in_chunk_size = size
  end

  # The effective IN-chunk size (per-query override or global setting).
  @[TypeOnce]
  protected def effective_in_chunk_size : UInt32
    if override = @in_chunk_size
      return override
    end
    Grant.settings.positive_in_clause_limit.to_u32
  end

  # Copies large-table toolkit state (currently the per-query IN-chunk override)
  # from *other* into self. Called by `Builder#dup` so a duped query keeps its
  # `.in_chunks(of:)` setting.
  protected def copy_scale_state_from(other : self) : Nil
    @in_chunk_size = other.in_chunk_size_value
  end

  # Internal accessor for the per-query chunk override (used by `copy_scale_state_from`).
  protected def in_chunk_size_value : UInt32?
    @in_chunk_size
  end

  private alias InField = NamedTuple(join: Symbol, field: String, operator: Symbol, value: Grant::Columns::Type)

  # Only a positive IN partitions rows. Splitting NOT IN would require intersection.
  @[TypeOnce]
  protected def oversized_in_index : UInt32?
    @where_fields.each_with_index do |field, index|
      next unless field.is_a?(InField) && field[:operator] == :in
      values = field[:value]
      return index.to_u32 if values.is_a?(Grant::Columns::SupportedArrayTypes) && values.size > effective_in_chunk_size
    end
    nil
  end

  # Returns `true` when this query will be executed as chunked IN queries —
  # i.e. some `where(col: array)` carries more values than the effective chunk
  # limit (`#in_chunks` override or `Grant.settings.in_clause_limit`). Public for
  # introspection and testing; terminals consult it to decide whether to dispatch
  # to the chunked path.
  #
  # ```
  # User.where(id: [1, 2, 3]).should_chunk_in?                   # => false
  # User.where(id: huge_array).in_chunks(of: 2).should_chunk_in? # => true
  # ```
  @[TypeOnce]
  def should_chunk_in? : Bool
    !oversized_in_index.nil?
  end

  # A copied predicate list owns its slice, even after the next yield. Remove
  # duplicate input values before partitioning so equal projected rows from
  # different source records keep their multiplicity. *reserved_binds* counts
  # binds the caller's statement adds to the combined one (an UPDATE's SET
  # values).
  protected def each_in_chunk(reserved_binds : UInt32 = 0_u32, & : Grant::Query::Builder(Model) ->) : Nil
    if database_predicates?
      yield database_chunk_query(reserved_binds)
    else
      each_partition { |chunk| yield chunk }
    end
  end

  private def each_partition(& : Grant::Query::Builder(Model) ->) : Nil
    index = oversized_in_index
    return unless index
    field = @where_fields[index]
    return unless field.is_a?(InField)
    values = field[:value]
    return unless values.is_a?(Grant::Columns::SupportedArrayTypes)
    size = effective_in_chunk_size
    Grant::Logs::Query.debug do
      "IN-list chunking engaged for #{Model.name}.#{field[:field]}: #{values.size} values in chunks of #{size}"
    end
    values.uniq.each_slice(size.to_i32) do |slice|
      chunk = chain_copy
      replacement : Grant::Columns::Type = slice
      chunk.own_where_fields[index] = {join: field[:join], field: field[:field], operator: :in, value: replacement}
      yield chunk
    end
  end

  private def chunk_order : Array(Grant::Query::OrderSupport::Term)
    fields = @order_fields
    if fields.empty? && Grant.settings.implicit_order && assembler.order
      fields = [{field: Model.primary_name, direction: Sort::Descending}]
    end
    fields
  end

  private def chunk_page : Grant::Query::MergedPage
    order = chunk_order
    if order.any?(&.[:direction].raw?)
      raise ArgumentError.new("Raw ORDER BY expressions cannot be merged across chunked IN queries")
    end
    Grant::Query::MergedPage.new(order, Model.adapter.postgres?, @offset || 0_u64, @limit)
  end

  # The database owns collation, duplicate elimination and grouping. Keep
  # those operations above all the IN partitions in a single statement.
  private def database_chunk_read? : Bool
    return true if distinct? || !group_fields.empty? || !having_clauses.empty?
    return true if database_predicates?
    if fields = select_columns
      return true if fields.any? { |field| !Grant::Query::SqlExpression.identifier?(field) }
    end
    chunk_order.any? { |term| !term[:direction].raw? && numeric_kind(term[:field]) == :unknown }
  end

  # Only the split predicate can create overlap between conjunctive slices.
  # The database can equate different timestamps, text or converted values.
  private def database_predicates? : Bool
    return true if @where_fields.any? { |field| field[:join] == :or }
    index = oversized_in_index
    return false unless index
    field = @where_fields[index]
    return false unless field.is_a?(InField)
    values = field[:value]
    !values.is_a?(Array(Int16) | Array(Int32) | Array(Int64)) || numeric_kind(field[:field]) != :integer
  end

  # The whole list in one statement. *reserved_binds* are binds the caller's
  # statement adds; they count toward the adapter limit.
  protected def database_chunk_query(reserved_binds : UInt32 = 0_u32) : Grant::Query::Builder(Model)
    index = oversized_in_index
    raise ArgumentError.new("Expected an oversized IN predicate") unless index
    maximum = Model.adapter.bulk_bind_limit.to_u32
    copy = one_array_query(index) || combined_partitions_query(index, maximum)
    check = copy.assembler
    check.select
    check_chunk_binds(check.numbered_parameters.size.to_u32 + reserved_binds, maximum)
    copy
  end

  # On PostgreSQL the list travels as one array, `= ANY($1)`: one bind at any
  # length, with the rows of `IN (...)`. Returns nil when the database, the
  # column or the type of the values needs one bind for each value.
  private def one_array_query(index : UInt32) : Grant::Query::Builder(Model)?
    # The adapter decides, as for the ceiling: the query of a sharded model has
    # its `db_type` before the shard is known.
    return unless Model.adapter.postgres?
    field = @where_fields[index]
    return unless field.is_a?(InField)
    values = field[:value]
    return unless values.is_a?(Grant::Query::OneArray) && comparable_with_one_array?(field[:field])
    Grant::Logs::Query.debug do
      "IN list taken as one array for #{Model.name}.#{field[:field]}: #{values.size} values in one bind"
    end
    list = values.uniq
    value : Grant::Columns::Type = list
    copy = chain_copy
    copy.own_where_fields[index] = {join: field[:join], field: field[:field], operator: :in, value: value}
    copy.one_array = list
    copy
  end

  # Whether *field* names a column that PostgreSQL can compare with one array.
  # An encrypted attribute is stored as text. The model of a joined table answers
  # for its columns; a joined table without a model answers false.
  @[TypeOnce]
  private def comparable_with_one_array?(field : String) : Bool
    qualifier, _, column = field.rpartition('.')
    if qualifier.empty? || qualifier == Model.table_name
      Model.__comparable_with_one_array?(column) || !Grant::Encryption::EncryptedAttributeRegistry.lookup(Model.name, column).nil?
    else
      model = Grant::Query::JoinedColumns.model_for(Model.name, qualifier)
      !model.nil? && model.__comparable_with_one_array?(column)
    end
  end

  # The condition *field* as the statement it becomes, `"items"."id" = ANY(?)`
  # with the list as its one value, when it holds the list this query sends as
  # one array; nil for every other condition.
  # collar: none, #where_fields_for_table alone calls it; in_one_array_spec.cr covers it through eager_load
  private def one_array_statement(field : WhereField) : NamedTuple(join: Symbol, stmt: String, values: Array(Grant::Columns::Type))?
    list = one_array
    return unless list && field.is_a?(InField)
    values = field[:value]
    return unless values.is_a?(Array) && list.same?(values)
    parameters = [] of Grant::Columns::Type
    renderer = statement_renderer(parameters)
    renderer.one_array = list
    {join: field[:join], stmt: renderer.render_where_fields([field] of WhereField), values: parameters}
  end

  # Renders conditions into a statement of its own: each value goes to
  # *parameters* and leaves a `?`, so that the outer assembler assigns the final
  # placeholder numbers once. It uses ordinary WHERE qualification, since the
  # source may be a CTE or alias.
  private def statement_renderer(parameters : Array(Grant::Columns::Type)) : Grant::Query::Assembler::PredicateRenderer
    quote = Grant::Query::Assembler::PredicateRenderer::QuoteIdentifier.new { |column| Model.quote(column) }
    bind = Grant::Query::Assembler::PredicateRenderer::BindParameter.new do |value|
      parameters << value
      "?"
    end
    record = Grant::Query::Assembler::PredicateRenderer::RecordField.new { |_| nil }
    Grant::Query::Assembler::PredicateRenderer.new(Model.name, Model.table_name, Model.fields, quote, bind, record, @join_clauses)
  end

  # Each predicate is rendered through the ordinary adapter so qualification,
  # encryption and placeholder numbering follow the single-query path.
  private def combined_partitions_query(index : UInt32, maximum : UInt32) : Grant::Query::Builder(Model)
    parameters = [] of Grant::Columns::Type
    renderer = statement_renderer(parameters)
    parts = [] of String
    each_partition do |chunk|
      parts << renderer.render_where_fields([chunk.where_fields[index]] of WhereField)
      check_chunk_binds(parameters.size.to_u32, maximum)
    end
    # A flat chain of 1,000 ORs reaches SQLite's expression depth limit.
    # Pair adjacent predicates so the depth grows logarithmically.
    while parts.size > 1
      level = [] of String
      parts.each_slice(2) { |pair| level << "(#{pair.join(" OR ")})" }
      parts = level
    end
    copy = chain_copy
    copy.own_where_fields[index] = {join: @where_fields[index][:join], stmt: parts.first, values: parameters}
    copy
  end

  private def check_chunk_binds(count : UInt32, maximum : UInt32) : Nil
    if count > maximum
      raise ArgumentError.new("This chunked IN statement needs one database statement and exceeds the adapter limit of #{maximum} binds")
    end
  end

  # Apply the offset once. A sorted partition can contribute
  # any of the first offset + limit rows. An unordered read can stop early.
  private def each_read_chunk(page : Grant::Query::MergedPage, & : Grant::Query::Builder(Model) -> UInt32) : Nil
    return if @limit == 0
    prefix = page.prefix
    each_in_chunk do |chunk|
      chunk.offset!(nil)
      chunk.limit!(prefix.try(&.to_i64))
      collected = yield chunk
      break if prefix && page.list_of_columns.empty? && collected >= prefix
    end
  end

  protected def chunked_select : Array(Model)
    return database_chunk_query.select_single if database_chunk_read?
    page = chunk_page
    rows = [] of Model
    each_read_chunk(page) do |chunk|
      rows.concat(read_chunk_records(chunk, page))
      rows.size.to_u32
    end
    page.finish(rows)
  end

  # Keep hidden sort keys outside the column plan. A projected record keeps
  # the same attributes, callbacks and computed fields as an ordinary SELECT.
  private def read_chunk_records(chunk : Grant::Query::Builder(Model), page : Grant::Query::MergedPage) : Array(Model)
    fields = page.list_of_columns
    return chunk.select_single if fields.empty?
    # Capture order values before after_find can mutate the public record.
    chunk.select_columns = (select_columns || Model.fields) + fields
    restrictions = chunk.association_restrictions
    records = chunk.assembler.select.run_with_order_keys(fields.size.to_u32, page.list_of_keys)
    finish_selection(records, restrictions)
  end

  protected def chunked_count : Int64
    return database_chunk_query.count_single if database_chunk_read?
    return 0_i64 if @limit == 0
    page = Grant::Query::MergedPage.new([] of Grant::Query::OrderSupport::Term, db_type.pg?, @offset || 0_u64, @limit)
    total = 0_u64
    each_in_chunk do |chunk|
      total += chunk.limit!(nil).offset!(nil).count_single.to_u64
      break if (prefix = page.prefix) && total >= prefix
    end
    page.length(total).to_i64
  end

  protected def chunked_ids : Array(Grant::Columns::Type)
    chunked_pluck([Model.primary_name]).map(&.first)
  end

  protected def chunked_pluck(field_names : Array(String)) : Array(Array(Grant::Columns::Type))
    if database_chunk_read? || field_names.any? { |field| !Grant::Query::SqlExpression.identifier?(field) }
      return database_chunk_query.pluck_single(field_names)
    end
    page = chunk_page
    projection = field_names + page.list_of_columns
    rows = [] of Array(Grant::Columns::Type)
    each_read_chunk(page) do |chunk|
      chunk.pluck_single(projection).each do |row|
        page.list_of_keys << row.pop(page.list_of_columns.size) unless page.list_of_columns.empty?
        rows << row
      end
      rows.size.to_u32
    end
    page.finish(rows)
  end

  private def compare_values(left : Grant::Columns::Type, right : Grant::Columns::Type) : Int32
    Grant::Query::MergedPage.compare(left, right)
  end

  # ---- Chunked write terminals -----------------------------------------------

  # Chunked UPDATE: runs one UPDATE per chunk inside a single transaction and
  # returns the summed rows_affected. A combined statement counts its SET
  # values toward the adapter's bind limit.
  protected def chunked_update_all(assignments : Array(Tuple(String, Grant::Columns::Type))) : Int64
    total = 0_i64
    Grant::Query::InChunks.in_transaction(Model.transaction_adapter, -> {
      each_in_chunk(assignments.size.to_u32) do |chunk_query|
        chunk_query.limit!(nil)
        chunk_query.offset!(nil)
        total += chunk_query.update_all_single(assignments)
      end
    })
    total
  end

  # Chunked DELETE: runs one DELETE per partition inside a single transaction
  # and returns the summed rows_affected. Unlike a read, a DELETE never needs
  # the combined statement: the rows the partitions match together are the
  # rows the whole list matches, whatever the key type, collation or OR
  # branches, and a row two partitions match is deleted, and counted, by the
  # first one only. So it has no bind ceiling.
  protected def chunked_delete_all : Int64
    total = 0_i64
    Grant::Query::InChunks.in_transaction(Model.transaction_adapter, -> {
      each_partition do |chunk_query|
        chunk_query.limit!(nil)
        chunk_query.offset!(nil)
        total += chunk_query.delete_all_single
      end
    })
    total
  end
end
