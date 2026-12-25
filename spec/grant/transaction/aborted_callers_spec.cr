require "../../spec_helper"
require "./early_exit_note"

# Grant's own code that ends a transaction in which `destroy` returned `false`
# for a refused statement, or in which a caller's block rescued one (#592).
# PostgreSQL has given up the transaction, so its end raises, or an earlier
# statement does, and every write in it is undone. MySQL and SQLite keep the record that stayed and the other writes.

class AbortedCallerChild < Grant::Base
  connection early_exit
  table aborted_caller_children

  column id : Int64, primary: true
  column owner_id : Int64?
  column favorite_of_id : Int64?
  column body : String

  before_destroy :fail_a_statement

  def fail_a_statement : Nil
    AbortedCallerChild.connection.execute("DELETE FROM early_exit_missing")
  end
end

# An `after_destroy` that rescues the error of a refused statement.
module AbortedCallerRescuesAfterDestroy
  macro included
    after_destroy :rescue_a_failed_statement
  end

  def rescue_a_failed_statement : Nil
    self.class.connection.execute("DELETE FROM early_exit_missing")
  rescue Grant::StatementInvalid
  end
end

class AbortedCallerOwner < Grant::Base
  connection early_exit
  table aborted_caller_owners

  column id : Int64, primary: true
  column body : String

  belongs_to :guide, class_name: AbortedCallerChild, foreign_key: guide_id : Int64?, optional: true, autosave: true
  has_one :favorite, class_name: AbortedCallerChild, foreign_key: :favorite_of_id, dependent: :destroy, autosave: true
  has_many :children, class_name: AbortedCallerChild, foreign_key: :owner_id, autosave: true
  accepts_nested_attributes_for children : AbortedCallerChild, allow_destroy: true
  enable_nested_saves

  include AbortedCallerRescuesAfterDestroy
end

# The same table with a scoped association, whose `dependent:` has code of its own.
class AbortedCallerScopedOwner < Grant::Base
  connection early_exit
  table aborted_caller_owners

  column id : Int64, primary: true
  column body : String

  has_many :children, -> { where(body: "scoped") }, class_name: AbortedCallerChild, foreign_key: :owner_id, dependent: :destroy

  include AbortedCallerRescuesAfterDestroy
end

# The same table with a foreign key of two columns: again code of its own.
class AbortedCallerCompositeOwner < Grant::Base
  connection early_exit
  table aborted_caller_owners

  column id : Int64, primary: true
  column body : String

  has_many :children, class_name: AbortedCallerChild, foreign_key: [:owner_id, :body], primary_key: [:id, :body], dependent: :destroy

  include AbortedCallerRescuesAfterDestroy
end

# No `dependent: :destroy`, so `destroy` opens no transaction.
class AbortedCallerPlainOwner < Grant::Base
  connection early_exit
  table aborted_caller_owners

  column id : Int64, primary: true
  column body : String

  include AbortedCallerRescuesAfterDestroy
end

private ABORTS = CURRENT_ADAPTER == "pg"

private def prepare(& : AbortedCallerOwner, AbortedCallerChild ->) : Nil
  EarlyExitDatabase.prepare do
    AbortedCallerChild.migrator.drop_and_create
    AbortedCallerOwner.migrator.drop_and_create
    guide = AbortedCallerChild.create!(body: "stays")
    owner = AbortedCallerOwner.create!(body: "old", guide_id: guide.id)
    guide.update!(owner_id: owner.id, favorite_of_id: owner.id)
    yield AbortedCallerOwner.find!(owner.id), guide
  ensure
    Grant::Transaction.clear_fiber_stack
    %w(aborted_caller_owners aborted_caller_children).each do |table|
      EarlyExitNote.adapter.open(&.exec("DROP TABLE IF EXISTS #{table}"))
    end
  end
end

# Runs the block, whose transaction ends aborted on PostgreSQL.
private def end_by_database(& : ->) : Nil
  ABORTS ? expect_raises(Grant::Transaction::AbortedError) { yield } : yield
  EarlyExitNote.transaction_open?.should be_false
  EarlyExitNote.adapter.active_checkouts.should eq(0)
end

private def rescue_a_failed_statement : Nil
  EarlyExitNote.add("inside")
  expect_raises(Grant::StatementInvalid) { EarlyExitNote.connection.execute("DELETE FROM early_exit_missing") }
end

# The committed bodies: the owner's, then the children's.
private def stored_bodies : Array(String)
  EarlyExitDatabase.stored("aborted_caller_owners") + EarlyExitDatabase.stored("aborted_caller_children")
