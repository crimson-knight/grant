require "../../spec_helper"
require "../../../src/grant/encryption/migration_helpers"

class ProtectedNote < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table protected_notes
  column id : Int64, primary: true
  column label : String?
  encrypts code : String?, deterministic: true
  encrypts detail : String?
end

describe Grant::Encryption do
  before_all { ProtectedNote.migrator.drop_and_create }
  before_each { ProtectedNote.clear }

  describe "#ciphertext_for" do
    it "reads a nil encrypted field" do
      ProtectedNote.new.ciphertext_for(:code).should be_nil
    end

    context "at the boundary: one exact attribute and an empty table" do
      it "processes zero rows when the declared attribute is present" do
        Grant::Encryption::MigrationHelpers.encrypt_column(ProtectedNote, :code, progress: false).should eq(0)
      end

      it "accepts nil, empty text and a prefix one character short" do
        Grant::Encryption::Sealed.guard_plaintext!("code", nil).should be_nil
        Grant::Encryption::Sealed.guard_plaintext!("code", "").should be_nil
        Grant::Encryption::Sealed.guard_plaintext!("code", "\u0000grant-sealed").should be_nil
      end
    end

    context "just past the boundary: absent attributes, new records and the reserved marker" do
      it "rejects an ordinary column and a missing name" do
        expect_raises(ArgumentError, /\AProtectedNote#label is not an encrypted attribute\z/) { ProtectedNote.new.ciphertext_for(:label) }
        expect_raises(ArgumentError, /\AProtectedNote# is not an encrypted attribute\z/) { ProtectedNote.new.ciphertext_for("") }
        expect_raises(ArgumentError, /\AProtectedNote does not have encrypted attribute missing\z/) { Grant::Encryption::MigrationHelpers.encrypt_column(ProtectedNote, :missing, progress: false) }
      end

      it "refuses rewriting an unsaved record" do
        expect_raises(ArgumentError, /\ACannot rewrite encrypted columns of a new record\z/) { ProtectedNote.new.encrypt }
        expect_raises(ArgumentError, /\ACannot rewrite encrypted columns of a new record\z/) { ProtectedNote.new.decrypt }
      end

      it "rejects the exact marker and any suffix" do
        ["\u0000grant-sealed:", "\u0000grant-sealed:x"].each do |value|
          expect_raises(ArgumentError, /\Acode cannot start with the reserved prefix of Grant::Encryption::Sealed\z/) { Grant::Encryption::Sealed.guard_plaintext!("code", value) }
        end
      end
    end
  end

  describe "#query_value" do
    it "renders a deterministic null comparison" do
      ProtectedNote.where(:code, :eq, nil).to_sql.should contain("IS NULL")
    end

    context "at the boundary: equality, inequality and empty inclusion predicates" do
      it "accepts both inequalities and both inclusion operators" do
        ProtectedNote.where(:code, :neq, nil).to_sql.should contain("IS NOT NULL")
        ProtectedNote.where(:code, :ltgt, nil).to_sql.should contain("IS NOT NULL")
        ProtectedNote.where(:code, :in, [] of String).to_sql.should contain("1=0")
        ProtectedNote.where(:code, :nin, [] of String).to_sql.should contain("1=1")
      end
    end

    context "just past the boundary: unsupported operator or non-deterministic field" do
      it "rejects range and pattern comparisons before rendering" do
        expect_raises(ArgumentError, /\AEncrypted field "code" supports only equality and IN comparisons, not :gt\z/) { ProtectedNote.where(:code, :gt, "a").to_sql }
        expect_raises(ArgumentError, /\AEncrypted field "code" supports only equality and IN comparisons, not :like\z/) { ProtectedNote.where(:code, :like, "a").to_sql }
      end

      it "rejects each query entry point for a non-deterministic attribute" do
        attribute = ProtectedNote.detail_encrypted_attribute
        expect_raises(ArgumentError, /\ACannot query non-deterministic encrypted field: detail\z/) { ProtectedNote.where_encrypted(detail: "a") }
        expect_raises(ArgumentError, /\ACannot query non-deterministic encrypted field: detail\z/) { attribute.query_value("a") }
        expect_raises(ArgumentError, /\ACannot query non-deterministic encrypted field: detail\z/) { Grant::Encryption::QueryValue.rewrite(attribute, nil) }
        expect_raises(ArgumentError, /\ACannot query non-deterministic encrypted field: detail\z/) { ProtectedNote.where(:detail, :eq, "a").to_sql }
      end
    end
  end
end

describe Grant::SignedId do
  describe "#signed_id" do
    before_all { Review.migrator.drop_and_create }
    before_each { Review.clear }

    it "accepts no expiry and one future deadline" do
      previous = Grant::Signer.config.secret
      begin
        Grant::SignedId.configure(&.secret=("signed id test fixture"))
        review = Review.create!(name: "one")
        Review.find_signed!(review.signed_id).id.should eq(review.id)
        Review.find_signed!(review.signed_id(expires_in: 60.seconds)).id.should eq(review.id)
        Review.find_signed!(review.signed_id(expires_at: Time.utc + 60.seconds)).id.should eq(review.id)
      ensure
        Grant::SignedId.configure(&.secret=(previous))
      end
    end

    context "at the boundary: one second before or at expiry" do
      it "expires only after the final whole second" do
        payload = Grant::Signer::Payload.from_json(%({"id":"1","purpose":"reviews","expires_at":100}))
        payload.expired?(Time.unix(99)).should be_false
        payload.expired?(Time.unix(100)).should be_false
        payload.expired?(Time.unix(101)).should be_true
      end
    end

    context "just past the boundary: two expiry sources or an empty token" do
      it "rejects conflicting expiry arguments before signing" do
        expect_raises(ArgumentError, /\APass either expires_in or expires_at, not both\z/) { Review.new.signed_id(expires_in: 1.second, expires_at: Time.utc) }
        expect_raises(Grant::InvalidSignedId, /\AInvalid or expired signed id\z/) { Review.find_signed!("") }
      end
    end
  end
end
