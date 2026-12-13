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

# Sorts positions instead of model instances so the comparator is shared by
# record reads, scalar projections and typed tuples.
private class ChunkPage
  # Compares non-null values in their native precision for both ORDER and extrema.
  def self.compare(left : Grant::Columns::Type, right : Grant::Columns::Type) : Int32
    if left.is_a?(Grant::Decimal128) && right.is_a?(Grant::Decimal128)
      return left <=> right
    end
    if left.is_a?(Number) && right.is_a?(Number)
      return (left <=> right) || 0
    end
    if left.is_a?(Time) && right.is_a?(Time)
      return left <=> right
    end
    left.to_s <=> right.to_s
  end

  alias Value = Grant::Columns::Type
  alias Term = Grant::Query::OrderSupport::Term

  getter list_of_keys = [] of Array(Value)
  getter list_of_columns : Array(String)
  getter prefix : UInt64?
  getter? overlapping : Bool

  # Checks mergeability before executing the first statement.
  def initialize(@order : Array(Term), @postgres : Bool, @offset : UInt64, @limit : UInt64?, identity : String? = nil)
    if @order.any?(&.[:direction].raw?)
      raise ArgumentError.new("Raw ORDER BY expressions cannot be merged across chunked IN queries")
    end
    @list_of_columns = @order.map(&.[:field])
    # A separate OR arm can contribute the same source row to every slice.
    # Track its identity even when the public projection excludes that key.
    @overlapping = !identity.nil?
    @list_of_columns << identity if identity
    # Each input is at most Int64::MAX. Their sum fits UInt64, while the
    # database LIMIT and the legacy builder writer require a signed value.
    if limit = @limit
      @prefix = Math.min(@offset + limit, Int64::MAX.to_u64)
    end
  end

  # An ORDER term can name a computed column. A SELECT list cannot refer
  # to another alias in the same list, so reuse the trusted expression.
  def projection(fields : Array(String)) : Array(String)
    aliases = {} of String => String
    fields.each do |field|
      before_alias, _, column = field.strip.rpartition(' ')
      expression, _, keyword = before_alias.rstrip.rpartition(' ')
      aliases[column] = expression.rstrip if keyword.downcase == "as"
    end
    fields + list_of_columns.map { |column| aliases.fetch(column, column) }
  end

  # Counts rows in the page without narrowing the requested offset.
  def length(total : UInt64) : UInt64
    return 0_u64 if total <= @offset
    available = total - @offset
    Math.min(@limit || available, available)
  end

  # Preserves tie order, removes duplicate projections for DISTINCT, and slices once.
  def finish(rows : Array(T), distinct : Bool, & : T -> U) : Array(T) forall T, U
    return rows if !distinct && !overlapping? && @order.empty? && @offset.zero? && @limit.nil?
    positions = Array(UInt32).new(rows.size, &.to_u32)
    positions.sort! { |left, right| compare(left, right) } unless @order.empty?
    if distinct
      positions.uniq! { |position| yield rows[position] }
    elsif overlapping?
      positions.uniq! { |position| {@list_of_keys[position].last, yield rows[position]} }
    end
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

  private def compare_key(left : Value, right : Value, direction : Grant::Query::Builder::Sort) : Int32
    if left.nil? || right.nil?
      return 0 if left.nil? && right.nil?
      placement = direction.nulls_placement
      first = placement ? placement == :first : @postgres == direction.sorts_descending?
      return left.nil? == first ? -1 : 1
    end
    comparison = ChunkPage.compare(left, right)
    direction.sorts_descending? ? -comparison : comparison
  end
end