end

describe "Grant's own transactions after a failed statement in them was rescued" do
  it "raises from a save that destroys a marked has_many record" do
    prepare do |owner, _|
      owner.children.to_a.first.mark_for_destruction
      owner.body = "new"
      end_by_database { owner.save }
      stored_bodies.should eq([ABORTS ? "old" : "new", "stays"])
    end
  end

  it "raises from a save that destroys a marked has_one record" do
    prepare do |owner, _|
      owner.favorite!.mark_for_destruction
      owner.body = "new"
      end_by_database { owner.save }
      stored_bodies.should eq([ABORTS ? "old" : "new", "stays"])
    end
  end

  # The save's own UPDATE follows the refused destroy, so PostgreSQL refuses it
  # too and the save returns false before the end of its transaction.
  it "returns false from a save that destroys a marked belongs_to record" do
    prepare do |owner, child|
      child.mark_for_destruction
      owner.guide = child
      owner.body = "new"
      owner.save.should eq(!ABORTS)
      EarlyExitNote.transaction_open?.should be_false
      stored_bodies.should eq([ABORTS ? "old" : "new", "stays"])
    end
  end

  it "raises from a save whose nested attributes destroy a record" do
    prepare do |owner, child|
      owner.children_attributes = [{"id" => child.id.to_s, "_destroy" => "true"}]
      owner.body = "new"
      end_by_database { owner.save }
      stored_bodies.should eq([ABORTS ? "old" : "new", "stays"])
    end
  end

  it "raises from a has_one writer that destroys the previous record and sets none" do
    prepare do |owner, _|
      end_by_database { owner.favorite = nil }
      stored_bodies.should eq(["old", "stays"])
    end
  end

  # The new record's own savepoint follows the refused destroy.
  {% for call in ["favorite = AbortedCallerChild.new(body: \"next\")", "create_favorite(body: \"next\")", "create_favorite!(body: \"next\")"] %}
    it "raises StatementInvalid on PostgreSQL from the save of the next record: {{ call.split("(").first.id }}" do
      prepare do |owner, _|
        if ABORTS
          expect_raises(Grant::StatementInvalid, "transaction is aborted") { owner.{{ call.id }} }
        else
          owner.{{ call.id }}
        end
        EarlyExitNote.transaction_open?.should be_false
        stored_bodies.should eq(ABORTS ? ["old", "stays"] : ["old", "stays", "next"])
      end
    end
  {% end %}

  {% for model in [AbortedCallerOwner, AbortedCallerScopedOwner, AbortedCallerCompositeOwner] %}
    it "raises from the destroy of a record with dependent: :destroy whose callback rescued: {{ model }}" do
      prepare do |_, _|
        record = {{ model }}.create!(body: "alone")
        end_by_database { record.destroy.should be_true }
        stored_bodies.should eq(ABORTS ? ["old", "alone", "stays"] : ["old", "stays"])
      end
    end
  {% end %}

  it "returns true from the destroy of a record without dependent: whose callback rescued" do
    prepare do |_, _|
      AbortedCallerPlainOwner.create!(body: "alone").destroy.should be_true
      stored_bodies.should eq(["old", "stays"])
    end
  end

  it "raises from a seed and leaves it unrecorded" do
    EarlyExitDatabase.prepare do
      adapter = EarlyExitNote.adapter
      end_by_database { Grant::Seeds.load_once("aborted", adapter) { rescue_a_failed_statement } }
      Grant::Seeds.applied?("aborted", adapter).should eq(!ABORTS)
      EarlyExitDatabase.stored.should eq(ABORTS ? [] of String : ["inside"])
    ensure
      EarlyExitNote.adapter.open(&.exec("DROP TABLE IF EXISTS #{Grant::Seeds::TABLE}"))
    end
  end

  it "raises from the transaction of a migration" do
    EarlyExitDatabase.prepare do
      statements = Grant::Schema::AdapterStatements.new(EarlyExitNote.adapter)
      end_by_database { statements.transaction { rescue_a_failed_statement } }
      EarlyExitDatabase.stored.should eq(ABORTS ? [] of String : ["inside"])
    end
  end

  it "raises from Grant.connection(...).transaction" do
    EarlyExitDatabase.prepare do
      end_by_database { Grant.connection("early_exit").transaction { rescue_a_failed_statement } }
      EarlyExitDatabase.stored.should eq(ABORTS ? [] of String : ["inside"])
    end
  end
end
