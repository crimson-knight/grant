require "../spec_helper"

# Boundary specs for the Grant.settings setters that check their value.
private def keeping_settings(&) : Nil
  settings = Grant.settings
  async_pool_size = settings.async_pool_size
  query_cache_max_entries = settings.query_cache_max_entries
  index_hint_mode = settings.index_hint_mode
  writing_role = settings.writing_role
  reading_role = settings.reading_role
  sqlite_engine = settings.sqlite_engine
  begin
    yield
  ensure
    settings.async_pool_size = async_pool_size
    settings.query_cache_max_entries = query_cache_max_entries
    settings.index_hint_mode = index_hint_mode
    settings.writing_role = writing_role
    settings.reading_role = reading_role
    settings.sqlite_engine = sqlite_engine
  end
end

describe Grant::Settings do
  describe "#async_pool_size=" do
    it "keeps a typical size of 8" do
      keeping_settings do
        Grant.settings.async_pool_size = 8
        Grant.settings.async_pool_size.should eq(8)
      end
    end

    context "at the boundary: 1 and Int32::MAX" do
      it "keeps both" do
        keeping_settings do
          Grant.settings.async_pool_size = 1
          Grant.settings.async_pool_size.should eq(1)
          Grant.settings.async_pool_size = Int32::MAX
          Grant.settings.async_pool_size.should eq(Int32::MAX)
        end
      end
    end

    context "just past the boundary: 0, -1 and Int32::MIN" do
      it "refuses each with its value in the message and keeps the previous value" do
        keeping_settings do
          Grant.settings.async_pool_size = 6
          {0, -1, Int32::MIN}.each do |size|
            expect_raises(ArgumentError, /\Aasync_pool_size must be at least 1 \(got #{size}\)\z/) { Grant.settings.async_pool_size = size }
            Grant.settings.async_pool_size.should eq(6)
          end
        end
      end
    end
  end

  describe "#query_cache_max_entries=" do
    it "keeps a typical size of 50" do
      keeping_settings do
        Grant.settings.query_cache_max_entries = 50
        Grant.settings.query_cache_max_entries.should eq(50)
      end
    end

    context "at the boundary: 0 (cache off) and Int32::MAX" do
      it "keeps both" do
        keeping_settings do
          Grant.settings.query_cache_max_entries = 0
          Grant.settings.query_cache_max_entries.should eq(0)
          Grant.settings.query_cache_max_entries = Int32::MAX
          Grant.settings.query_cache_max_entries.should eq(Int32::MAX)
        end
      end
    end

    context "just past the boundary: -1 and Int32::MIN" do
      it "refuses each with its value in the message and keeps the previous value" do
        keeping_settings do
          Grant.settings.query_cache_max_entries = 7
          {-1, Int32::MIN}.each do |size|
            expect_raises(ArgumentError, /\Aquery_cache_max_entries must not be negative \(got #{size}\)\z/) do
              Grant.settings.query_cache_max_entries = size
            end
            Grant.settings.query_cache_max_entries.should eq(7)
          end
        end
      end
    end
  end

  describe "#index_hint_mode=" do
    it "keeps :strict" do
      keeping_settings do
        Grant.settings.index_hint_mode = :strict
        Grant.settings.index_hint_mode.should eq(:strict)
      end
    end

    context "at the boundary: :warn, :strict and :ignore, the only three values" do
      it "keeps each" do
        keeping_settings do
          {:warn, :strict, :ignore}.each do |mode|
            Grant.settings.index_hint_mode = mode
            Grant.settings.index_hint_mode.should eq(mode)
          end
        end
      end
    end

    context "just past the boundary: any other symbol" do
      it "refuses :loud and :WARN with their names in the message and keeps the previous mode" do
        keeping_settings do
          Grant.settings.index_hint_mode = :ignore
          {:loud, :WARN}.each do |mode|
            expect_raises(ArgumentError, /\Aindex_hint_mode must be :warn, :strict, or :ignore \(got #{Regex.escape(mode.inspect)}\)\z/) do
              Grant.settings.index_hint_mode = mode
            end
          end
          Grant.settings.index_hint_mode.should eq(:ignore)
        end
      end
    end
  end

  describe "#sqlite_engine=" do
    it "keeps :libsqlite3, the engine this spec build links" do
      keeping_settings do
        Grant.settings.sqlite_engine = :libsqlite3
        Grant.settings.sqlite_engine.should eq(:libsqlite3)
      end
    end

    context "at the boundary: :libsqlite3 and :grant, the only two values" do
      it "keeps each" do
        keeping_settings do
          Grant.settings.sqlite_engine = :grant
          Grant.settings.sqlite_engine.should eq(:grant)
          Grant.settings.sqlite_engine = :libsqlite3
          Grant.settings.sqlite_engine.should eq(:libsqlite3)
        end
      end
    end

    context "just past the boundary: any other symbol" do
      it "refuses :sqlite4 and :Grant with their names in the message and keeps the previous engine" do
        keeping_settings do
          Grant.settings.sqlite_engine = :libsqlite3
          {:sqlite4, :Grant}.each do |engine|
            expect_raises(ArgumentError, /\Asqlite_engine must be :libsqlite3 or :grant \(got #{Regex.escape(engine.inspect)}\)\z/) do
              Grant.settings.sqlite_engine = engine
            end
          end
          Grant.settings.sqlite_engine.should eq(:libsqlite3)
        end
      end
    end
  end

  describe "#writing_role= and #reading_role=" do
    it "keep :primary and :replica" do
      keeping_settings do
        Grant.settings.writing_role = :primary
        Grant.settings.reading_role = :replica
        Grant.settings.writing_role.should eq(:primary)
        Grant.settings.reading_role.should eq(:replica)
      end
    end

    context "at the boundary: any role but the other one" do
      it "accept swapping the roles one at a time through a third name" do
        keeping_settings do
          Grant.settings.writing_role = :primary
          Grant.settings.reading_role = :replica
          Grant.settings.writing_role = :swap
          Grant.settings.reading_role = :primary
          Grant.settings.writing_role = :replica
          Grant.settings.writing_role.should eq(:replica)
          Grant.settings.reading_role.should eq(:primary)
        end
      end
    end

    context "just past the boundary: the other role" do
      it "refuse it and keep both roles" do
        keeping_settings do
          Grant.settings.writing_role = :primary
          Grant.settings.reading_role = :replica
          expect_raises(ArgumentError, /\Awriting_role must differ from reading_role \(got :replica\)\z/) do
            Grant.settings.writing_role = :replica
          end
          expect_raises(ArgumentError, /\Areading_role must differ from writing_role \(got :primary\)\z/) do
            Grant.settings.reading_role = :primary
          end
          Grant.settings.writing_role.should eq(:primary)
          Grant.settings.reading_role.should eq(:replica)
        end
      end
    end
  end
end
