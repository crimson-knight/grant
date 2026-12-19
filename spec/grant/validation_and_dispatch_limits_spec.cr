require "../spec_helper"
require "../support/real_sqlite_shards"

private class ExternalMessageLookup < Grant::I18n::Translator
  def translate(locale : String, key : String) : String?
    nil
  end
end

private def message_for(review : Review?) : String?
  message = ->(base : Grant::Base, _options : Grant::Error::Options) { base.class.name }
  Grant::Error.new(:name, :invalid, message: message, base: review).message
end

describe Grant::I18n do
  describe "#store" do
    it "evaluates a message proc with its record" do
      message_for(Review.new).should eq("Review")
    end

    context "at the boundary: one built-in translator and a literal message without a record" do
      it "stores a template and permits a literal without a record" do
        previous = Grant::I18n.translator
        begin
          Grant::I18n.translator = Grant::I18n::DefaultTranslator.new
          Grant::I18n.store("example", "text")
          Grant::I18n.translator.translate("en", "example").should eq("text")
          Grant::Error.new(:name, "literal").message.should eq("literal")
        ensure
          Grant::I18n.translator = previous
        end
      end
    end

    context "just past the boundary: custom translator or proc without a record" do
      it "rejects writes to an external translator" do
        previous = Grant::I18n.translator
        begin
          Grant::I18n.translator = ExternalMessageLookup.new
          expect_raises(ArgumentError, /\AGrant::I18n\.store only works with the default translator; add the key to your own translator\z/) { Grant::I18n.store("example", "text") }
        ensure
          Grant::I18n.translator = previous
        end
      end

      it "requires a record for a computed message" do
        expect_raises(ArgumentError, /\AA Proc message needs the record: add the error through the record's errors collection\z/) { message_for(nil) }
      end
    end
  end
end

describe Grant::Validators do
  describe "#numeric_operand" do
    it "accepts trimmed fractional text" do
      Grant::Validators.numeric_operand("minimum", " 0.5 ").should eq(0.5)
    end

    context "at the boundary: finite numbers" do
      it "preserves both signed integer and float endpoints" do
        Grant::Validators.numeric_operand("minimum", Int64::MIN).should eq(Int64::MIN)
        Grant::Validators.numeric_operand("minimum", Int64::MAX).should eq(Int64::MAX)
        Grant::Validators.numeric_operand("minimum", -Float64::MAX).should eq(-Float64::MAX)
        Grant::Validators.numeric_operand("minimum", Float64::MAX).should eq(Float64::MAX)
      end
    end

    context "just past the boundary: nonfinite, absent or empty" do
      it "identifies each rejected operand" do
        expect_raises(ArgumentError, /\Aminimum must be a number, got nil\z/) { Grant::Validators.numeric_operand("minimum", nil) }
        expect_raises(ArgumentError, /\Aminimum must be a number, got ""\z/) { Grant::Validators.numeric_operand("minimum", "") }
        expect_raises(ArgumentError, /\Aminimum must be a number, got NaN\z/) { Grant::Validators.numeric_operand("minimum", Float64::NAN) }
        expect_raises(ArgumentError, /\Aminimum must be a number, got Infinity\z/) { Grant::Validators.numeric_operand("minimum", Float64::INFINITY) }
        expect_raises(ArgumentError, /\Aminimum must be a number, got -Infinity\z/) { Grant::Validators.numeric_operand("minimum", -Float64::INFINITY) }
      end
    end
  end
end

class RoutedMemo < Grant::Base
  connection "routed_memos"
  table routed_memos
  include Grant::Sharding::Model
  shards_by :tenant_id, strategy: :lookup, lookup: {"1" => :one, "2" => :two}, default_shard: nil
  column id : Int64, primary: true
  column tenant_id : Int64
end

private def build_memo_shards : Grant::Testing::RealSqliteShards
  Grant::Testing::RealSqliteShards.new("routed_memos", [:one, :two], ["CREATE TABLE routed_memos (id INTEGER PRIMARY KEY AUTOINCREMENT, tenant_id INTEGER NOT NULL)"])
end

describe Grant::Sharding::Model do
  describe "#move_to_shard" do
    shards = build_memo_shards
    before_each do
      shards.set_up
      RoutedMemo.create!(tenant_id: 1_i64)
    end
    after_each { shards.tear_down }

    it "infers the source when omitted" do
      record = RoutedMemo.first!
      record.move_to_shard(:one).should eq(record)
    end

    context "at the boundary: both configured destinations" do
      it "moves to the second shard and back using the matching key" do
        record = RoutedMemo.first!
        record.tenant_id = 2_i64
        moved = record.move_to_shard(:two, from_shard: :one)
        moved.current_shard.should eq(:two)
        moved.tenant_id = 1_i64
        moved.move_to_shard(:one, from_shard: :two).current_shard.should eq(:one)
      end
    end

    context "just past the boundary: unregistered shard or mismatched key" do
      it "rejects both unknown directions and a mismatched destination before moving" do
        record = RoutedMemo.first!
        expect_raises(ArgumentError, /\AUnknown target shard other for RoutedMemo\z/) { record.move_to_shard(:other) }
        expect_raises(ArgumentError, /\AUnknown source shard other for RoutedMemo\z/) { record.move_to_shard(:two, from_shard: :other) }
        expect_raises(ArgumentError, /\ACurrent shard key resolves to one; update the shard key for RoutedMemo before moving it to two\z/) { record.move_to_shard(:two) }
        shards.int_values(:one, "SELECT tenant_id FROM routed_memos").should eq([1_i64])
        shards.int_values(:two, "SELECT tenant_id FROM routed_memos").should be_empty
      end
    end
  end
end
