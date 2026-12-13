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
class Grant::Query::RelationState
  # Index into the WHERE clauses of the first `:in` field whose values exceed
  # *limit*, or nil when every list fits. This check is relation-state work and
  # does not depend on the model hydrated by the builder.
  # collar: none, Builder#in_chunks locates the first oversized list. See large_table_toolkit_spec.cr.
  def oversized_in_index(limit : UInt32) : UInt32?
    where_fields.each_with_index do |field, field_index|
      next unless field.is_a?(InField) && field[:operator] == :in
      field_value = field[:value]
      return field_index.to_u32 if field_value.is_a?(Grant::Columns::SupportedArrayTypes) && field_value.size > limit
    end
    nil
  end
end

# Sorting model-specific tuples creates another full sort instantiation for
# every model. Sort a single UInt32 array and use the original position to
# keep ties stable across the page boundary.
private module InChunkOrder
  alias ReadValue = Proc(UInt32, String, Grant::Columns::Type)
  alias OrderTerm = NamedTuple(field: String, direction: Grant::Query::Sort)

  def self.positions(size : UInt32, fields : Array(OrderTerm), db_type : Grant::Query::DbType, read : ReadValue) : Array(UInt32)
    positions = Array(UInt32).new(size.to_i32) { |position| position.to_u32 }
    positions.sort! do |left, right|
      comparison = 0
      fields.each do |term|
        left_value = read.call(left, term[:field])
        right_value = read.call(right, term[:field])
        direction = term[:direction]
        comparison = Grant::Query::ValueComparison.compare(left_value, right_value)
        next if comparison.zero?

        if left_value.nil? || right_value.nil?
          placement = direction.nulls_placement
          nulls_first = placement ? placement == :first : db_type.pg? == direction.sorts_descending?
          comparison = -comparison if nulls_first
        elsif direction.sorts_descending?
          comparison = -comparison
        end
        break
      end
      comparison.zero? ? left <=> right : comparison
    end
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
  # is not positive.
  #
  # ```
  # # split a 10_000-element IN list into queries of 500 values each
  # User.where(id: huge_array).in_chunks(of: 500).to_a
  # ```
  def in_chunks(of size : Int32 | Int64) : self
    validated_size = checked_chunk_size(size)
    copy = chain_copy
    copy.set_in_chunk_size(validated_size)
    copy
  end

  private def checked_chunk_size(size : Int32 | Int64) : UInt32
    raise ArgumentError.new("in_chunks size must be positive") if size <= 0
    raise ArgumentError.new("in_chunks size exceeds 2147483647") if size > Int32::MAX
    size.to_u32
  end

  # :nodoc:
  protected def set_in_chunk_size(size : UInt32) : Nil
    reset_load_state
    @in_chunk_size = size
  end

  # The effective IN-chunk size (per-query override or global setting).
  @[TypeOnce]
  protected def effective_in_chunk_size : UInt32
    @in_chunk_size || checked_chunk_size(Grant.settings.in_clause_limit)
  end

  # Copies large-table toolkit state (currently the per-query IN-chunk override)
  # from *other* into self. Called by `Builder#dup` so a duped query keeps its
  # `.in_chunks(of:)` setting.
  protected def copy_scale_state_from(other : self)
    @in_chunk_size = other.in_chunk_size_value
  end

  # Internal accessor for the per-query chunk override (used by `copy_scale_state_from`).
  protected def in_chunk_size_value : UInt32?
    @in_chunk_size
  end

  # Index into `@relation_state.where_fields` of the FIRST `:in` clause whose value array
  # exceeds the chunk size, or nil if no chunking is needed. We chunk a single
  # oversized IN list (the documented, common large-table case); other WHERE
  # conditions are replayed verbatim on every chunk.
  @[TypeOnce]
  protected def oversized_in_index : UInt32?
    @relation_state.oversized_in_index(effective_in_chunk_size)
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

  # Yields one builder per chunk: a dup of this query with the oversized IN
  # array replaced by the chunk slice. The dup drops limit/offset (the caller
  # re-imposes limit across chunks) and any per-chunk overrides as needed.
  protected def each_in_chunk(work : Proc(Grant::Query::Builder(Model), Bool)) : Nil
    chunk_size = effective_in_chunk_size
    field_index = @relation_state.oversized_in_index(chunk_size)
    return unless field_index

    @relation_state.each_chunk_where_fields(field_index, chunk_size, Proc(Array(Grant::Query::WhereField), Bool).new { |new_fields|
      chunk_query = dup
      chunk_query.clear_where_fields
      chunk_query.own_where_fields.concat(new_fields)
      work.call(chunk_query)
    })
  end

  protected def each_in_chunk(&block : Grant::Query::Builder(Model) ->)
    each_in_chunk(Proc(Grant::Query::Builder(Model), Bool).new { |chunk_query|
      block.call(chunk_query)
      true
    })
  end

  # ---- Chunked read terminals ------------------------------------------------

  # Runs the SELECT one chunk at a time and returns the combined
  # `Array(Model)`, de-duplicated by primary key and honoring ORDER + LIMIT
  # across chunk boundaries.
  #
  # When ORDER is set, results are merged in-memory with a stable sort so the
  # global ordering is correct across chunks — this costs O(total) memory for the
  # merged set. When LIMIT is set, collection stops early once enough rows are
  # gathered (after the merge, since the order must be global). `protected` —
  # invoked automatically by terminals like `#to_a`/`#select` when
  # `#should_chunk_in?` is true; you do not call it directly.
  #
  # ```
  # # transparently dispatched by a normal terminal call:
  # users = User.where(id: huge_array).in_chunks(of: 500).order(:name).to_a
  # # => Array(User), globally ordered and de-duplicated
  # ```
  protected def chunked_select : Array(Model)
    requested_limit = @relation_state.limit
    return [] of Model if requested_limit == 0
    start = @relation_state.offset || 0_u64
    fetch_limit = requested_limit + Math.min(start, Int64::MAX.to_u64 - requested_limit) if requested_limit
    has_order = !@relation_state.order_fields.empty?
    if @relation_state.order_fields.any?(&.[:direction].raw?)
      raise ArgumentError.new("Raw ORDER BY expressions cannot be merged across chunked IN queries")
    end

    collected = [] of Model
    seen = Set(Grant::Columns::Type).new
    pk = Model.primary_name

    each_in_chunk(Proc(Grant::Query::Builder(Model), Bool).new { |chunk_query|
      # The offset belongs to the deduplicated, globally ordered result.
      chunk_query.offset!(nil)
      chunk_query.limit!(fetch_limit)

      records = chunk_query.select_single
      records.each do |record|
        key = record.read_attribute(pk)
        next if seen.includes?(key)
        seen << key
        collected << record
      end

      has_order || fetch_limit.nil? || collected.size < fetch_limit
    })

    return [] of Model if start >= collected.size
    collected = merge_sort_records(collected) if has_order
    return collected if start.zero? && requested_limit.nil?

    available = collected.size.to_u32 - start.to_u32
    collected[start.to_i32, Math.min(requested_limit || available, available).to_i32]
  end

  # Chunked COUNT: sums per-chunk counts.
  #
  # NOTE: this is exact only when the chunked IN values are unique AND the query
  # is not `DISTINCT` across an overlapping projection. Because IN-list chunks
  # partition the value set, rows are not double-counted for a plain
  # `COUNT(*)` over a single oversized IN column. For `DISTINCT` counts across
  # chunks, prefer `ids` (which de-duplicates) and count the result.
  protected def chunked_count : Int64
    total = 0_i64
    each_in_chunk(Proc(Grant::Query::Builder(Model), Bool).new { |chunk_query|
      chunk_query.limit!(nil)
      chunk_query.offset!(nil)
      total += chunk_query.count_single
      true
    })
    total
  end

  # Chunked ids: concatenates and de-duplicates primary keys across chunks.
  protected def chunked_ids : Array(Grant::Columns::Type)
    seen = Set(Grant::Columns::Type).new
    result = [] of Grant::Columns::Type
    each_in_chunk(Proc(Grant::Query::Builder(Model), Bool).new { |chunk_query|
      chunk_query.limit!(nil)
      chunk_query.offset!(nil)
      chunk_query.ids_single.each do |id|
        next if seen.includes?(id)
        seen << id
        result << id
      end
      true
    })
    result
  end

  # Runs `pluck` one chunk at a time and concatenates the per-chunk rows into a
  # single `Array(Array(Grant::Columns::Type))` (one inner array per row, one
  # element per requested field).
  #
  # No de-duplication is performed — `pluck` is row-level, so identical rows are
  # preserved. `protected` — dispatched automatically by `#pluck` when the query
  # carries an oversized IN list; you do not call it directly.
  #
  # ```
  # # transparently dispatched by Query::Builder#pluck:
  # rows = User.where(id: huge_array).in_chunks(of: 500).pluck("id", "email")
  # # => [[1, "a@x.com"], [2, "b@x.com"], ...]
  # ```
  protected def chunked_pluck(field_names : Array(String)) : Array(Array(Grant::Columns::Type))
    result = [] of Array(Grant::Columns::Type)
    each_in_chunk(Proc(Grant::Query::Builder(Model), Bool).new { |chunk_query|
      chunk_query.limit!(nil)
      chunk_query.offset!(nil)
      result.concat(chunk_query.pluck_single(field_names))
      true
    })
    result
  end

  # ---- Chunked write terminals -----------------------------------------------

  # Chunked UPDATE: runs one UPDATE per chunk inside a single transaction and
  # returns the summed rows_affected.
  protected def chunked_update_all(assignments : Array(Tuple(String, Grant::Columns::Type))) : Int64
    total = 0_i64
    Grant::Query::InChunks.in_transaction(Model.transaction_adapter, -> {
      each_in_chunk(Proc(Grant::Query::Builder(Model), Bool).new { |chunk_query|
        chunk_query.limit!(nil)
        chunk_query.offset!(nil)
        total += chunk_query.update_all_single(assignments)
        true
      })
    })
    total
  end

  # Chunked DELETE: runs one DELETE per chunk inside a single transaction and
  # returns the summed rows_affected.
  protected def chunked_delete_all : Int64
    total = 0_i64
    Grant::Query::InChunks.in_transaction(Model.transaction_adapter, -> {
      each_in_chunk(Proc(Grant::Query::Builder(Model), Bool).new { |chunk_query|
        chunk_query.limit!(nil)
        chunk_query.offset!(nil)
        total += chunk_query.delete_all_single
        true
      })
    })
    total
  end

  # The sorter sees only positions and column values. Each model supplies
  # a reader and projects the resulting order onto its own records.
  private def merge_sort_records(records : Array(Model)) : Array(Model)
    read = InChunkOrder::ReadValue.new { |position, field| records[position].read_attribute(field) }
    positions = InChunkOrder.positions(records.size.to_u32, order_fields, db_type, read)
    positions.map { |position| records[position] }
  end
end
