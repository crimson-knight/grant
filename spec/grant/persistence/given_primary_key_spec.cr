require "../../spec_helper"

# A key the caller gives to a new record is stored, whatever else is given
# beside it (#554). An enum value or an association object among the values
# sends them down another path in `set_attributes` than plain column values.

enum GivenKeyStatus
  Open
  Closed
end

{% begin %}
  {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class GivenKeyTicket < Grant::Base
    connection {{ adapter_literal }}
    table given_key_tickets

    enum Priority
      Low
      High
    end

    column id : Int64, primary: true
    column title : String?
    column status : GivenKeyStatus = GivenKeyStatus::Open, converter: Grant::Converters::Enum(GivenKeyStatus, String)
    enum_attribute priority : GivenKeyTicket::Priority = :low
  end

  class GivenKeyNote < Grant::Base
    connection {{ adapter_literal }}
    table given_key_notes

    column id : Int64, primary: true
    belongs_to ticket : GivenKeyTicket, optional: true
  end

  class GivenKeyDocument < Grant::Base
    connection {{ adapter_literal }}
    table given_key_documents

    column id : UUID, primary: true
    column status : GivenKeyStatus = GivenKeyStatus::Open, converter: Grant::Converters::Enum(GivenKeyStatus, String)
  end

  class GivenKeyCountry < Grant::Base
    connection {{ adapter_literal }}
    table given_key_countries

    column code : String, primary: true, auto: false
    column status : GivenKeyStatus = GivenKeyStatus::Open, converter: Grant::Converters::Enum(GivenKeyStatus, String)
  end

  class GivenKeySession < Grant::Base
    include Grant::CompositePrimaryKey

    connection {{ adapter_literal }}
    table given_key_sessions

    column user_id : Int64, primary: true, auto: false
    column session_id : UUID, primary: true
    column status : GivenKeyStatus = GivenKeyStatus::Open, converter: Grant::Converters::Enum(GivenKeyStatus, String)
    composite_primary_key user_id, session_id
  end
{% end %}

private def stored_ticket(id : Int64) : GivenKeyTicket
  GivenKeyTicket.find!(id)
end

describe "a primary key the caller gives" do
  before_each do
    GivenKeyNote.migrator.drop_and_create
    GivenKeyTicket.migrator.drop_and_create
    GivenKeyDocument.migrator.drop_and_create
    GivenKeyCountry.migrator.drop_and_create
    GivenKeySession.migrator.drop_and_create
  end

  describe "#set_attributes" do
    it "stores a given key that is the only argument" do
      GivenKeyTicket.create!(id: 41_i64).id.should eq(41_i64)

      stored_ticket(41_i64).status.should eq(GivenKeyStatus::Open)
    end

    it "stores a given key beside an enum value" do
      ticket = GivenKeyTicket.create!(id: 41_i64, title: "A", status: GivenKeyStatus::Closed)

      ticket.id.should eq(41_i64)
      stored_ticket(41_i64).status.should eq(GivenKeyStatus::Closed)
    end

    it "stores a given key beside an enum given as text" do
      GivenKeyTicket.create!(id: 41_i64, priority: "high").id.should eq(41_i64)
      GivenKeyTicket.create!(id: 52_i64, priority: "high", status: GivenKeyStatus::Closed).id.should eq(52_i64)

      stored_ticket(41_i64).priority.should eq(GivenKeyTicket::Priority::High)
      stored_ticket(52_i64).priority.should eq(GivenKeyTicket::Priority::High)
    end

    it "stores a given key from a Hash with an enum value" do
      GivenKeyTicket.create!({"id" => 41_i64, "status" => GivenKeyStatus::Closed}).id.should eq(41_i64)
      GivenKeyTicket.create({:id => 52_i64, :status => GivenKeyStatus::Closed}).id.should eq(52_i64)
      GivenKeyTicket.create!({"id" => "63", "status" => GivenKeyStatus::Closed}).id.should eq(63_i64)

      GivenKeyTicket.order(:id).map(&.id).should eq([41_i64, 52_i64, 63_i64])
    end

    it "stores a given key through create and through the block forms" do
      GivenKeyTicket.create(id: 41_i64, status: GivenKeyStatus::Closed).id.should eq(41_i64)
      GivenKeyTicket.create(id: 52_i64, status: GivenKeyStatus::Closed) { |ticket| ticket.title = "B" }
      GivenKeyTicket.create!(id: 63_i64, status: GivenKeyStatus::Closed) { |ticket| ticket.title = "C" }

      GivenKeyTicket.order(:id).map(&.id).should eq([41_i64, 52_i64, 63_i64])
    end

    it "stores the given keys of a list of records" do
      GivenKeyTicket.create([{id: 41_i64, status: GivenKeyStatus::Closed}])
      GivenKeyTicket.create!([{id: 52_i64, status: GivenKeyStatus::Closed}])

      GivenKeyTicket.order(:id).map(&.id).should eq([41_i64, 52_i64])
    end

    it "holds a given key on a record built with new" do
      GivenKeyTicket.new(id: 41_i64, status: GivenKeyStatus::Closed).id.should eq(41_i64)
      GivenKeyTicket.new({"id" => 52_i64, "status" => GivenKeyStatus::Closed}).id.should eq(52_i64)
      GivenKeyTicket.new(id: 63_i64, status: GivenKeyStatus::Closed) { }.id.should eq(63_i64)
    end

    it "stores a given key beside an association object" do
      ticket = GivenKeyTicket.create!(id: 41_i64)

      GivenKeyNote.create!(id: 77_i64, ticket: ticket).id.should eq(77_i64)

      GivenKeyNote.find!(77_i64).ticket_id.should eq(41_i64)
    end

    it "hands out a key the caller leaves out, also after a given one" do
      GivenKeyTicket.create!(id: 1000_i64, status: GivenKeyStatus::Closed)

      id = GivenKeyTicket.create!(title: "next", status: GivenKeyStatus::Closed).id!

      id.should_not eq(1000_i64)
      stored_ticket(id).title.should eq("next")
    end

    it "counts on from the highest given key after reset_pk_sequence!" do
      GivenKeyTicket.create!(id: 1000_i64, status: GivenKeyStatus::Closed)

      GivenKeyTicket.adapter.reset_pk_sequence!(GivenKeyTicket.table_name)

      GivenKeyTicket.create!(status: GivenKeyStatus::Closed).id.should eq(1001_i64)
    end

    it "hands out a key for a key given as nil beside an enum value" do
      id = GivenKeyTicket.create!(id: nil, status: GivenKeyStatus::Closed).id!

      stored_ticket(id).status.should eq(GivenKeyStatus::Closed)
    end

    it "refuses a given key that is taken and keeps the stored row" do
      GivenKeyTicket.create!(id: 41_i64, title: "A")

      error = expect_raises(Grant::RecordNotSaved, "Could not process GivenKeyTicket: ") do
        GivenKeyTicket.create!(id: 41_i64, title: "B", status: GivenKeyStatus::Closed)
      end
      error.statement_error.should be_a(Grant::RecordNotUnique)
      GivenKeyTicket.create(id: 41_i64, title: "C", status: GivenKeyStatus::Closed).persisted?.should be_false

      GivenKeyTicket.order(:id).map { |row| {row.id, row.title} }.should eq([{41_i64, "A"}])
    end

    it "refuses a copy of a stored record that keeps its key" do
      original = GivenKeyTicket.create!(id: 41_i64, title: "A")

      error = expect_raises(Grant::RecordNotSaved, "Could not process GivenKeyTicket: ") do
        GivenKeyTicket.create!(original.to_h)
      end

      error.statement_error.should be_a(Grant::RecordNotUnique)
      GivenKeyTicket.count.should eq(1)
    end

    it "leaves the key in a parsed JSON Hash to the database" do
      parsed = JSON.parse(%({"id": 9001, "title": "json"})).as_h.transform_values(&.raw)

      ticket = GivenKeyTicket.create!(parsed)

      ticket.id.should_not eq(9001_i64)
      stored_ticket(ticket.id!).title.should eq("json")
      GivenKeyTicket.new(parsed).id.should be_nil
      GivenKeyTicket.new.assign_attributes(parsed).id.should be_nil
    end

    it "leaves the key in a parsed YAML Hash to the database" do
      parsed = YAML.parse("id: 9001\ntitle: yaml").as_h.to_h { |key, value| {key.as_s, value.raw} }

      ticket = GivenKeyTicket.create!(parsed)

      ticket.id.should_not eq(9001_i64)
      stored_ticket(ticket.id!).title.should eq("yaml")
    end

    it "leaves the key in a form Hash with a nested Hash or a list of them to the database" do
      nested = GivenKeyTicket.create!({"id" => "9001", "title" => "nested", "notes" => {"0" => "x"}})
      listed = GivenKeyTicket.create!({"id" => "9002", "title" => "listed", "notes" => [{"body" => "x"}]})

      nested.id.should_not eq(9001_i64)
      listed.id.should_not eq(9002_i64)
      GivenKeyTicket.order(:id).map(&.title).should eq(["nested", "listed"])
    end

    it "stores the key in a form Hash that is merged with an enum value" do
      form = {"id" => "9001", "title" => "merged"}

      GivenKeyTicket.create!(form.merge({"status" => GivenKeyStatus::Closed})).id.should eq(9001_i64)

      stored_ticket(9001_i64).title.should eq("merged")
    end

    it "leaves the key to the database when the form Hash drops its id before the merge" do
      form = {"id" => "9001", "title" => "dropped"}

      ticket = GivenKeyTicket.create!(form.reject("id").merge({"status" => GivenKeyStatus::Closed}))

      ticket.id.should_not eq(9001_i64)
      stored = stored_ticket(ticket.id!)
      stored.title.should eq("dropped")
      stored.status.should eq(GivenKeyStatus::Closed)
    end

    it "stores a given UUID key beside an enum value" do
      key = UUID.random

      GivenKeyDocument.create!(id: key, status: GivenKeyStatus::Closed).id.should eq(key)

      GivenKeyDocument.find!(key).status.should eq(GivenKeyStatus::Closed)
    end

    it "generates a UUID key the caller leaves out" do
      id = GivenKeyDocument.create!(status: GivenKeyStatus::Closed).id!

      GivenKeyDocument.find!(id).status.should eq(GivenKeyStatus::Closed)
    end

    it "stores a natural key beside an enum value" do
      GivenKeyCountry.create!(code: "NH", status: GivenKeyStatus::Closed)

      GivenKeyCountry.find!("NH").status.should eq(GivenKeyStatus::Closed)
    end

    it "stores both given parts of a composite key beside an enum value" do
      key = UUID.random

      GivenKeySession.create!(user_id: 7_i64, session_id: key, status: GivenKeyStatus::Closed)

      GivenKeySession.find!({7_i64, key}).status.should eq(GivenKeyStatus::Closed)
    end

    it "stores the key that update gives a new record beside an enum value" do
      GivenKeyTicket.new.update(id: 41_i64, status: GivenKeyStatus::Closed).should be_true
      GivenKeyTicket.new.update!(id: 52_i64, status: GivenKeyStatus::Closed).should be_true

      stored_ticket(41_i64).status.should eq(GivenKeyStatus::Closed)
      stored_ticket(52_i64).status.should eq(GivenKeyStatus::Closed)
    end

    it "keeps the key of a saved record that update gets beside an enum value" do
      ticket = GivenKeyTicket.create!(id: 41_i64, title: "A")

      ticket.update(id: 90_i64, title: "B", status: GivenKeyStatus::Closed).should be_true
      ticket.update!(id: 91_i64, status: GivenKeyStatus::Open).should be_true

      ticket.id.should eq(41_i64)
      GivenKeyTicket.order(:id).map { |row| {row.id, row.title} }.should eq([{41_i64, "B"}])
    end

    it "keeps the key of a saved record that assign_attributes gets beside an enum value" do
      ticket = GivenKeyTicket.create!(id: 41_i64)

      ticket.assign_attributes(id: 90_i64, status: GivenKeyStatus::Closed)
      ticket.id.should eq(41_i64)
      ticket.attributes = {"id" => 91_i64, "status" => GivenKeyStatus::Closed}
      ticket.id.should eq(41_i64)
    end

    it "assigns a natural key to a saved record beside an enum value, as before" do
      country = GivenKeyCountry.create!(code: "NH")

      country.assign_attributes(code: "VT", status: GivenKeyStatus::Closed)

      country.code.should eq("VT")
    end

    # Three facts decide: what stands beside the key, the key, and the record.
    # A new record takes the key it is given when the app itself put a value
    # beside it. Parsed data and nil give it none. A saved record keeps its own.
    it "decides the key by these rules for every combination of the three facts" do
      # A Hash of column values alone takes the other overload of set_attributes.
      saved_key = GivenKeyTicket.create!(title: "saved").id!
      list_of_broken_rules = [] of String
      cases = 0_u8

      {% begin %}
        {%
          list_of_neighbors = {
            %(JSON.parse(%({"title": "raw"})).as_h.transform_values(&.raw))                   => false,
            %(JSON.parse(%({"title": "any"})).as_h)                                           => false,
            %(YAML.parse("title: yaml").as_h.to_h { |field, value| {field.as_s, value.raw} }) => false,
            %({"title" => "nested", "notes" => {"0" => "x"}})                                 => false,
            %({"title" => "listed", "notes" => [{"body" => "x"}]})                            => false,
            %({"status" => GivenKeyStatus::Closed})                                           => true,
            %({"title" => "record", "owner" => GivenKeyCountry.new})                          => true,
            %({"title" => "enums", "list" => [GivenKeyStatus::Closed]})                       => true,
          }
        %}
        {% for neighbor, from_the_app in list_of_neighbors %}
          {% for key in ["absent", "nil", "41_i64"] %}
            values = {{ neighbor.id }}{% if key != "absent" %}.merge({"id" => {{ key.id }}}){% end %}
            # The rule reads the types of the Hash; the model has no such columns.
            values = values.reject("notes", "owner", "list")
            fresh = GivenKeyTicket.new
            fresh.assign_attributes(values)
            unless fresh.id == {{ from_the_app && key == "41_i64" ? "41_i64".id : nil }}
              list_of_broken_rules << "a new record takes a key only beside an app's value: #{ {{ neighbor }} }, id {{ key.id }}, got #{fresh.id.inspect}"
            end
            if fresh.errors.any? { |error| error.field == "id" }
              list_of_broken_rules << "a new record has no error on its key: #{ {{ neighbor }} }, id {{ key.id }}, got #{fresh.errors.map(&.to_s)}"
            end
            saved = GivenKeyTicket.find!(saved_key)
            saved.assign_attributes(values)
            unless saved.id == saved_key
              list_of_broken_rules << "a saved record keeps its key: #{ {{ neighbor }} }, id {{ key.id }}, got #{saved.id.inspect}"
            end
            if saved.errors.any? { |error| error.field == "id" }
              list_of_broken_rules << "a saved record has no error on its key: #{ {{ neighbor }} }, id {{ key.id }}, got #{saved.errors.map(&.to_s)}"
            end
            cases += 2_u8
          {% end %}
        {% end %}
      {% end %}

      list_of_broken_rules.should be_empty
      cases.should eq(48_u8)
    end

    context "at the boundary" do
      # On MySQL the driver raises for any negative key (#658).
      if {{ env("CURRENT_ADAPTER") != "mysql" }}
        it "stores the smallest Int64 key beside an enum value" do
          GivenKeyTicket.create!(id: Int64::MIN, status: GivenKeyStatus::Closed).id.should eq(Int64::MIN)

          stored_ticket(Int64::MIN).status.should eq(GivenKeyStatus::Closed)
        end
      end

      it "stores the largest Int64 key beside an enum value" do
        GivenKeyTicket.create!(id: Int64::MAX, status: GivenKeyStatus::Closed).id.should eq(Int64::MAX)

        stored_ticket(Int64::MAX).status.should eq(GivenKeyStatus::Closed)
      end
    end

    context "just past the boundary" do
      it "refuses a key one below the smallest Int64 and stores nothing" do
        error = expect_raises(Grant::RecordInvalid) do
          GivenKeyTicket.create!({"id" => "-9223372036854775809", "status" => GivenKeyStatus::Closed})
        end

        error.message.should eq(%(Validation failed: Id Invalid Int64: "-9223372036854775809"))
        GivenKeyTicket.count.should eq(0)
      end

      it "refuses an empty text as the key and stores nothing" do
        error = expect_raises(Grant::RecordInvalid) do
          GivenKeyTicket.create!({"id" => "", "status" => GivenKeyStatus::Closed})
        end

        error.message.should eq(%(Validation failed: Id Invalid Int64: ""))
        GivenKeyTicket.count.should eq(0)
      end

      it "refuses an Int32 for an Int64 key and stores nothing" do
        expect_raises(Grant::RecordInvalid, "Validation failed: Id Expected id to be Int64 but got ") do
          GivenKeyTicket.create!(id: 41, status: GivenKeyStatus::Closed)
        end

        GivenKeyTicket.count.should eq(0)
      end

      it "refuses a key one past the largest Int64 and stores nothing" do
        error = expect_raises(Grant::RecordInvalid) do
          GivenKeyTicket.create!({"id" => "9223372036854775808", "status" => GivenKeyStatus::Closed})
        end

        error.message.should eq(%(Validation failed: Id Invalid Int64: "9223372036854775808"))
        GivenKeyTicket.count.should eq(0)
      end
    end
  end
end
