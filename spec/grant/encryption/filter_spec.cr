require "../../spec_helper"
require "../../../src/grant/regex"
require "../../../src/grant/encryption"

class FilterEncAccount < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table filter_enc_accounts

  column id : Int64, primary: true
  column name : String?
  column api_token : String?
  encrypts email : String, deterministic: true
  encrypts :legacy_email
end

class FilterEncPlainCard < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table filter_enc_plain_cards

  column id : Int64, primary: true
  column holder : String?
  column pin_code : String?
  filter_attributes :pin_code
end

FilterEncAccount.migrator.drop_and_create
FilterEncPlainCard.migrator.drop_and_create

def filter_enc_capture(& : ->) : String
  backend = Log::MemoryBackend.new
  ::Log.builder.bind("grant.sql", Log::Severity::Debug, backend)
  begin
    yield
  ensure
    ::Log.builder.bind("grant.sql", Log::Severity::None, backend)
  end
  backend.entries.map(&.message).join("\n")
end

# What the log says of *query*, which matches one row and has more values than
# one chunk holds. Texts stay in one statement: on PostgreSQL their list is one
# array, elsewhere the chunks are joined with OR.
private def log_of_one_long_list(query : Grant::Query::Builder(Model)) : String forall Model
  log = filter_enc_capture { query.in_chunks(of: 1_u32).select.size.should eq(1) }
  log.should contain(query.db_type.pg? ? " = ANY($1)" : " OR ")
  log.should contain("[FILTERED]")
  log
end

describe "Grant::Encryption SQL log and inspect filtering" do
  after_all do
    Grant::Encryption::KeyProvider.primary_key = nil
    Grant::Encryption::KeyProvider.deterministic_key = nil
    Grant::Encryption::KeyProvider.key_derivation_salt = Grant::Encryption::KeyProvider::DEFAULT_SALT
  end

  before_all do
    Grant::Encryption.configure do |config|
      config.primary_key = Base64.strict_encode("test_primary_key_32_bytes_long!!".to_slice)
      config.deterministic_key = Base64.strict_encode("test_determ_key_32_bytes_long!!!".to_slice)
      config.key_derivation_salt = "filter-salt"
    end
    FilterEncAccount.migrator.drop_and_create
    FilterEncPlainCard.migrator.drop_and_create
  end

  before_each do
    FilterEncAccount.clear
    Grant.settings.filter_attributes = [] of String | Regex
    Grant::Encryption::LogFilter.track(FilterEncAccount)
  end

  after_all { Grant.settings.filter_attributes = [] of String | Regex }

  it "redacts bound values of encrypted columns in inserts, selects and updates" do
    log = filter_enc_capture do
      Grant::Encryption.without_encryption do
        account = FilterEncAccount.create!(name: "Visible Name", email: "plain-secret@example.com", legacy_email: "legacy-secret")
        FilterEncAccount.where(email: "plain-secret@example.com").select
        account.update!(email: "changed-secret@example.com")
      end
    end

    log.should contain("[FILTERED]")
    log.should_not contain("plain-secret")
    log.should_not contain("changed-secret")
    log.should_not contain("legacy-secret")
    log.should contain("Visible Name")
  end

  it "redacts ciphertext binds of where(email:) too and leaves other columns readable" do
    FilterEncAccount.create!(name: "Ada", email: "ada@example.com")
    ciphertext = FilterEncAccount.email_encrypted_attribute.seal("ada@example.com")

    log = filter_enc_capture do
      FilterEncAccount.where(name: "Ada", email: "ada@example.com").select
      FilterEncAccount.where(email: ["ada@example.com", "bob@example.com"]).select
    end

    log.should_not contain(ciphertext)
    log.should contain("Ada")
    log.should contain("[FILTERED]")
  end

  it "redacts columns matched by Grant.settings.filter_attributes and model filters" do
    Grant.settings.filter_attributes = ["token"] of String | Regex
    log = filter_enc_capture do
      FilterEncAccount.create!(name: "Grace", api_token: "tok-123456")
      FilterEncAccount.where(api_token: "tok-123456").select
    end
    log.should_not contain("tok-123456")
    log.should contain("Grace")
  end

  it "redacts a model's own filter_attributes even without an encrypts declaration" do
    log = filter_enc_capture do
      FilterEncPlainCard.create!(holder: "Grace", pin_code: "pin-987654")
      FilterEncPlainCard.where(pin_code: "pin-987654").select
    end
    log.should_not contain("pin-987654")
    log.should contain("Grace")
  end

  context "with a list too long for one chunk, kept in one statement" do
    it "redacts every value of a column named in filter_attributes" do
      pin_codes = ["pin-111111", "pin-222222"]
      FilterEncPlainCard.create!(holder: "Grace", pin_code: pin_codes.last)

      log = log_of_one_long_list(FilterEncPlainCard.where(pin_code: pin_codes))
      pin_codes.each { |pin_code| log.should_not contain(pin_code) }
    end

    it "redacts every value of an encrypted column, ciphertexts included" do
      emails = ["ada@example.com", "bob@example.com"]
      FilterEncAccount.create!(name: "Ada", email: emails.first)
      ciphertexts = emails.flat_map { |email| FilterEncAccount.email_encrypted_attribute.query_values(email) }

      log = log_of_one_long_list(FilterEncAccount.where(email: emails))
      (emails + ciphertexts).each { |value| log.should_not contain(value) }
    end

    it "redacts every value of an encrypted column inside without_encryption" do
      emails = ["ada@example.com", "bob@example.com"]
      Grant::Encryption.without_encryption do
        FilterEncAccount.create!(name: "Ada", email: emails.first)

        log = log_of_one_long_list(FilterEncAccount.where(email: emails))
        emails.each { |email| log.should_not contain(email) }
      end
    end
  end

  it "precomputes the filtered column set instead of matching per bind" do
    Grant::Encryption::LogFilter.filtered_column?("email").should be_true
    Grant::Encryption::LogFilter.filtered_column?("legacy_email_encrypted").should be_true
    Grant::Encryption::LogFilter.filtered_column?("name").should be_false
  end

  it "returns the binds without reading the statement when no column can be filtered" do
    Grant::Encryption::LogFilter.reset
    begin
      binds = ["secret@example.com"]
      Grant::Encryption::LogFilter.filtering?.should be_false
      Grant::Encryption::LogFilter.redact("SELECT * FROM t WHERE email = ?", binds).should be(binds)

      Grant.settings.filter_attributes = ["email"] of String | Regex
      Grant::Encryption::LogFilter.filtering?.should be_true
      Grant::Encryption::LogFilter.redact("SELECT * FROM t WHERE email = ?", binds).should eq(["[FILTERED]"])
    ensure
      Grant.settings.filter_attributes = [] of String | Regex
      Grant::Encryption::LogFilter.track(FilterEncAccount)
      Grant::Encryption::LogFilter.track(FilterEncPlainCard)
    end
  end

  it "keeps inspect masked for both storage forms" do
    account = FilterEncAccount.new(name: "Ada", email: "ada@example.com", legacy_email: "old@example.com")
    text = account.inspect
    text.should contain("name: \"Ada\"")
    text.should_not contain("ada@example.com")
    text.should_not contain("old@example.com")
    text.should contain("email: [FILTERED]")
    text.should contain("legacy_email_encrypted: [FILTERED]")
  end
end
