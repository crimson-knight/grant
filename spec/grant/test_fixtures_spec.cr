require "../spec_helper"
require "digest/crc32"
require "file_utils"
require "../support/statement_recorder"
require "../../src/grant/test_fixtures"
require "../../src/grant/spec_support/transactional"

{% begin %}
  {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class FxAuthor < Grant::Base
    connection {{ adapter_literal }}
    table fx_authors

    column id : Int64, primary: true
    column email : String
    column admin : Bool?
    column price : Grant::Decimal128?, precision: 12, scale: 2
    column rate : Grant::Decimal128?, precision: 18, scale: 4
    column cost : Grant::Money?, precision: 12, scale: 2, currency: "USD"
    timestamps
  end

  class FxPost < Grant::Base
    connection {{ adapter_literal }}
    table fx_posts

    column id : Int64, primary: true
    column title : String
    belongs_to author : FxAuthor
    timestamps
  end
{% end %}

Grant::TestFixtures.fixtures fx_authors: FxAuthor, fx_posts: FxPost

private FIXTURE_DIR = File.join(Dir.tempdir, "grant_fixtures_spec_#{Process.pid}")

private def write_fixtures
  Dir.mkdir_p(FIXTURE_DIR)
  File.write(File.join(FIXTURE_DIR, "fx_authors.yml"), <<-YAML)
    DEFAULTS: &defaults
      admin: false
    alice:
      <<: *defaults
      email: alice@example.com
      admin: true
    bob:
      <<: *defaults
      email: bob@example.com
    cara:
      email: cara@example.com
      id: 4242
    YAML
  File.write(File.join(FIXTURE_DIR, "fx_posts.yml"), <<-YAML)
    hello:
      title: Hello
      author: alice
    second:
      title: Second
      author: bob
    YAML
end

# Writes *yaml* as the fx_authors fixture file of a fresh directory, yields
# the directory, then removes it.
private def with_author_fixture(yaml : String, & : String ->) : Nil
  directory = File.join(Dir.tempdir, "grant-fixtures-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(directory)
  File.write(File.join(directory, "fx_authors.yml"), yaml)
  begin
    yield directory
  ensure
    FileUtils.rm_rf(directory)
  end
end

describe Grant::TestFixtures do
  before_all do
    FxAuthor.migrator.drop_and_create
    FxPost.migrator.drop_and_create
    write_fixtures
  end

  after_all do
    FxPost.migrator.drop
    FxAuthor.migrator.drop
    Dir.glob(File.join(FIXTURE_DIR, "*")).each { |path| File.delete(path) }
    Dir.delete(FIXTURE_DIR)
  end

  before_each do
    FxPost.clear
    FxAuthor.clear
  end

  describe ".identify" do
    it "hashes the label to a stable id below MAX_ID" do
      Grant::TestFixtures.identify(:alice).should eq(Digest::CRC32.checksum("alice").to_i64 % Grant::TestFixtures::MAX_ID)
      Grant::TestFixtures.identify("alice").should eq(Grant::TestFixtures.identify(:alice))
      Grant::TestFixtures.identify(:alice).should_not eq(Grant::TestFixtures.identify(:bob))
      Grant::TestFixtures.identify("anything at all").should be < Grant::TestFixtures::MAX_ID
    end

    context "at the boundary: 0 and MAX_ID - 1" do
      it "returns 0, the smallest id, for the empty label" do
        Grant::TestFixtures.identify("").should eq(0_i64)
      end

      it "returns MAX_ID - 1, the largest id, for a label whose checksum is 3 * MAX_ID - 1" do
        Digest::CRC32.checksum("edge_5cqq8h").should eq(3_221_225_468_u32)
        Grant::TestFixtures.identify("edge_5cqq8h").should eq(Grant::TestFixtures::MAX_ID - 1)
      end
    end

    context "just past the boundary: checksums at and above MAX_ID" do
      it "wraps a checksum of exactly 2 * MAX_ID to 0, so MAX_ID itself is never returned" do
        Digest::CRC32.checksum("edge_l328k").should eq(2_147_483_646_u32)
        Grant::TestFixtures.identify("edge_l328k").should eq(0_i64)
        Grant::TestFixtures.identify("edge_l328k").should_not eq(Grant::TestFixtures::MAX_ID)
      end

      it "wraps a checksum above MAX_ID back below it" do
        Digest::CRC32.checksum("author_0").should eq(3_507_018_183_u32)
        Grant::TestFixtures.identify("author_0").should eq(3_507_018_183_i64 - 3_i64 * Grant::TestFixtures::MAX_ID)
        Grant::TestFixtures.identify("author_0").should be < Grant::TestFixtures::MAX_ID
      end
    end

    it "derives a stable v5 UUID" do
      Grant::TestFixtures.identify_uuid(:alice).should eq(Grant::TestFixtures.identify_uuid("alice"))
      Grant::TestFixtures.identify_uuid(:alice).version.should eq(UUID::Version::V5)
    end
  end

  describe ".load" do
    {"21.00", "21", "'21.00'"}.each do |written|
      it "stores the amount written as #{written} in decimal and money columns" do
        with_author_fixture("dana:\n  email: dana@example.com\n  price: #{written}\n  rate: #{written}\n  cost: #{written}\n") do |directory|
          Grant::TestFixtures.load(directory, only: ["fx_authors"])
        end
        dana = fx_authors(:dana)
        {dana.price.to_s, dana.rate.to_s, dana.cost.try(&.amount.to_s)}.should eq({"21.00", "21.0000", "21.00"})
        FxAuthor.where(price: "21").ids.should eq([dana.id])
      end
    end

    it "inserts the labeled rows with hashed ids and fills the timestamps" do
      Grant::TestFixtures.load(FIXTURE_DIR)

      FxAuthor.count.should eq(3)
      alice = FxAuthor.find!(Grant::TestFixtures.identify(:alice))
      alice.email.should eq("alice@example.com")
      alice.admin.should be_true
      alice.created_at.should_not be_nil
      alice.updated_at.should_not be_nil
      FxAuthor.find!(Grant::TestFixtures.identify(:bob)).admin.should be_false
    end

    it "keeps an explicit id" do
      Grant::TestFixtures.load(FIXTURE_DIR)

      FxAuthor.find!(4242).email.should eq("cara@example.com")
      FxAuthor.find(Grant::TestFixtures.identify(:cara)).should be_nil
    end

    it "resolves a belongs_to label to the foreign key" do
      Grant::TestFixtures.load(FIXTURE_DIR)

      FxPost.find!(Grant::TestFixtures.identify(:hello)).author_id.should eq(Grant::TestFixtures.identify(:alice))
      FxPost.find!(Grant::TestFixtures.identify(:second)).author_id.should eq(Grant::TestFixtures.identify(:bob))
    end

    it "runs one bulk INSERT per table" do
      statements = StatementRecorder.statements { Grant::TestFixtures.load(FIXTURE_DIR) }

      StatementRecorder.count(statements, "INSERT INTO", "fx_authors").should eq(1)
      StatementRecorder.count(statements, "INSERT INTO", "fx_posts").should eq(1)
      authors_insert = statements.find! { |sql| sql.starts_with?("INSERT INTO") && sql.includes?("fx_authors") }
      authors_insert.scan(/\(\s*[$?]/).size.should eq(3)
    end

    it "replaces existing rows so a second load leaves the same data" do
      FxAuthor.create!(email: "stale@example.com")

      Grant::TestFixtures.load(FIXTURE_DIR)
      Grant::TestFixtures.load(FIXTURE_DIR)

      FxAuthor.count.should eq(3)
      FxAuthor.where(email: "stale@example.com").count.should eq(0)
    end

    it "loads only the named sets" do
      Grant::TestFixtures.load(FIXTURE_DIR, only: ["fx_authors"])

      FxAuthor.count.should eq(3)
      FxPost.count.should eq(0)
    end

    # The labels of one fixture file.
    it "loads three labels with distinct ids" do
      Grant::TestFixtures.load(FIXTURE_DIR, only: ["fx_authors"])
      FxAuthor.count.should eq(3)
    end

    context "at the boundary: an empty file, a DEFAULTS-only file and one label" do
      it "loads no rows from an empty file or from DEFAULTS alone, replacing what the table held" do
        {"", "DEFAULTS:\n  admin: false\n"}.each do |yaml|
          FxAuthor.create!(email: "stale@example.com")
          with_author_fixture(yaml) { |directory| Grant::TestFixtures.load(directory, only: ["fx_authors"]) }
          FxAuthor.count.should eq(0)
        end
      end

      it "loads a single label" do
        with_author_fixture("solo:\n  email: solo@example.com\n") do |directory|
          Grant::TestFixtures.load(directory, only: ["fx_authors"])
        end
        FxAuthor.find!(Grant::TestFixtures.identify(:solo)).email.should eq("solo@example.com")
        FxAuthor.count.should eq(1)
      end
    end

    context "no upper bound: rows are inserted in bind-sized batches" do
      it "loads 250 labels" do
        yaml = String.build do |io|
          250.times { |index| io << "author_" << index << ":\n  email: a" << index << "@example.com\n" }
        end
        with_author_fixture(yaml) { |directory| Grant::TestFixtures.load(directory, only: ["fx_authors"]) }
        FxAuthor.count.should eq(250)
      end
    end

    context "just past the boundary: two rows with one id, and malformed files" do
      it "refuses two labels that hash to the same id, keeping the rows already loaded" do
        FxAuthor.create!(email: "kept@example.com")
        # CRC32 of both labels is 940852129 modulo MAX_ID.
        yaml = "fx4f96708e2d2e:\n  email: first@example.com\nfxec31e708be71:\n  email: second@example.com\n"
        Grant::TestFixtures.identify("fx4f96708e2d2e").should eq(Grant::TestFixtures.identify("fxec31e708be71"))
        with_author_fixture(yaml) do |directory|
          expect_raises(Grant::TestFixtures::Error, /: fixtures fx4f96708e2d2e and fxec31e708be71 hash to the same id 940852129\z/) do
            Grant::TestFixtures.load(directory, only: ["fx_authors"])
          end
        end
        FxAuthor.pluck(:email).should eq(["kept@example.com"])
      end

      it "refuses two explicit ids that match, and an explicit id that matches another label's hash" do
        solo = Grant::TestFixtures.identify(:solo)
        {
          "one:\n  id: 7\n  email: a@example.com\ntwo:\n  id: 7\n  email: b@example.com\n" => /: fixtures one and two hash to the same id 7\z/,
          "solo:\n  email: a@example.com\ntwin:\n  id: #{solo}\n  email: b@example.com\n"  => /: fixtures solo and twin hash to the same id #{solo}\z/,
        }.each do |yaml, message|
          with_author_fixture(yaml) do |directory|
            expect_raises(Grant::TestFixtures::Error, message) { Grant::TestFixtures.load(directory, only: ["fx_authors"]) }
          end
        end
      end

      it "refuses an id that is not an Int64 or a UUID, keeping the rows already loaded (#333)" do
        FxAuthor.create!(email: "kept@example.com")
        {"abc" => %("abc"), "1.5" => "1.5", "true" => "true"}.each do |raw, shown|
          with_author_fixture("odd:\n  id: #{raw}\n  email: odd@example.com\n") do |directory|
            expect_raises(Grant::TestFixtures::Error, /: fixture odd has the id #{Regex.escape(shown)}, which is not an Int64 or a UUID\z/) do
              Grant::TestFixtures.load(directory, only: ["fx_authors"])
            end
          end
        end
        FxAuthor.pluck(:email).should eq(["kept@example.com"])
      end

      it "refuses invalid YAML, a list at the root and a row that is not a mapping" do
        {
          "a: [unclosed\n"     => /fx_authors\.yml is not valid YAML: /,
          "- one\n- two\n"     => /fx_authors\.yml must map labels to rows\z/,
          "plain: just text\n" => /fx_authors\.yml: fixture plain must be a mapping\z/,
        }.each do |yaml, message|
          with_author_fixture(yaml) do |directory|
            expect_raises(Grant::TestFixtures::Error, message) { Grant::TestFixtures.load(directory, only: ["fx_authors"]) }
          end
        end
      end
    end

    it "raises Error for a set without a file" do
      expect_raises(Grant::TestFixtures::Error, /not found/) do
        Grant::TestFixtures.load(File.join(FIXTURE_DIR, "nowhere"))
      end
    end
  end

  describe "accessors" do
    it "return the record for a symbol or string label" do
      Grant::TestFixtures.load(FIXTURE_DIR)

      fx_authors(:alice).email.should eq("alice@example.com")
      fx_authors("bob").email.should eq("bob@example.com")
      fx_posts(:hello).author.not_nil!.email.should eq("alice@example.com")
    end

    it "raise RecordNotFound for an undefined label" do
      Grant::TestFixtures.load(FIXTURE_DIR)

      expect_raises(Grant::RecordNotFound) { fx_authors(:nobody) }
    end
  end

  describe "rollback through the test wrapper" do
    it "leaves no rows behind when loaded inside the wrapper" do
      Grant::Spec.within_transaction do
        Grant::TestFixtures.load(FIXTURE_DIR)
        FxAuthor.count.should eq(3)
        fx_authors(:alice).email.should eq("alice@example.com")
      end

      FxAuthor.count.should eq(0)
      FxPost.count.should eq(0)
    end

    it "lets an example change loaded rows without affecting the next one" do
      Grant::TestFixtures.load(FIXTURE_DIR)

      Grant::Spec.within_transaction do
        fx_authors(:alice).update!(email: "changed@example.com")
        FxAuthor.find!(Grant::TestFixtures.identify(:alice)).email.should eq("changed@example.com")
      end

      fx_authors(:alice).email.should eq("alice@example.com")
    end
  end
end
