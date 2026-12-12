require "../../spec_helper"

# Simulates a driver refusing a checkout before a statement can run.
private class CodegenParityRefusingAdapter < Grant::Adapter::Sqlite
  def database : DB::Database
    raise DB::ConnectionRefused.new("fixture refused checkout")
  end
end

{% begin %}
  {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class CodegenParityAuthor < Grant::Base
    connection {{ adapter_literal }}
    table codegen_parity_authors

    column id : Int64, primary: true
    column handle : String
    column display_name : String?
    column author_rank : Int16?
    column published_flag : Bool = false
    timestamps

    attr_readonly :handle

    has_many :articles, class_name: CodegenParityArticle, foreign_key: :author_id

    validates_presence_of :handle

    scope :published, ->(query : Grant::Query::Builder(CodegenParityAuthor)) { query.where(published_flag: true) }
    scope :with_min_rank, ->(min_rank : Int16) { where("author_rank >= ?", min_rank) }
    scope :ordered_by_handle, ->(query : Grant::Query::Builder(CodegenParityAuthor)) { query.order(:handle) }
  end

  class CodegenParityTrackedDirtyModel < Grant::Base
    connection {{ adapter_literal }}
    table codegen_parity_tracked_dirty_models

    column id : Int64, primary: true
    column title : String

    @[JSON::Field(ignore: true)]
    @[YAML::Field(ignore: true)]
    getter originals_calls : Int32 = 0

    @[JSON::Field(ignore: true)]
    @[YAML::Field(ignore: true)]
    getter pending_calls : Int32 = 0

    private def dirty_originals : Hash(String, Grant::Base::DirtyValue)
      @originals_calls += 1
      @original_attributes ||= {} of String => Grant::Base::DirtyValue
    end

    private def dirty_pending : Hash(String, Tuple(Grant::Base::DirtyValue, Grant::Base::DirtyValue))
      @pending_calls += 1
      @changed_attributes ||= {} of String => Tuple(Grant::Base::DirtyValue, Grant::Base::DirtyValue)
    end
  end

  class CodegenParityArticle < Grant::Base
    connection {{ adapter_literal }}
    table codegen_parity_articles

    column id : Int64, primary: true
    column author_id : Int64
    column headline : String
    timestamps

    belongs_to :author, class_name: CodegenParityAuthor, foreign_key: :author_id
  end

  class CodegenParityTenantItem < Grant::Base
    connection {{ adapter_literal }}
    table codegen_parity_tenant_items

    column id : Int64, primary: true
    column tenant_id : Int64?
    column label : String

    multitenant :tenant_id
  end

  # Four-model chain (3 association hops deep) for 3-level nested includes and
  # empty-association short-circuit verification.
  class CodegenParityOrganization < Grant::Base
    connection {{ adapter_literal }}
    table codegen_parity_organizations

    column id : Int64, primary: true
    column org_code : String

    has_many :divisions, class_name: CodegenParityDivision, foreign_key: :organization_id
  end

  class CodegenParityDivision < Grant::Base
    connection {{ adapter_literal }}
    table codegen_parity_divisions

    column id : Int64, primary: true
    column organization_id : Int64
    column division_title : String

    belongs_to :organization, class_name: CodegenParityOrganization, foreign_key: :organization_id
    has_many :teams, class_name: CodegenParityTeam, foreign_key: :division_id
  end

  class CodegenParityTeam < Grant::Base
    connection {{ adapter_literal }}
    table codegen_parity_teams

    column id : Int64, primary: true
    column division_id : Int64
    column team_title : String

    belongs_to :division, class_name: CodegenParityDivision, foreign_key: :division_id
    has_many :tickets, class_name: CodegenParityTicket, foreign_key: :team_id
  end

  class CodegenParityTicket < Grant::Base
    connection {{ adapter_literal }}
    table codegen_parity_tickets

    column id : Int64, primary: true
    column team_id : Int64
    column assigned_author_id : Int64?
    column ticket_title : String

    belongs_to :team, class_name: CodegenParityTeam, foreign_key: :team_id
    belongs_to :assigned_author, class_name: CodegenParityAuthor, foreign_key: :assigned_author_id, optional: true
  end
{% end %}

private def collect_sql_events(& : ->) : Array(Grant::Events::SQL)
  events = [] of Grant::Events::SQL
  handler = ->(event : Grant::Events::SQL) {
    events << event
    nil
  }
  Grant::Notifications.subscribed(Grant::Events::SQL, handler) { yield }
  events
end

private def unquote_sql(sql : String) : String
  sql.gsub(/["`]/, "").gsub(/\s*=\s*/, " = ")
end

private def recreate_codegen_parity_tables! : Nil
  CodegenParityTicket.migrator.drop_and_create
  CodegenParityTeam.migrator.drop_and_create
  CodegenParityDivision.migrator.drop_and_create
  CodegenParityOrganization.migrator.drop_and_create
  CodegenParityArticle.migrator.drop_and_create
  CodegenParityAuthor.migrator.drop_and_create
  CodegenParityTenantItem.migrator.drop_and_create
  CodegenParityTrackedDirtyModel.migrator.drop_and_create
end

private def clear_codegen_parity_tables! : Nil
  Grant::Tenant.clear
  CodegenParityTicket.clear
  CodegenParityTeam.clear
  CodegenParityDivision.clear
  CodegenParityOrganization.clear
  CodegenParityArticle.clear
  CodegenParityAuthor.clear
  CodegenParityTenantItem.unscoped.delete_all
  CodegenParityTrackedDirtyModel.clear
end

private alias ThreeLevelSnapshot = Array(Tuple(String, Array(Tuple(String, Array(Tuple(String, Array(String)))))))

private def build_direct_three_level_snapshot : ThreeLevelSnapshot
  CodegenParityOrganization.order(:id).all.to_a.map do |org|
    divisions = CodegenParityDivision.where(organization_id: org.id!).order(:id).all.to_a.map do |division|
      teams = CodegenParityTeam.where(division_id: division.id!).order(:id).all.to_a.map do |team|
        tickets = CodegenParityTicket.where(team_id: team.id!).order(:id).all.to_a.map(&.ticket_title)
        {team.team_title, tickets}
      end
      {division.division_title, teams}
    end
    {org.org_code, divisions}
  end
end

private def extract_eager_three_level_snapshot(orgs : Array(CodegenParityOrganization)) : ThreeLevelSnapshot
  orgs.map do |org|
    divisions = org.divisions.to_a.sort_by(&.id!).map do |division|
      teams = division.teams.to_a.sort_by(&.id!).map do |team|
        tickets = team.tickets.to_a.sort_by(&.id!).map(&.ticket_title)
        {team.team_title, tickets}
      end
      {division.division_title, teams}
    end
    {org.org_code, divisions}
  end
end

describe "Codegen-reduced active-record SQL and loaded-object parity" do
  before_all do
    recreate_codegen_parity_tables!
  end

  before_each do
    Grant.settings.index_hint_mode = :warn
    clear_codegen_parity_tables!
  end

  describe ".values_differ?" do
    it "detects a change between two concrete values" do
      Grant::Dirty.values_differ?("before", "after").should be_true
    end

    context "at the boundary" do
      it "treats repeated nil and equal strings as unchanged" do
        Grant::Dirty.values_differ?(nil, nil).should be_false
        Grant::Dirty.values_differ?("a", "a").should be_false
      end
    end

    context "just past the boundary" do
      it "distinguishes false from nil and numbers from text" do
        Grant::Dirty.values_differ?(false, false).should be_false
        Grant::Dirty.values_differ?(nil, false).should be_true
        Grant::Dirty.values_differ?(1_i64, "1").should be_true
      end
    end
  end

  describe ".apply_column_change" do
    it "reports the saved value even after multiple edits" do
      originals = {} of String => Grant::Base::DirtyValue
      Grant::Dirty.apply_column_change(originals, "label", "one", "two")
      Grant::Dirty.apply_column_change(originals, "label", "two", "three").should eq({"one", "three"})
    end

    context "at the boundary" do
      it "retains a nil baseline across consecutive changes" do
        originals = {} of String => Grant::Base::DirtyValue
        Grant::Dirty.apply_column_change(originals, "flag", nil, false).should eq({nil, false})
        Grant::Dirty.apply_column_change(originals, "flag", false, true).should eq({nil, true})
      end
    end

    context "just past the boundary" do
      it "drops a change when the column returns to its nil baseline" do
        originals = {} of String => Grant::Base::DirtyValue
        Grant::Dirty.apply_column_change(originals, "flag", nil, true)
        Grant::Dirty.apply_column_change(originals, "flag", true, nil).should be_nil
      end
    end
  end

  describe ".set_pending_column" do
    it "keys changes by their column" do
      pending = {} of String => Tuple(Grant::Base::DirtyValue, Grant::Base::DirtyValue)
      Grant::Dirty.set_pending_column(pending, "label", {"a", "b"})
      pending["label"].should eq({"a", "b"})
      pending["other"]?.should be_nil
    end

    context "at the boundary" do
      it "records the first change even with a nil baseline" do
        pending = {} of String => Tuple(Grant::Base::DirtyValue, Grant::Base::DirtyValue)
        Grant::Dirty.set_pending_column(pending, "flag", {nil, false})
        pending["flag"].should eq({nil, false})
      end
    end

    context "just past the boundary" do
      it "replaces the previous pair on the next assignment" do
        pending = {} of String => Tuple(Grant::Base::DirtyValue, Grant::Base::DirtyValue)
        Grant::Dirty.set_pending_column(pending, "flag", {nil, false})
        Grant::Dirty.set_pending_column(pending, "flag", {nil, true})
        pending["flag"].should eq({nil, true})
        pending["flag"].should_not eq({nil, false})
      end
    end
  end

  describe ".clear_pending_column" do
    it "removes the last pending change" do
      pending = {} of String => Tuple(Grant::Base::DirtyValue, Grant::Base::DirtyValue)
      Grant::Dirty.set_pending_column(pending, "flag", {nil, true})
      Grant::Dirty.clear_pending_column(pending, "flag")
      pending.should be_empty
    end

    context "at the boundary" do
      it "clears only the reverted column" do
        pending = {} of String => Tuple(Grant::Base::DirtyValue, Grant::Base::DirtyValue)
        Grant::Dirty.set_pending_column(pending, "flag", {true, false})
        Grant::Dirty.set_pending_column(pending, "label", {nil, "kept"})
        Grant::Dirty.clear_pending_column(pending, "flag")
        pending["flag"]?.should be_nil
        pending["label"].should eq({nil, "kept"})
      end
    end

    context "just past the boundary" do
      it "tolerates missing state and a missing key" do
        pending = {} of String => Tuple(Grant::Base::DirtyValue, Grant::Base::DirtyValue)
        Grant::Dirty.clear_pending_column(nil, "flag")
        Grant::Dirty.clear_pending_column(pending, "flag")
        pending.should be_empty
      end
    end
  end

  describe "#run_query" do
    it "delivers all rows in query order" do
      CodegenParityAuthor.create!(handle: "second")
      CodegenParityAuthor.create!(handle: "first")
      list_of_handles = [] of String
      reader = ->(rows : DB::ResultSet) : Nil {
        rows.each { list_of_handles << rows.read(String) }
      }
      CodegenParityAuthor.adapter.run_query("SELECT handle FROM codegen_parity_authors ORDER BY handle", [] of Grant::Columns::Type, "authors", reader)
      list_of_handles.should eq(["first", "second"])
    end

    context "at the boundary" do
      it "passes the single matching row to the reader" do
        CodegenParityAuthor.create!(handle: "first")
        list_of_handles = [] of String
        reader = ->(rows : DB::ResultSet) : Nil {
          rows.each { list_of_handles << rows.read(String) }
        }
        CodegenParityAuthor.adapter.run_query("SELECT handle FROM codegen_parity_authors", [] of Grant::Columns::Type, nil, reader)
        list_of_handles.should eq(["first"])
      end
    end

    context "just past the boundary" do
      it "calls the reader once even when the result set is empty" do
        calls = 0
        reader = ->(rows : DB::ResultSet) : Nil {
          calls += 1
          rows.move_next.should be_false
        }
        CodegenParityAuthor.adapter.run_query("SELECT handle FROM codegen_parity_authors", [] of Grant::Columns::Type, nil, reader)
        calls.should eq(1)
      end
    end
  end

  describe ".run_proc" do
    it "commits both writes in the same transaction" do
      Grant::Transaction.run_proc(CodegenParityAuthor.adapter, Grant::Transaction::Options.new, -> : Nil {
        CodegenParityAuthor.create!(handle: "one")
        CodegenParityAuthor.create!(handle: "two")
      })
      CodegenParityAuthor.order(:id).all.to_a.map(&.handle).should eq(["one", "two"])
    end

    context "at the boundary" do
      it "commits the work once" do
        Grant::Transaction.run_proc(CodegenParityAuthor.adapter, Grant::Transaction::Options.new, -> : Nil {
          CodegenParityAuthor.create!(handle: "committed")
        })
        CodegenParityAuthor.all.to_a.map(&.handle).should eq(["committed"])
      end
    end

    context "just past the boundary" do
      it "rolls back a write followed by a rollback signal" do
        Grant::Transaction.run_proc(CodegenParityAuthor.adapter, Grant::Transaction::Options.new, -> : Nil {
          CodegenParityAuthor.create!(handle: "rolled_back")
          raise Grant::Transaction::Rollback.new
        })
        CodegenParityAuthor.all.to_a.should be_empty
      end
    end
  end

  describe "multiplier 1: shared column-setter dirty tracking and plain-column dirty filters" do
    it "emits zero SQL on clean save, updates only changed columns, and loads identical attributes" do
      insert_events = collect_sql_events do
        CodegenParityAuthor.create!(handle: "ada", display_name: "Ada", author_rank: 4_i16, published_flag: false)
      end
      insert_sql = insert_events.select { |event| unquote_sql(event.sql).starts_with?("INSERT INTO codegen_parity_authors") }
      insert_sql.size.should eq(1)
      insert_sql.first.binds.should contain("ada")
      insert_sql.first.binds.should contain("Ada")

      saved = CodegenParityAuthor.where(handle: "ada").first!
      loaded = CodegenParityAuthor.find!(saved.id!)

      # Reassigning identical scalar and converter values allocates no dirty maps and emits zero SQL on save.
      loaded.display_name = "Ada"
      loaded.author_rank = 4_i16
      loaded.published_flag = false
      loaded.__dirty_tracking_allocated?.should be_false
      loaded.has_changes_to_save?.should be_false

      noop_events = collect_sql_events { loaded.save! }
      noop_updates = noop_events.select { |event| unquote_sql(event.sql).starts_with?("UPDATE codegen_parity_authors") }
      noop_updates.should be_empty

      # Mutate display_name and published_flag; mutate author_rank and revert it to its baseline.
      loaded.display_name = "Ada Lovelace"
      loaded.published_flag = true
      loaded.author_rank = 9_i16
      loaded.will_save_change_to_display_name?(from: "Ada", to: "Ada Lovelace").should be_true
      loaded.will_save_change_to_display_name?(from: "Wrong").should be_false
      loaded.will_save_change_to_published_flag?(from: false, to: true).should be_true
      loaded.will_save_change_to_author_rank?(from: 4_i16, to: 9_i16).should be_true
      loaded.author_rank = 4_i16
      loaded.author_rank_changed?.should be_false

      update_events = collect_sql_events { loaded.save! }
      updates = update_events.select { |event| unquote_sql(event.sql).starts_with?("UPDATE codegen_parity_authors") }
      updates.size.should eq(1)
      normalized_update = unquote_sql(updates.first.sql).gsub(/\s*=\s*/, " = ")
      normalized_update.should contain("display_name =")
      normalized_update.should contain("published_flag =")
      normalized_update.should_not contain("author_rank =")
      normalized_update.should_not contain("handle =")
      updates.first.binds.should contain("Ada Lovelace")

      loaded.saved_change_to_display_name?(from: "Ada", to: "Ada Lovelace").should be_true
      loaded.saved_change_to_author_rank?.should be_false

      reloaded = CodegenParityAuthor.find!(saved.id!)
      reloaded.handle.should eq("ada")
      reloaded.display_name.should eq("Ada Lovelace")
      reloaded.author_rank.should eq(4_i16)
      reloaded.published_flag.should be_true
    end

    it "dispatches through private dirty_originals and dirty_pending accessors and enforces attr_readonly" do
      saved = CodegenParityTrackedDirtyModel.create!(title: "v1")
      loaded = CodegenParityTrackedDirtyModel.find!(saved.id!)

      loaded.title = "v1"
      loaded.originals_calls.should eq(0)
      loaded.pending_calls.should eq(0)

      loaded.title = "v2"
      loaded.originals_calls.should eq(1)
      loaded.pending_calls.should eq(1)

      loaded.title = "v1"
      loaded.originals_calls.should eq(2)
      loaded.pending_calls.should eq(1)
      loaded.title_changed?.should be_false

      author = CodegenParityAuthor.find!(CodegenParityAuthor.create!(handle: "immutable", display_name: "Ada").id!)
      expect_raises(Grant::ReadonlyAttributeError) do
        author.handle = "mutated"
      end
    end
  end

  describe "multiplier 2: query cache, index-hint fallback, and shared executors" do
    it "emits live SQL on cache miss, zero live SQL on cache hit with cloned objects, and re-queries after write" do
      first_author = CodegenParityAuthor.create!(handle: "cached_one", display_name: "One", published_flag: true)

      Grant.cache do
        miss_events = collect_sql_events do
          rows = CodegenParityAuthor.where(published_flag: true).order(:id).all
          rows.map(&.id).should eq([first_author.id])
          CodegenParityAuthor.where(published_flag: true).count.should eq(1_i64)
        end
        live_misses = miss_events.reject(&.cached?).select { |event| unquote_sql(event.sql).includes?("codegen_parity_authors") }
        live_misses.size.should eq(2)
        unquote_sql(live_misses[0].sql).should eq(unquote_sql(CodegenParityAuthor.where(published_flag: true).order(:id).to_sql))
        unquote_sql(live_misses[1].sql).should contain("COUNT(")

        cached_copy_first = [] of CodegenParityAuthor
        hit_events = collect_sql_events do
          cached_copy_first = CodegenParityAuthor.where(published_flag: true).order(:id).all.to_a
          CodegenParityAuthor.where(published_flag: true).count.should eq(1_i64)
        end
        hit_events.reject(&.cached?).select { |event| unquote_sql(event.sql).includes?("codegen_parity_authors") }.should be_empty
        cached_notifications = hit_events.select(&.cached?)
        cached_notifications.size.should eq(2)
        cached_notifications[0].sql.should eq(live_misses[0].sql)
        cached_notifications[0].binds.should eq(live_misses[0].binds)
        cached_notifications[1].sql.should eq(live_misses[1].sql)

        # Mutating the returned record in memory leaves the cached snapshot untouched.
        cached_copy_first.first.display_name = "Mutated In Memory"
        fresh_cached = CodegenParityAuthor.where(published_flag: true).order(:id).all.to_a
        fresh_cached.first.display_name.should eq("One")

        # Uncached block forces a live database read.
        uncached_events = collect_sql_events do
          Grant.uncached do
            CodegenParityAuthor.where(published_flag: true).count.should eq(1_i64)
          end
        end
        uncached_events.count { |event| !event.cached? && event.sql == cached_notifications[1].sql && event.binds == cached_notifications[1].binds }.should eq(1)
        uncached_events.count(&.cached?).should eq(0)

        # A write invalidates the query cache and the next read hits the database again.
        second_author = CodegenParityAuthor.create!(handle: "cached_two", display_name: "Two", published_flag: true)
        post_write_events = collect_sql_events do
          reloaded_rows = CodegenParityAuthor.where(published_flag: true).order(:id).all
          reloaded_rows.map(&.id).should eq([first_author.id, second_author.id])
          CodegenParityAuthor.where(published_flag: true).count.should eq(2_i64)
        end
        post_write_events.count { |event| !event.cached? && unquote_sql(event.sql).includes?("codegen_parity_authors") }.should eq(2)
      end
    end

    it "falls back without index hints when an index is missing and returns identical loaded objects" do
      created = CodegenParityAuthor.create!(handle: "hinted", display_name: "Hinted", published_flag: true)
      expected = CodegenParityAuthor.where(published_flag: true).order(:id).all.to_a

      Grant.settings.index_hint_mode = :warn
      fallback_rows = CodegenParityAuthor.where(published_flag: true).order(:id).use_index("idx_missing_codegen_parity").all.to_a
      fallback_rows.map(&.id).should eq([created.id])
      fallback_rows.map(&.handle).should eq(expected.map(&.handle))
      fallback_rows.map(&.display_name).should eq(expected.map(&.display_name))
    end
  end

  describe "multiplier 3: typed-once save transaction and virtualized multitenant row writes" do
    it "emits zero DML on failed validation, rolls back inner savepoints, and scopes multitenant UPDATE/DELETE SQL" do
      invalid_author = CodegenParityAuthor.new(handle: "", display_name: "Invalid")
      failed_events = collect_sql_events do
        invalid_author.save.should be_false
      end
      failed_dml = failed_events.select do |event|
        normalized = unquote_sql(event.sql)
        normalized.starts_with?("INSERT") || normalized.starts_with?("UPDATE")
      end
      failed_dml.should be_empty
      invalid_author.persisted?.should be_false

      # Nested savepoint rollback preserves the outer save while discarding the inner save.
      outer_id : Int64? = nil
      CodegenParityAuthor.transaction do
        outer = CodegenParityAuthor.create!(handle: "outer_saved", display_name: "Outer")
        outer_id = outer.id!

        CodegenParityAuthor.transaction(requires_new: true) do
          CodegenParityAuthor.create!(handle: "inner_rolled_back", display_name: "Inner")
          raise Grant::Transaction::Rollback.new
        end
      end
      CodegenParityAuthor.where(handle: "outer_saved").count.should eq(1_i64)
      CodegenParityAuthor.where(handle: "inner_rolled_back").count.should eq(0_i64)
      if persisted_outer_id = outer_id
        CodegenParityAuthor.find!(persisted_outer_id).display_name.should eq("Outer")
      end

      # Multitenant UPDATE and DELETE emit SQL constrained by both id and tenant_id.
      tenant_item_id = 0_i64
      Grant::Tenant.with(100_i64) do
        tenant_item = CodegenParityTenantItem.create!(label: "t100_initial")
        tenant_item_id = tenant_item.id!

        tenant_item.label = "t100_saved"
        save_events = collect_sql_events { tenant_item.save! }
        tenant_updates = save_events.select { |event| unquote_sql(event.sql).starts_with?("UPDATE codegen_parity_tenant_items") }
        tenant_updates.size.should eq(1)
        unquote_sql(tenant_updates.first.sql).should contain("tenant_id =")
        tenant_updates.first.binds.should contain(100_i64)
        tenant_updates.first.binds.should contain(tenant_item_id)

        update_col_events = collect_sql_events do
          tenant_item.update_columns(label: "t100_columns").should be_true
        end
        col_updates = update_col_events.select { |event| unquote_sql(event.sql).starts_with?("UPDATE codegen_parity_tenant_items") }
        col_updates.size.should eq(1)
        unquote_sql(col_updates.first.sql).should contain("tenant_id =")
        col_updates.first.binds.should contain(100_i64)

        CodegenParityTenantItem.find!(tenant_item_id).label.should eq("t100_columns")
      end

      stale_copy = CodegenParityTenantItem.unscoped(&.find!(tenant_item_id))
      Grant::Tenant.with(200_i64) do
        stale_copy.label = "hijack"
        expect_raises(Grant::TenantMismatchError) { stale_copy.save }
        mismatch = expect_raises(Grant::TenantMismatchError) { stale_copy.update_columns(label: "hijack2") }
        mismatch.message.should eq("Cannot save or destroy CodegenParityTenantItem with tenant_id=100 " \
                                   "while current tenant is 200. Use CodegenParityTenantItem.unscoped { ... } " \
                                   "for deliberate cross-tenant writes.")
        expect_raises(Grant::TenantMismatchError) { stale_copy.delete }
        expect_raises(Grant::TenantMismatchError) { stale_copy.destroy }
      end

      missing = expect_raises(Grant::NoTenantError) { stale_copy.update_columns(label: "missing") }
      missing.message.should eq("No current tenant set. Wrap the query in Grant::Tenant.with(id) { ... }, " \
                                "or use Model.unscoped { ... } for deliberate cross-tenant access.")
      expect_raises(Grant::NoTenantError) { stale_copy.delete }

      # Original tenant's row remains untouched, and destroy inside tenant 100 scopes DELETE by tenant_id.
      Grant::Tenant.with(100_i64) do
        intact = CodegenParityTenantItem.find!(tenant_item_id)
        intact.label.should eq("t100_columns")

        destroy_events = collect_sql_events { intact.destroy }
        tenant_deletes = destroy_events.select { |event| unquote_sql(event.sql).starts_with?("DELETE FROM codegen_parity_tenant_items") }
        tenant_deletes.size.should eq(1)
        unquote_sql(tenant_deletes.first.sql).should contain("tenant_id =")
        tenant_deletes.first.binds.should contain(100_i64)
        tenant_deletes.first.binds.should contain(tenant_item_id)
        CodegenParityTenantItem.where(id: tenant_item_id).exists?.should be_false
      end
    end
  end

  describe "#update_columns" do
    after_each do
      Grant::ConnectionRegistry.remove_connection("parity_timeout", :writing)
      Grant::ConnectionRegistry.remove_connection("parity_refusal", :writing)
    end

    it "rejects an empty assignment before changing the row" do
      Grant::Tenant.with(42_i64) do
        record = CodegenParityTenantItem.create!(label: "unchanged")
        expect_raises(ArgumentError, "No columns given to update_columns") do
          record.update_columns(Grant::ModelArgs.new)
        end
        CodegenParityTenantItem.find!(record.id!).label.should eq("unchanged")
      end
    end

    context "at the boundary of a single column and tenant" do
      it "updates one field and clears its pending change" do
        Grant::Tenant.with(42_i64) do
          record = CodegenParityTenantItem.create!(label: "before")
          record.update_columns(label: "after").should be_true
          record.has_changes_to_save?.should be_false
          CodegenParityTenantItem.find!(record.id!).label.should eq("after")
        end
      end
    end

    context "just past the boundary of a working connection" do
      it "propagates the tenant checkout timeout and retains the driver cause" do
        Grant::ConnectionRegistry.establish_connection(database: "parity_timeout", role: :writing,
          url: ADAPTER_URL, pool_size: 1, initial_pool_size: 1, checkout_timeout: 200.milliseconds)
        adapter = Grant::ConnectionRegistry.get_adapter("parity_timeout", :writing)
        Grant::Tenant.with(42_i64) do
          record = CodegenParityTenantItem.create!(label: "before")
          ready = Channel(Nil).new
          release = Channel(Nil).new
          finished = Channel(Nil).new
          spawn(name: "hold tenant connection") do
            adapter.open do |_|
              ready.send(nil)
              release.receive?
            end
          ensure
            ready.close
            finished.close
          end

          begin
            ready.receive
            CodegenParityTenantItem.connected_to(database: "parity_timeout") do
              error = expect_raises(Grant::ConnectionTimeoutError) { record.update_columns(label: "after") }
              error.message.should eq("Could not check out a connection in 0.2 seconds")
              error.cause.should be_a(DB::PoolTimeout)
            end
          ensure
            release.close
            finished.receive?
          end
          CodegenParityTenantItem.find!(record.id!).label.should eq("before")
          record.update_columns(label: "retry").should be_true
          CodegenParityTenantItem.find!(record.id!).label.should eq("retry")
        end
      end

      it "propagates a refused connection with its original message and cause" do
        Grant::ConnectionRegistry.establish_connection(database: "parity_refusal", role: :writing,
          adapter: CodegenParityRefusingAdapter, url: "sqlite3::memory:", retry_attempts: 0)
        Grant::Tenant.with(42_i64) do
          record = CodegenParityTenantItem.create!(label: "before")
          CodegenParityTenantItem.connected_to(database: "parity_refusal") do
            error = expect_raises(Grant::ConnectionFailed) { record.update_columns(label: "after") }
            error.message.should eq("Could not connect to parity_refusal:writing: fixture refused checkout")
            error.cause.should be_a(DB::ConnectionRefused)
          end
          CodegenParityTenantItem.find!(record.id!).label.should eq("before")
        end
      end
    end
  end

  describe "named scopes" do
    describe ".adopt" do
      it "returns the same instance for an existing named scope" do
        published = CodegenParityAuthor.published
        CodegenParityAuthor::BuildNamedScopeRelation.adopt(published).same?(published).should be_true
      end

      context "at the boundary of a plain builder" do
        it "keeps the concrete relation and its scopes through adoption and chaining" do
          published = CodegenParityAuthor.create!(handle: "kept", author_rank: 4_i16, published_flag: true)
          CodegenParityAuthor.create!(handle: "other", author_rank: 5_i16, published_flag: true)
          plain = CodegenParityAuthor.where(handle: "kept")
          plain.should_not be_a(CodegenParityAuthor::BuildNamedScopeRelation)

          adopted = CodegenParityAuthor::BuildNamedScopeRelation.adopt(plain)
          adopted.class.should eq(CodegenParityAuthor::BuildNamedScopeRelation)
          adopted.responds_to?(:published).should be_true
          adopted.responds_to?(:with_min_rank).should be_true
          adopted.responds_to?(:ordered_by_handle).should be_true
          adopted.responds_to?(:missing_scope).should be_false

          chained = adopted.published.limit(1).with_min_rank(4_i16).ordered_by_handle
          chained.class.should eq(CodegenParityAuthor::BuildNamedScopeRelation)
          chained.all.to_a.map(&.id!).should eq([published.id!])
          adopted.to_sql.should eq(plain.to_sql)
          adopted.with_min_rank(5_i16).all.to_a.should be_empty
        end
      end

      context "just past the boundary of the matching rows" do
        it "preserves an empty relation through a named scope" do
          CodegenParityAuthor.create!(handle: "present", published_flag: true)
          empty = CodegenParityAuthor.where(handle: "missing")
          CodegenParityAuthor::BuildNamedScopeRelation.adopt(empty).published.all.to_a.should be_empty
        end
      end
    end

    it "emits identical SQL, identical binds, and identical loaded objects to explicit Builder chains" do
      CodegenParityAuthor.create!(handle: "zeta", display_name: "Zeta", author_rank: 12_i16, published_flag: true)
      CodegenParityAuthor.create!(handle: "alpha", display_name: "Alpha", author_rank: 8_i16, published_flag: true)
      CodegenParityAuthor.create!(handle: "low_rank", display_name: "Low", author_rank: 2_i16, published_flag: true)
      CodegenParityAuthor.create!(handle: "draft", display_name: "Draft", author_rank: 15_i16, published_flag: false)

      base_published = CodegenParityAuthor.published
      base_published.should be_a(CodegenParityAuthor::BuildNamedScopeRelation)

      scoped_relation = base_published.with_min_rank(5_i16).ordered_by_handle
      scoped_relation.should be_a(CodegenParityAuthor::BuildNamedScopeRelation)

      explicit_relation = CodegenParityAuthor
        .where(published_flag: true)
        .where("author_rank >= ?", 5_i16)
        .order(:handle)

      scoped_relation.to_sql.should eq(explicit_relation.to_sql)

      scoped_rows = [] of CodegenParityAuthor
      scoped_events = collect_sql_events { scoped_rows = scoped_relation.all.to_a }

      explicit_rows = [] of CodegenParityAuthor
      explicit_events = collect_sql_events { explicit_rows = explicit_relation.all.to_a }

      scoped_selects = scoped_events.select { |event| unquote_sql(event.sql).includes?("codegen_parity_authors") }
      explicit_selects = explicit_events.select { |event| unquote_sql(event.sql).includes?("codegen_parity_authors") }
      scoped_selects.size.should eq(1)
      explicit_selects.size.should eq(1)
      scoped_selects.first.sql.should eq(explicit_selects.first.sql)
      scoped_selects.first.binds.should eq(explicit_selects.first.binds)

      scoped_rows.map(&.handle).should eq(["alpha", "zeta"])
      scoped_rows.map(&.id).should eq(explicit_rows.map(&.id))
      scoped_rows.map(&.display_name).should eq(explicit_rows.map(&.display_name))
      scoped_rows.map(&.author_rank).should eq(explicit_rows.map(&.author_rank))

      # Chaining did not mutate base_published.
      base_published.all.to_a.size.should eq(3)
      CodegenParityAuthor.responds_to?(:nonexistent_scope).should be_false
    end
  end

  describe "multiplier 5: typed-once AssociationLoader eager loading" do
    context "nested includes three levels deep" do
      it "executes four batch SELECTs in hierarchy order, zero traversal queries, and matches direct loading" do
        org_one = CodegenParityOrganization.create!(org_code: "org_north")
        org_two = CodegenParityOrganization.create!(org_code: "org_south")

        div_a = CodegenParityDivision.create!(organization_id: org_one.id!, division_title: "Platform")
        div_b = CodegenParityDivision.create!(organization_id: org_one.id!, division_title: "Security")
        div_c = CodegenParityDivision.create!(organization_id: org_two.id!, division_title: "Research")

        team_a1 = CodegenParityTeam.create!(division_id: div_a.id!, team_title: "Compiler")
        team_a2 = CodegenParityTeam.create!(division_id: div_a.id!, team_title: "Runtime")
        team_c1 = CodegenParityTeam.create!(division_id: div_c.id!, team_title: "Applied")
        # div_b intentionally has zero teams inside the populated tree.

        CodegenParityTicket.create!(team_id: team_a1.id!, ticket_title: "T-101")
        CodegenParityTicket.create!(team_id: team_a1.id!, ticket_title: "T-102")
        CodegenParityTicket.create!(team_id: team_a2.id!, ticket_title: "T-201")
        CodegenParityTicket.create!(team_id: team_c1.id!, ticket_title: "T-301")

        expected_snapshot = build_direct_three_level_snapshot

        loaded_orgs = [] of CodegenParityOrganization
        load_events = collect_sql_events do
          loaded_orgs = CodegenParityOrganization.includes(divisions: {teams: :tickets}).order(:id).all.to_a
        end

        selects = load_events.select { |event| unquote_sql(event.sql).starts_with?("SELECT ") }
        selects.size.should eq(4)
        unquote_sql(selects[0].sql).should contain("FROM codegen_parity_organizations")
        unquote_sql(selects[1].sql).should contain("FROM codegen_parity_divisions")
        unquote_sql(selects[1].sql).should contain("organization_id IN")
        selects[1].binds.should contain(org_one.id!)
        selects[1].binds.should contain(org_two.id!)

        unquote_sql(selects[2].sql).should contain("FROM codegen_parity_teams")
        unquote_sql(selects[2].sql).should contain("division_id IN")
        selects[2].binds.should contain(div_a.id!)
        selects[2].binds.should contain(div_b.id!)
        selects[2].binds.should contain(div_c.id!)

        unquote_sql(selects[3].sql).should contain("FROM codegen_parity_tickets")
        unquote_sql(selects[3].sql).should contain("team_id IN")
        selects[3].binds.should contain(team_a1.id!)
        selects[3].binds.should contain(team_a2.id!)
        selects[3].binds.should contain(team_c1.id!)

        # Traversing all three levels emits zero additional SQL statements and matches direct loading.
        eager_snapshot : ThreeLevelSnapshot = [] of Tuple(String, Array(Tuple(String, Array(Tuple(String, Array(String))))))
        traversal_events = collect_sql_events do
          loaded_orgs.each do |org|
            org.association_loaded?(:divisions).should be_true
            org.divisions.to_a.each do |division|
              division.association_loaded?(:teams).should be_true
              division.teams.to_a.each do |team|
                team.association_loaded?(:tickets).should be_true
              end
            end
          end
          eager_snapshot = extract_eager_three_level_snapshot(loaded_orgs)
        end
        traversal_events.should be_empty
        eager_snapshot.should eq(expected_snapshot)
      end
    end

    context "cyclic includes (A includes B includes A)" do
      it "loads both directions of the cycle in bounded batch queries without extra SQL on traversal" do
        ada = CodegenParityAuthor.create!(handle: "cycle_ada", display_name: "Ada", published_flag: true)
        grace = CodegenParityAuthor.create!(handle: "cycle_grace", display_name: "Grace", published_flag: true)

        art_one = CodegenParityArticle.create!(author_id: ada.id!, headline: "Analytical Engine")
        art_two = CodegenParityArticle.create!(author_id: ada.id!, headline: "Bernoulli Notes")
        art_three = CodegenParityArticle.create!(author_id: grace.id!, headline: "COBOL Compiler")

        direct_author_cycle = CodegenParityAuthor.order(:id).all.map do |author|
          article_pairs = CodegenParityArticle.where(author_id: author.id!).order(:id).all.map do |article|
            owner = CodegenParityAuthor.find!(article.author_id)
            {article.headline, owner.handle, owner.display_name}
          end
          {author.handle, article_pairs}
        end

        loaded_authors = [] of CodegenParityAuthor
        author_cycle_events = collect_sql_events do
          loaded_authors = CodegenParityAuthor.includes(articles: :author).order(:id).all.to_a
        end

        author_selects = author_cycle_events.select { |event| unquote_sql(event.sql).starts_with?("SELECT ") }
        # Grant's preload_has sets the inverse belongs_to (:author) on each loaded Article when inverse is known,
        # or executes at most 1 batch SELECT for the parent Author; either way bounded <= 3 SELECTs and 0 on traversal.
        (author_selects.size >= 2 && author_selects.size <= 3).should be_true
        unquote_sql(author_selects[0].sql).should contain("FROM codegen_parity_authors")
        unquote_sql(author_selects[1].sql).should contain("FROM codegen_parity_articles")
        unquote_sql(author_selects[1].sql).should contain("author_id IN")

        eager_author_cycle = [] of Tuple(String, Array(Tuple(String, String, String?)))
        author_walk_events = collect_sql_events do
          eager_author_cycle = loaded_authors.map do |author|
            author.association_loaded?(:articles).should be_true
            pairs = author.articles.to_a.sort_by(&.id!).map do |article|
              article.association_loaded?(:author).should be_true
              owner = article.author
              owner.should_not be_nil
              resolved_owner = owner || raise "Expected eager-loaded cycle author"
              {article.headline, resolved_owner.handle, resolved_owner.display_name}
            end
            {author.handle, pairs}
          end
        end
        author_walk_events.should be_empty
        eager_author_cycle.should eq(direct_author_cycle)

        # Reverse cycle: B includes A includes B (Article -> Author -> Articles).
        loaded_articles = [] of CodegenParityArticle
        article_cycle_events = collect_sql_events do
          loaded_articles = CodegenParityArticle.includes(author: :articles).order(:id).all.to_a
        end
        article_selects = article_cycle_events.select { |event| unquote_sql(event.sql).starts_with?("SELECT ") }
        article_selects.size.should eq(3)
        unquote_sql(article_selects[0].sql).should contain("FROM codegen_parity_articles")
        unquote_sql(article_selects[1].sql).should contain("FROM codegen_parity_authors")
        unquote_sql(article_selects[2].sql).should contain("FROM codegen_parity_articles")

        article_walk_events = collect_sql_events do
          loaded_articles.map(&.id).should eq([art_one.id, art_two.id, art_three.id])
          loaded_articles.each do |article|
            article.association_loaded?(:author).should be_true
            owner = article.author || raise "Expected article author"
            owner.association_loaded?(:articles).should be_true
            owner.articles.to_a.map(&.id).should contain(article.id)
          end
        end
        article_walk_events.should be_empty
      end
    end

    context "empty associations" do
      it "short-circuits downstream batch queries on empty collections, empty roots, and nil belongs_to" do
        lonely_org = CodegenParityOrganization.create!(org_code: "lonely_org")

        # 1. Existing parent with zero children in a 3-level nested includes:
        #    queries organizations (1 row) and divisions (0 rows), then stops (0 team/ticket queries).
        loaded_lonely = [] of CodegenParityOrganization
        lonely_events = collect_sql_events do
          loaded_lonely = CodegenParityOrganization
            .where(id: lonely_org.id!)
            .includes(divisions: {teams: :tickets})
            .all
            .to_a
        end
        lonely_selects = lonely_events.select { |event| unquote_sql(event.sql).starts_with?("SELECT ") }
        lonely_selects.size.should eq(2)
        unquote_sql(lonely_selects[0].sql).should contain("FROM codegen_parity_organizations")
        unquote_sql(lonely_selects[1].sql).should contain("FROM codegen_parity_divisions")

        lonely_walk_events = collect_sql_events do
          loaded_lonely.size.should eq(1)
          loaded_lonely.first.association_loaded?(:divisions).should be_true
          loaded_lonely.first.divisions.to_a.should be_empty
        end
        lonely_walk_events.should be_empty
        CodegenParityDivision.where(organization_id: lonely_org.id!).all.to_a.should be_empty

        # 2. Empty root result: executes 1 SELECT on root table and 0 child batch queries.
        empty_root_events = collect_sql_events do
          empty_orgs = CodegenParityOrganization
            .where(org_code: "does_not_exist")
            .includes(divisions: {teams: :tickets})
            .all
            .to_a
          empty_orgs.should be_empty
        end
        empty_root_events.count { |event| unquote_sql(event.sql).starts_with?("SELECT ") }.should eq(1)

        # 3. Optional belongs_to with nil foreign key: executes 1 SELECT on tickets, 0 on authors, and caches nil.
        div = CodegenParityDivision.create!(organization_id: lonely_org.id!, division_title: "Ops")
        team = CodegenParityTeam.create!(division_id: div.id!, team_title: "Infra")
        unassigned_ticket = CodegenParityTicket.create!(team_id: team.id!, assigned_author_id: nil, ticket_title: "Unassigned")

        loaded_tickets = [] of CodegenParityTicket
        nil_fk_events = collect_sql_events do
          loaded_tickets = CodegenParityTicket.where(id: unassigned_ticket.id!).includes(:assigned_author).all.to_a
        end
        nil_fk_events.count { |event| unquote_sql(event.sql).starts_with?("SELECT ") }.should eq(1)

        nil_walk_events = collect_sql_events do
          loaded_tickets.first.association_loaded?(:assigned_author).should be_true
          loaded_tickets.first.assigned_author.should be_nil
        end
        nil_walk_events.should be_empty
      end
    end
  end

  describe ".where_in" do
    it "matches only the supplied keys on a populated table" do
      first = CodegenParityAuthor.create!(handle: "first")
      CodegenParityAuthor.create!(handle: "excluded")
      last = CodegenParityAuthor.create!(handle: "last")
      selected = Grant::AssociationLoader.where_in(CodegenParityAuthor.current_scope, "id", [first.id!, last.id!] of Grant::Columns::Type)
      selected.order(:id).all.to_a.map(&.id!).should eq([first.id!, last.id!])
    end

    context "at the boundary of one matching key" do
      it "binds a SQL-shaped string as a single key" do
        hostile = "x') OR 1=1 --"
        author = CodegenParityAuthor.create!(handle: hostile)
        CodegenParityAuthor.create!(handle: "other")
        filtered = Grant::AssociationLoader.where_in(CodegenParityAuthor.current_scope, "handle", [hostile] of Grant::Columns::Type)
        filtered.all.to_a.map(&.id!).should eq([author.id!])
      end

      it "filters out every row for empty or missing keys even on a populated table" do
        author = CodegenParityAuthor.create!(handle: "present")
        relation = CodegenParityAuthor.current_scope
        relation.all.to_a.map(&.id!).should eq([author.id!])
        empty = Grant::AssociationLoader.where_in(relation, "id", [] of Grant::Columns::Type)
        empty.all.to_a.should be_empty
        unquote_sql(empty.to_sql).should contain("1 = 0")
        missing = Grant::AssociationLoader.where_in(relation, "id", [nil, author.id!] of Grant::Columns::Type)
        missing.all.to_a.should be_empty
        single = Grant::AssociationLoader.where_in(relation, "id", [author.id!] of Grant::Columns::Type)
        single.all.to_a.map(&.id!).should eq([author.id!])
      end
    end

    context "just past the boundary of a homogeneous key list" do
      it "rejects mixed keys before a query can run" do
        expect_raises(TypeCastError, /\ACast from String to Int64 failed/) do
          Grant::AssociationLoader.where_in(CodegenParityAuthor.current_scope, "id", [1_i64, "1"] of Grant::Columns::Type)
        end
      end

      it "rejects a trailing nil even after a valid key" do
        expect_raises(TypeCastError, /\ACast from Nil to Int64 failed/) do
          Grant::AssociationLoader.where_in(CodegenParityAuthor.current_scope, "id", [1_i64, nil] of Grant::Columns::Type)
        end
      end

      it "rejects unsupported first keys" do
        expect_raises(ArgumentError, "Cannot load associations by Bool keys") do
          Grant::AssociationLoader.where_in(CodegenParityAuthor.current_scope, "id", [true] of Grant::Columns::Type)
        end
      end
    end
  end

  {% if (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}
    describe "SQLite dual-engine parity (:libsqlite3 vs Grant::SQLiteEngine :grant)" do
      it "produces identical SQL sequences and identical loaded objects on both SQLite engines" do
        previous_engine = Grant.settings.sqlite_engine
        temp_dir = File.join(Dir.tempdir, "grant_codegen_parity_#{Process.pid}_#{Random::Secure.hex(4)}")
        Dir.mkdir_p(temp_dir)

        engine_results = {} of Symbol => Tuple(Array(String), ThreeLevelSnapshot, Array(String), String)

        begin
          [:libsqlite3, :grant].each do |engine_mode|
            db_file = File.join(temp_dir, "parity_#{engine_mode}.sqlite3")
            Grant.settings.sqlite_engine = engine_mode
            Grant::ConnectionRegistry.establish_connection(
              database: "sqlite",
              adapter: Grant::Adapter::Sqlite,
              url: "sqlite3:#{db_file}",
              role: :primary
            )
            Grant::ConnectionRegistry.default_database = "sqlite"

            recreate_codegen_parity_tables!
            clear_codegen_parity_tables!

            # Exercise all five multipliers and record normalized SQL + loaded snapshots.
            ada = CodegenParityAuthor.create!(handle: "eng_ada", display_name: "Ada", author_rank: 7_i16, published_flag: true)
            loaded_ada = CodegenParityAuthor.find!(ada.id!)
            loaded_ada.display_name = "Ada Engine"
            loaded_ada.save!
            CodegenParityArticle.create!(author_id: ada.id!, headline: "Engine Cycle")

            org_populated = CodegenParityOrganization.create!(org_code: "eng_org")
            org_empty = CodegenParityOrganization.create!(org_code: "eng_empty")
            div = CodegenParityDivision.create!(organization_id: org_populated.id!, division_title: "Core")
            team = CodegenParityTeam.create!(division_id: div.id!, team_title: "Query")
            CodegenParityTicket.create!(team_id: team.id!, assigned_author_id: ada.id!, ticket_title: "Engine Ticket")

            tenant_label = ""
            Grant::Tenant.with(42_i64) do
              tenant_item = CodegenParityTenantItem.create!(label: "t42_v1")
              tenant_item.label = "t42_v2"
              tenant_item.save!
              tenant_label = CodegenParityTenantItem.find!(tenant_item.id!).label
            end

            scoped_handles = [] of String
            three_level = [] of Tuple(String, Array(Tuple(String, Array(Tuple(String, Array(String))))))
            captured_events = collect_sql_events do
              Grant.cache do
                scoped_handles = CodegenParityAuthor.published.with_min_rank(5_i16).ordered_by_handle.all.to_a.map(&.handle)
                # Second call hits QueryCache (0 live SQL).
                CodegenParityAuthor.published.with_min_rank(5_i16).ordered_by_handle.all.to_a.size.should eq(1)
              end
              cyc = CodegenParityAuthor.includes(articles: :author).order(:id).all.to_a
              cyc_author = cyc.first.articles.to_a.first.author
              cyc_author.should_not be_nil
              if resolved_cyc_author = cyc_author
                resolved_cyc_author.display_name.should eq("Ada Engine")
              end

              orgs = CodegenParityOrganization.includes(divisions: {teams: :tickets}).order(:id).all.to_a
              orgs.find! { |organization| organization.org_code == org_empty.org_code }.divisions.to_a.should be_empty
              three_level = extract_eager_three_level_snapshot(orgs)
            end

            live_sql = captured_events.reject(&.cached?).map { |event| unquote_sql(event.sql) }
            engine_results[engine_mode] = {live_sql, three_level, scoped_handles, tenant_label}
          end
        ensure
          Grant.settings.sqlite_engine = previous_engine
          Grant::ConnectionRegistry.establish_connection(
            database: "sqlite",
            adapter: Grant::Adapter::Sqlite,
            url: ADAPTER_URL,
            role: :primary
          )
          Grant::ConnectionRegistry.default_database = CURRENT_ADAPTER
          recreate_codegen_parity_tables!
          FileUtils.rm_rf(temp_dir)
        end

        c_sqlite_result = engine_results[:libsqlite3]
        grant_engine_result = engine_results[:grant]
        grant_engine_result[0].should eq(c_sqlite_result[0])
        grant_engine_result[1].should eq(c_sqlite_result[1])
        grant_engine_result[2].should eq(["eng_ada"])
        grant_engine_result[2].should eq(c_sqlite_result[2])
        grant_engine_result[3].should eq("t42_v2")
        grant_engine_result[3].should eq(c_sqlite_result[3])
      end
    end
  {% end %}
end
