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

      expect_raises(Grant::RecordNotSaved) do
        GivenKeyTicket.create!(id: 41_i64, title: "B", status: GivenKeyStatus::Closed)
      end
      GivenKeyTicket.create(id: 41_i64, title: "C", status: GivenKeyStatus::Closed).persisted?.should be_false

      GivenKeyTicket.order(:id).map { |row| {row.id, row.title} }.should eq([{41_i64, "A"}])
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

    context "at the boundary" do
      it "stores the largest Int64 key beside an enum value" do
        GivenKeyTicket.create!(id: Int64::MAX, status: GivenKeyStatus::Closed).id.should eq(Int64::MAX)

        stored_ticket(Int64::MAX).status.should eq(GivenKeyStatus::Closed)
      end
    end

    context "just past the boundary" do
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