class Grant::Query::Builder(Model)
  # Per-query override of `Grant.settings.in_clause_limit`. When set, a
  # `where(col: array)` whose array exceeds this size is split into chunks of
  # this many values instead of the global default.
  @in_chunk_size : UInt32? = nil

  # Overrides the IN-list chunk size for this query, returning `self` to chain.
  #
  # When a `where(col: array)` carries more values than *size*, Grant
  # transparently splits it into multiple queries of at most *size* values each
  # and stitches the results back together (avoiding adapter IN-list limits and
  # huge single statements). Without this call the global
  # `Grant.settings.in_clause_limit` is used. Raises `ArgumentError` if *size*
  # falls outside 1 through Int32::MAX, the Array size bound.
  #
  # ```
  # # split a 10_000-element IN list into queries of 500 values each
  # User.where(id: huge_array).in_chunks(of: 500).to_a
  # ```
  def in_chunks(of size : Int32 | Int64) : self
    raise ArgumentError.new("in_chunks size must be positive") if size <= 0
    raise ArgumentError.new("in_chunks size exceeds 2147483647") if size > Int32::MAX
    copy = chain_copy
    copy.set_in_chunk_size(size.to_u32)
    copy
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
    size = Grant.settings.in_clause_limit
    raise ArgumentError.new("in_clause_limit must be positive") if size <= 0
    size.to_u32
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
    size = effective_in_chunk_size
    @where_fields.each_with_index do |field, index|
      next unless field.is_a?(InField) && field[:operator] == :in
      values = field[:value]
      return index.to_u32 if values.is_a?(Grant::Columns::SupportedArrayTypes) && values.size > size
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
  # different source records keep their multiplicity.
  protected def each_in_chunk(& : Grant::Query::Builder(Model) ->) : Nil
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

  private def chunk_page : ChunkPage
    fields = @order_fields
    if fields.empty? && Grant.settings.implicit_order && assembler.order
      fields = [{field: Model.primary_name, direction: Sort::Descending}]
    end
    identity = Model.primary_name if overlapping_chunks? && !distinct?
    ChunkPage.new(fields, db_type.pg?, (@offset || 0_i64).to_u64, @limit.try(&.to_u64), identity)
  end

  private def overlapping_chunks? : Bool
    @where_fields.any? { |field| field[:join] == :or }
  end

  # Apply the offset once. A sorted partition can contribute
  # any of the first offset + limit rows. An unordered read can stop early.
  private def each_read_chunk(page : ChunkPage, & : Grant::Query::Builder(Model) -> UInt32) : Nil
    return if @limit == 0
    # Hidden sort values can make two otherwise equal DISTINCT projections
    # different inside a slice. A local limit could discard the next value.
    prefix = page.prefix unless distinct? || page.overlapping?
    each_in_chunk do |chunk|
      chunk.offset!(nil)
      chunk.limit!(prefix.try(&.to_i64))
      collected = yield chunk
      break if prefix && page.list_of_columns.empty? && !distinct? && collected >= prefix
    end
  end

  protected def chunked_select : Array(Model)
    page = chunk_page
    rows = [] of Model
    each_read_chunk(page) do |chunk|
      rows.concat(read_chunk_records(chunk, page))
      rows.size.to_u32
    end
    page.finish(rows, distinct?) { |record| {record.to_h, record.extra_attributes} }
  end

  # Keep hidden sort keys outside the column plan. A projected record keeps
  # the same attributes, callbacks and computed fields as an ordinary SELECT.
  private def read_chunk_records(chunk : Grant::Query::Builder(Model), page : ChunkPage) : Array(Model)
    fields = page.list_of_columns
    return chunk.select_single if fields.empty?
    if select_columns || fields.any?(&.includes?('.'))
      chunk.select_columns = page.projection(select_columns || Model.fields)
      restrictions = chunk.association_restrictions
      records = chunk.assembler.select.run_with_order_keys(fields.size.to_u32, page.list_of_keys)
      records.each(&.strict_loading!) if strict_loading?
      records.each(&.readonly!) if readonly?
      associations = @includes_associations + @preload_associations + @eager_load_associations
      Grant::AssociationLoader.load_associations(records, associations, restrictions) unless associations.empty?
      return records
    end
    records = chunk.select_single
    records.each { |record| page.list_of_keys << fields.map { |column| record.read_attribute(column) } }
    records
  end

  protected def chunked_count : Int64
    return 0_i64 if @limit == 0
    return chunked_select.size.to_i64 if distinct?
    return chunked_ids.size.to_i64 if overlapping_chunks?
    page = ChunkPage.new([] of Grant::Query::OrderSupport::Term, db_type.pg?, (@offset || 0_i64).to_u64, @limit.try(&.to_u64))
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
    page = chunk_page
    projection = page.projection(field_names)
    rows = [] of Array(Grant::Columns::Type)
    each_read_chunk(page) do |chunk|
      chunk.pluck_single(projection).each do |row|
        page.list_of_keys << row.pop(page.list_of_columns.size) unless page.list_of_columns.empty?
        rows << row
      end
      rows.size.to_u32
    end
    page.finish(rows, distinct?) { |row| row }
  end

  private def compare_values(left : Grant::Columns::Type, right : Grant::Columns::Type) : Int32
    ChunkPage.compare(left, right)
  end

  # ---- Chunked write terminals -----------------------------------------------

  # Chunked UPDATE: runs one UPDATE per chunk inside a single transaction and
  # returns the summed rows_affected.
  protected def chunked_update_all(assignments : Array(Tuple(String, Grant::Columns::Type))) : Int64
    total = 0_i64
    Grant::Query::InChunks.in_transaction(Model.transaction_adapter, -> {
      each_in_chunk do |chunk_query|
        chunk_query.limit!(nil)
        chunk_query.offset!(nil)
        total += chunk_query.update_all_single(assignments)
      end
    })
    total
  end

  # Chunked DELETE: runs one DELETE per chunk inside a single transaction and
  # returns the summed rows_affected.
  protected def chunked_delete_all : Int64
    total = 0_i64
    Grant::Query::InChunks.in_transaction(Model.transaction_adapter, -> {
      each_in_chunk do |chunk_query|
        chunk_query.limit!(nil)
        chunk_query.offset!(nil)
        total += chunk_query.delete_all_single
      end
    })
    total
  end
end
