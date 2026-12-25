require "../spec_helper"
require "../../src/grant/secure_password"

{% begin %}
  {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class SecurePasswordAccount < Grant::Base
    connection {{ adapter_literal }}
    table secure_password_accounts

    column id : Int64, primary: true
    column email : String?
    has_secure_password
  end

  class SecurePasswordBare < Grant::Base
    connection {{ adapter_literal }}
    table secure_password_bares

    column id : Int64, primary: true
    has_secure_password :pin, validations: false, reset_token: false
  end

  class SecurePasswordExpiredToken < Grant::Base
    connection {{ adapter_literal }}
    table secure_password_expired_tokens

    column id : Int64, primary: true
    # A negative lifetime mints tokens that are already expired.
    has_secure_password reset_token_expires_in: -1.minute
  end
{% end %}

describe Grant::SecurePassword do
  before_all do
    Grant.settings.secure_password_cost = 4
    SecurePasswordAccount.migrator.drop_and_create
    SecurePasswordBare.migrator.drop_and_create
    SecurePasswordExpiredToken.migrator.drop_and_create
  end

  before_each do
    ENV["GRANT_SIGNING_SECRET"] = "secure-password-spec-secret"
    SecurePasswordAccount.clear
  end

  after_each { ENV.delete("GRANT_SIGNING_SECRET") }

  it "hashes on password= and stores a bcrypt digest, never the plain text" do
    account = SecurePasswordAccount.new(email: "a@example.com")
    account.password = "s3cret"
    digest = account.password_digest.not_nil!
    digest.should start_with("$2")
    digest.should_not contain("s3cret")
    account.password_confirmation = "s3cret"
    account.save.should be_true
    SecurePasswordAccount.find!(account.id).password_digest.should eq(digest)
    SecurePasswordAccount.find!(account.id).password.should be_nil
  end

  it "produces and accepts standard bcrypt hashes" do
    ours = Grant::SecurePassword.digest("s3cret")
    Crypto::Bcrypt::Password.new(ours).verify("s3cret").should be_true
    Grant::SecurePassword.matches?(Crypto::Bcrypt::Password.create("s3cret", cost: 4).to_s, "s3cret").should be_true
    Grant::SecurePassword.matches?(ours, "S3cret").should be_false
    Grant::SecurePassword.matches?("garbage", "s3cret").should be_false
    full = "a" * 72
    Grant::SecurePassword.matches?(Grant::SecurePassword.digest(full), full).should be_true
    Grant::SecurePassword.matches?(Grant::SecurePassword.digest(full), "a" * 71).should be_false
  end

  it "never matches a malformed or truncated digest" do
    good = Grant::SecurePassword.digest("s3cret")
    Grant::SecurePassword.matches?(good[0, 40], "s3cret").should be_false
    Grant::SecurePassword.matches?("$2a$04$abc", "s3cret").should be_false
    Grant::SecurePassword.matches?("$2a$04$" + "é" * 20, "s3cret").should be_false
    Grant::SecurePassword.matches?(nil, "s3cret").should be_false
    account = SecurePasswordAccount.new
    account.password_digest = "$2a$04$abc"
    account.authenticate("s3cret").should be_nil
  end

  it "reads the bcrypt cost from Grant.settings and rejects an out-of-range cost" do
    Grant::SecurePassword.digest("s3cret").should start_with("$2a$04$")
    expect_raises(ArgumentError, /secure_password_cost/) { Grant.settings.secure_password_cost = 3 }
    Grant.settings.secure_password_cost.should eq(4)
  end

  it "requires a password on a new record" do
    account = SecurePasswordAccount.new(email: "a@example.com")
    account.valid?.should be_false
    account.errors[:password].should contain("can't be blank")
  end

  it "ignores an empty string and clears the digest on nil" do
    account = SecurePasswordAccount.new
    account.password = "abc"
    digest = account.password_digest
    account.password = ""
    account.password_digest.should eq(digest)
    account.password = nil
    account.password_digest.should be_nil
  end

  it "validates confirmation only when assigned" do
    account = SecurePasswordAccount.new
    account.password = "s3cret"
    account.valid?.should be_true
    account.password_confirmation = "other"
    account.valid?.should be_false
    account.errors[:password_confirmation].should_not be_empty
    account.password_confirmation = "s3cret"
    account.valid?.should be_true
  end

  it "rejects passwords over 72 bytes and accepts exactly 72" do
    account = SecurePasswordAccount.new
    account.password = "a" * 73
    account.valid?.should be_false
    account.errors[:password].first.should contain("too long")
    account.password = "a" * 72
    account.valid?.should be_true
  end

  it "clears the old digest when an over-long password is assigned" do
    bare = SecurePasswordBare.new
    bare.pin = "1234"
    bare.save.should be_true
    bare.pin = "9" * 73
    bare.pin_digest.should be_nil
    bare.save.should be_true
    SecurePasswordBare.find!(bare.id).authenticate_pin("1234").should be_nil
  end

  it "assigns password, confirmation and challenge through mass assignment" do
    SecurePasswordAccount.new(password: "s3cret", password_confirmation: "other").valid?.should be_false
    account = SecurePasswordAccount.create(email: "a@example.com", password: "s3cret", password_confirmation: "s3cret")
    account.persisted?.should be_true
    found = SecurePasswordAccount.find!(account.id)
    found.set_attributes({"password" => "next-pass", "password_challenge" => "wrong"} of String | Symbol => String)
    found.valid?.should be_false
    found.errors[:password_challenge].should_not be_empty
  end

  it "skips the confirmation check when no new password was assigned" do
    account = SecurePasswordAccount.create(email: "a@example.com", password: "s3cret")
    found = SecurePasswordAccount.find!(account.id)
    found.password_confirmation = "anything"
    found.valid?.should be_true
  end

  it "does not require a password on update" do
    account = SecurePasswordAccount.create(email: "a@example.com", password: "s3cret")
    found = SecurePasswordAccount.find!(account.id)
    found.email = "b@example.com"
    found.save.should be_true
  end

  it "authenticates with authenticate and authenticate_password" do
    account = SecurePasswordAccount.new
    account.password = "s3cret"
    account.save
    account.authenticate("s3cret").should eq(account)
    account.authenticate_password("s3cret").should eq(account)
    account.authenticate("wrong").should be_nil
    account.authenticate("").should be_nil
    account.authenticate("a" * 100).should be_nil
    SecurePasswordAccount.new.authenticate("x").should be_nil
  end

  it "checks password_challenge against the digest before the change" do
    account = SecurePasswordAccount.new
    account.password = "old-pass"
    account.save.should be_true
    found = SecurePasswordAccount.find!(account.id)
    found.password = "new-pass"
    found.password_challenge = "wrong"
    found.valid?.should be_false
    found.errors[:password_challenge].should_not be_empty
    found.password_challenge = "old-pass"
    found.valid?.should be_true
    found.save.should be_true
    found.authenticate("new-pass").should eq(found)
  end

  it "supports a named attribute without validations or reset token" do
    bare = SecurePasswordBare.new
    bare.pin = "1234"
    bare.save.should be_true
    bare.authenticate_pin("1234").should eq(bare)
    bare.authenticate_pin("9999").should be_nil
    bare.responds_to?(:authenticate).should be_false
  end

  describe ".digest" do
    it "hashes a typical password so that matches? accepts it and refuses another" do
      digest = Grant::SecurePassword.digest("correct horse")
      Grant::SecurePassword.matches?(digest, "correct horse").should be_true
      Grant::SecurePassword.matches?(digest, "wrong horse").should be_false
    end

    context "at the boundary: 1 and 72 bytes" do
      it "hashes a one-byte password" do
        Grant::SecurePassword.matches?(Grant::SecurePassword.digest("a"), "a").should be_true
      end

      it "hashes 72 bytes, counting bytes rather than characters" do
        at_edge = "é" * 36
        at_edge.bytesize.should eq(72)
        Grant::SecurePassword.matches?(Grant::SecurePassword.digest(at_edge), at_edge).should be_true
      end
    end

    context "just past the boundary: 0, 73 and 1,048,576 bytes" do
      it "refuses an empty password, 73 bytes and 1 MiB with ArgumentError" do
        one_past = "é" * 36 + "a"
        one_past.bytesize.should eq(73)
        {"", one_past, "p" * 1_048_576}.each do |password|
          expect_raises(ArgumentError, /\Apassword must be 1 to 72 bytes\z/) { Grant::SecurePassword.digest(password) }
        end
      end
    end

    context "bytes as they are: NUL characters and invalid UTF-8" do
      it "hashes a password with a NUL inside it whole, and invalid UTF-8 without an encoding error" do
        with_nul = "a\0b"
        Grant::SecurePassword.matches?(Grant::SecurePassword.digest(with_nul), with_nul).should be_true
        Grant::SecurePassword.matches?(Grant::SecurePassword.digest(with_nul), "a").should be_false
        invalid = String.new(Bytes[0xff_u8, 0xfe_u8])
        Grant::SecurePassword.matches?(Grant::SecurePassword.digest(invalid), invalid).should be_true
      end
    end
  end

  describe ".matches?" do
    it "matches the password a digest was made from" do
      Grant::SecurePassword.matches?(Grant::SecurePassword.digest("s3cret"), "s3cret").should be_true
    end

    context "at the boundary: 1 and 72 bytes, a 59-byte and a 60-byte digest" do
      it "matches a one-byte password and a 72-byte one" do
        Grant::SecurePassword.matches?(Grant::SecurePassword.digest("a"), "a").should be_true
        Grant::SecurePassword.matches?(Grant::SecurePassword.digest("b" * 72), "b" * 72).should be_true
      end

      it "matches a 59-byte $2$ digest and 60-byte $2a$, $2b$ and $2y$ digests of the same password" do
        good = Grant::SecurePassword.digest("s3cret")
        good.bytesize.should eq(60)
        body = good[4..]
        shortest = "$2$" + body
        shortest.bytesize.should eq(59)
        {shortest, good, "$2b$" + body, "$2y$" + body}.each do |digest|
          Grant::SecurePassword.matches?(digest, "s3cret").should be_true
        end
      end
    end

    context "just past the boundary: 0 and 73 bytes, a missing or malformed digest" do
      it "never matches an empty password" do
        Grant::SecurePassword.matches?(Grant::SecurePassword.digest("a"), "").should be_false
      end

      it "never matches 73 bytes, even against the digest of their first 72" do
        prefix = "b" * 72
        Grant::SecurePassword.matches?(Grant::SecurePassword.digest(prefix), prefix + "c").should be_false
      end

      it "never matches against a nil, empty or malformed digest" do
        {nil, "", "not a digest"}.each do |digest|
          Grant::SecurePassword.matches?(digest, "s3cret").should be_false
        end
      end

      it "never matches 1 MiB, or 73 bytes of two-byte characters" do
        digest = Grant::SecurePassword.digest("s3cret")
        Grant::SecurePassword.matches?(digest, "p" * 1_048_576).should be_false
        one_past = "é" * 36 + "a"
        one_past.bytesize.should eq(73)
        Grant::SecurePassword.matches?(Grant::SecurePassword.digest("é" * 36), one_past).should be_false
      end

      it "never matches a digest of 58 bytes, a $2a$ digest cut to 59 bytes or grown to 61" do
        good = Grant::SecurePassword.digest("s3cret")
        {("$2$" + good[4..])[0, 58], good[0, 59], good + "a"}.each do |digest|
          Grant::SecurePassword.matches?(digest, "s3cret").should be_false
        end
      end

      it "never matches a well-shaped digest with cost 00, 03, 32 or 99, or version $2x$" do
        good = Grant::SecurePassword.digest("s3cret")
        bad = ["00", "03", "32", "99"].map { |cost| "$2a$#{cost}$" + good[7..] }
        bad << "$2x$" + good[4..]
        bad.each do |digest|
          digest.bytesize.should eq(60)
          Grant::TextMatching.bcrypt_digest?(digest).should be_true
          Grant::SecurePassword.matches?(digest, "s3cret").should be_false
        end
      end

      it "never matches a 1 MiB digest or a 60-character digest that is not ASCII" do
        Grant::SecurePassword.matches?("$" * 1_048_576, "s3cret").should be_false
        Grant::SecurePassword.matches?("$2a$04$" + "é" * 53, "s3cret").should be_false
      end
    end
  end

  describe "Grant.settings.secure_password_cost=" do
    it "keeps a typical cost of 12" do
      Grant.settings.secure_password_cost = 12
      Grant.settings.secure_password_cost.should eq(12)
    ensure
      Grant.settings.secure_password_cost = 4
    end

    context "at the boundary: 4 and 31 (Crypto::Bcrypt::COST_RANGE)" do
      it "keeps 31 and 4" do
        Grant.settings.secure_password_cost = 31
        Grant.settings.secure_password_cost.should eq(31)
        Grant.settings.secure_password_cost = 4
        Grant.settings.secure_password_cost.should eq(4)
      ensure
        Grant.settings.secure_password_cost = 4
      end
    end

    context "just past the boundary: 3, 32, 0, Int32::MIN and Int32::MAX" do
      it "refuses each with its value in the message and keeps the previous cost" do
        Grant.settings.secure_password_cost = 5
        {3, 32, 0, Int32::MIN, Int32::MAX}.each do |cost|
          expect_raises(ArgumentError, /\Asecure_password_cost must be within 4\.\.31 \(got #{cost}\)\z/) do
            Grant.settings.secure_password_cost = cost
          end
          Grant.settings.secure_password_cost.should eq(5)
        end
      ensure
        Grant.settings.secure_password_cost = 4
      end
    end
  end

  describe "length validation" do
    it "accepts a typical password on a new record" do
      typical = "correct horse"
      account = SecurePasswordAccount.new
      account.password = typical
      account.valid?.should be_true
    end

    context "at the boundary: 1 and 72 bytes" do
      it "accepts a one-byte password on a new record" do
        one_byte = "a"
        account = SecurePasswordAccount.new
        account.password = one_byte
        account.valid?.should be_true
      end

      it "accepts 36 two-byte characters, 72 bytes" do
        account = SecurePasswordAccount.new
        account.password = "é" * 36
        account.valid?.should be_true
        account.password_digest.should_not be_nil
      end
    end

    context "just past the boundary: 73 bytes, 1 MiB, nil and an empty string" do
      it "refuses 73 bytes with :too_long and clears the digest set before" do
        account = SecurePasswordAccount.new
        earlier = "s3cret"
        account.password = earlier
        account.password_digest.should_not be_nil
        account.password = "é" * 36 + "a"
        account.password_digest.should be_nil
        account.valid?.should be_false
        account.errors[:password].should eq(["is too long (maximum is 72 bytes)"])
        account.errors.map(&.type).should contain(:too_long)
      end

      it "refuses 1 MiB with :too_long alone, without hashing it, and clears the digest set before" do
        account = SecurePasswordAccount.new
        earlier = "s3cret"
        account.password = earlier
        account.password = "p" * 1_048_576
        account.password_digest.should be_nil
        account.valid?.should be_false
        account.errors[:password].should eq(["is too long (maximum is 72 bytes)"])
        account.errors.map(&.type).should_not contain(:blank)
      end

      it "clears the digest set before on nil, and refuses the record with :blank" do
        account = SecurePasswordAccount.new
        earlier = "s3cret"
        account.password = earlier
        account.password = nil
        account.password_digest.should be_nil
        account.valid?.should be_false
        account.errors[:password].should eq(["can't be blank"])
        account.errors.map(&.type).should contain(:blank)
      end

      it "refuses an empty string on a new record with :blank" do
        account = SecurePasswordAccount.new
        account.password = ""
        account.password_digest.should be_nil
        account.valid?.should be_false
        account.errors[:password].should eq(["can't be blank"])
      end

      it "ignores an empty string, keeping the digest set before" do
        typical = "s3cret"
        account = SecurePasswordAccount.new
        account.password = typical
        digest = account.password_digest
        account.password = ""
        account.password_digest.should eq(digest)
        account.password_digest.should_not be_nil
        account.valid?.should be_true
      end
    end
  end

  describe "reset token" do
    it "finds the record until the password changes" do
      account = SecurePasswordAccount.create(email: "a@example.com", password: "s3cret")
      token = account.password_reset_token
      SecurePasswordAccount.find_by_password_reset_token(token).should eq(account)
      SecurePasswordAccount.find_by_password_reset_token!(token).should eq(account)

      account.password = "changed"
      account.save.should be_true
      SecurePasswordAccount.find_by_password_reset_token(token).should be_nil
      expect_raises(Grant::InvalidToken) { SecurePasswordAccount.find_by_password_reset_token!(token) }
    end

    it "rejects an expired token" do
      record = SecurePasswordExpiredToken.create(password: "s3cret")
      token = record.password_reset_token
      SecurePasswordExpiredToken.find_by_password_reset_token(token).should be_nil
      expect_raises(Grant::InvalidToken) { SecurePasswordExpiredToken.find_by_password_reset_token!(token) }
    end

    it "rejects a forged token" do
      SecurePasswordAccount.find_by_password_reset_token("nope").should be_nil
    end
  end
end
