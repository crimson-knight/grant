require "../../spec_helper"
require "../../../src/grant/encryption"
require "../../../src/grant/encryption/migration_helpers"

class MigEncTransparent < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table mig_enc_transparents

  column id : Int64, primary: true
  column name : String?
  encrypts ssn : String, deterministic: true
end

class MigEncLegacy < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table mig_enc_legacies

  column id : Int64, primary: true
  column name : String?
  encrypts :ssn
end

# Ends a batch walk that never reaches its last row: the helpers quote the key
# for each batch, and a walk over four rows needs far fewer than 2,000 names.
module MigEncStepLimit
  macro included
    class_property names_left = 2_000_u16

    def self.quote(name : String) : String
      raise "the batch walk repeats its rows" if names_left.zero?
      self.names_left -= 1
      super
    end
  end
end

class MigEncDecimalKey < Grant::Base
  include MigEncStepLimit

  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table mig_enc_decimal_keys

  column code : Grant::Decimal128, primary: true, precision: 12, scale: 2, auto: false
  encrypts ssn : String, deterministic: true
end

# SQLite keeps this key as text, the one above as whole hundredths.
class MigEncWideDecimalKey < Grant::Base
  include MigEncStepLimit

  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table mig_enc_wide_decimal_keys

  column code : Grant::Decimal128, primary: true, precision: 30, scale: 2, auto: false
  encrypts ssn : String, deterministic: true
end

MIG_ENC_DECIMAL_CODES = ["-3.75", "1.50", "2.25", "10.00"]

# A table of *model* with one plaintext row for each of `MIG_ENC_DECIMAL_CODES`.
def mig_enc_with_decimal_keys(model : Grant::Base.class, precision : UInt8, & : ->) : Nil
  type, stored = "DECIMAL(#{precision}, 2)", MIG_ENC_DECIMAL_CODES
  if CURRENT_ADAPTER == "sqlite"
    type = precision <= 18 ? "INTEGER" : "TEXT"
    stored = precision <= 18 ? stored.map(&.delete('.')) : stored.map { |code| "'#{code}'" }
  end
  mig_enc_exec("DROP TABLE IF EXISTS #{model.table_name}")
  mig_enc_exec("CREATE TABLE #{model.table_name} (code #{type} PRIMARY KEY, ssn VARCHAR(255))")
  stored.each_with_index { |code, index| mig_enc_exec("INSERT INTO #{model.table_name} VALUES (#{code}, 'ssn #{MIG_ENC_DECIMAL_CODES[index]}')") }
  model.names_left = 2_000_u16 if model.responds_to?(:names_left=)
  yield
ensure
  mig_enc_exec("DROP TABLE IF EXISTS #{model.table_name}")
end

def mig_enc_reset
  MigEncTransparent.migrator.drop_and_create
  MigEncLegacy.migrator.drop_and_create
  MigEncLegacy.adapter.open { |db| db.exec("ALTER TABLE mig_enc_legacies ADD COLUMN ssn TEXT") }
end

def mig_enc_exec(sql : String)
  MigEncTransparent.adapter.open(&.exec(sql))
end

def mig_enc_raw(table : String, column : String) : Array(String?)
  values = [] of String?
  MigEncTransparent.adapter.open do |db|
    db.query("SELECT #{column} FROM #{table} ORDER BY id") { |rs| rs.each { values << rs.read(String?) } }
  end
  values
end

def mig_enc_capture(& : ->) : Array(String)
  statements = [] of String
  handler = ->(event : Grant::Events::SQL) { statements << event.sql; nil }
  Grant::Notifications.subscribed(Grant::Events::SQL, handler) { yield }
  statements
end

# The batch SELECTs of a helper run (not the COUNT taken first).
def mig_enc_batch_selects(entries : Array(String)) : Array(String)
  entries.select { |entry| entry.includes?("SELECT") && entry.includes?("ORDER BY") && !entry.includes?("COUNT") }
end

describe Grant::Encryption::MigrationHelpers do
  after_all do
    Grant::Encryption::KeyProvider.primary_key = nil
    Grant::Encryption::KeyProvider.deterministic_key = nil
    Grant::Encryption::KeyProvider.key_derivation_salt = Grant::Encryption::KeyProvider::DEFAULT_SALT
  end

  helpers = Grant::Encryption::MigrationHelpers

  before_all do
    Grant::Encryption.configure do |config|
      config.primary_key = Base64.strict_encode("test_primary_key_32_bytes_long!!".to_slice)
      config.deterministic_key = Base64.strict_encode("test_determ_key_32_bytes_long!!!".to_slice)
      config.key_derivation_salt = "migration-helpers-salt"
    end
  end

  before_each { mig_enc_reset }

  describe ".encrypt_column" do
    it "encrypts plaintext in place for a transparent attribute, in keyset batches" do
      25.times { |i| mig_enc_exec("INSERT INTO mig_enc_transparents (name, ssn) VALUES ('n#{i}', '000-00-#{1000 + i}')") }
      mig_enc_exec("INSERT INTO mig_enc_transparents (name, ssn) VALUES ('nil ssn', NULL)")

      entries = mig_enc_capture { helpers.encrypt_column(MigEncTransparent, :ssn, batch_size: 7, progress: false).should eq(26) }

      raw = mig_enc_raw("mig_enc_transparents", "ssn")
      raw.compact.size.should eq(25)
      raw.compact.each(&.should_not(start_with("000-00-")))
      MigEncTransparent.order(id: :asc).select.compact_map(&.ssn).first.should eq("000-00-1000")
      MigEncTransparent.where(ssn: "000-00-1005").count.should eq(1)

      selects = entries.select { |entry| entry.includes?("SELECT") && entry.includes?("ORDER BY") && !entry.includes?("COUNT") }
      selects.size.should eq(4) # 26 rows in batches of 7: 7 + 7 + 7 + 5
      entries.none?(&.includes?("OFFSET")).should be_true
      selects[1..].each(&.should(contain("> ")))
      # One bulk UPDATE per batch, not one per row.
      entries.count(&.starts_with?("UPDATE")).should eq(4)
    end

    it "is idempotent: a second run leaves ciphertext untouched" do
      3.times { |i| mig_enc_exec("INSERT INTO mig_enc_transparents (name, ssn) VALUES ('n#{i}', 'plain-#{i}')") }
      helpers.encrypt_column(MigEncTransparent, :ssn, batch_size: 2, progress: false)
      first = mig_enc_raw("mig_enc_transparents", "ssn")
      helpers.encrypt_column(MigEncTransparent, :ssn, batch_size: 2, progress: false)
      mig_enc_raw("mig_enc_transparents", "ssn").should eq(first)
    end

    it "writes ciphertext to <attr>_encrypted from a plaintext source column" do
      4.times { |i| mig_enc_exec("INSERT INTO mig_enc_legacies (name, ssn) VALUES ('n#{i}', 'legacy-#{i}')") }
      helpers.encrypt_column(MigEncLegacy, :ssn, batch_size: 3, progress: false).should eq(4)

      mig_enc_raw("mig_enc_legacies", "ssn_encrypted").compact.each(&.should_not(contain("legacy-")))
      MigEncLegacy.order(id: :asc).select.map(&.ssn).should eq(["legacy-0", "legacy-1", "legacy-2", "legacy-3"])
    end

    it "rejects attributes that are not encrypted" do
      expect_raises(ArgumentError) { helpers.encrypt_column(MigEncLegacy, :name, progress: false) }
    end
  end

  describe ".decrypt_column" do
    it "restores plaintext in the same column for a transparent attribute and skips plaintext rows" do
      3.times { |i| MigEncTransparent.create!(name: "n#{i}", ssn: "secret-#{i}") }
      mig_enc_exec("INSERT INTO mig_enc_transparents (name, ssn) VALUES ('already plain', 'plain-row')")

      helpers.decrypt_column(MigEncTransparent, :ssn, batch_size: 2, progress: false).should eq(3)
      mig_enc_raw("mig_enc_transparents", "ssn").should eq(["secret-0", "secret-1", "secret-2", "plain-row"])
      helpers.decrypt_column(MigEncTransparent, :ssn, batch_size: 2, progress: false).should eq(0)
    end

    it "writes plaintext to a target column for the <attr>_encrypted form" do
      2.times { |i| MigEncLegacy.create!(name: "n#{i}", ssn: "kept-#{i}") }
      helpers.decrypt_column(MigEncLegacy, :ssn, target_column: :ssn, batch_size: 1, progress: false).should eq(2)
      mig_enc_raw("mig_enc_legacies", "ssn").should eq(["kept-0", "kept-1"])
    end
  end

  describe "batch_size" do
    old_primary = Base64.strict_encode("old_primary_key_32_bytes_long!!!".to_slice)
    old_determ = Base64.strict_encode("old_determ_key_32_bytes_long!!!!".to_slice)

    {% for shape in [{"MigEncDecimalKey", 12}, {"MigEncWideDecimalKey", 30}] %}
      {% model = shape[0].id %}
      {1, 2, 3, 4, Int32::MAX}.each do |size|
        it "encrypts, rotates and decrypts every row of a table with a DECIMAL({{ shape[1] }}, 2) key in batches of #{size}" do
          mig_enc_with_decimal_keys({{ model }}, {{ shape[1] }}_u8) do
            expected = MIG_ENC_DECIMAL_CODES.map { |code| {code, "ssn #{code}"} }.sort!
            read_rows = -> { {{ model }}.all.to_a.map { |row| {row.code.to_s, row.ssn.to_s} }.sort! }

            Grant::Encryption.with_context(primary_key: old_primary, deterministic_key: old_determ) do
              helpers.encrypt_column({{ model }}, :ssn, batch_size: size, progress: false).should eq(4)
              read_rows.call.should eq(expected)
            end
            helpers.rotate_encryption({{ model }}, :ssn, old_keys: {primary: old_primary, deterministic: old_determ}, batch_size: size, progress: false).should eq(4)
            read_rows.call.should eq(expected)
            helpers.decrypt_column({{ model }}, :ssn, batch_size: size, progress: false).should eq(4)
            plain = [] of String
            {{ model }}.adapter.open { |db| db.query("SELECT ssn FROM #{{{ model }}.table_name}") { |rows| rows.each { plain << rows.read(String) } } }
            plain.sort!.should eq(expected.map(&.last))
          end
        end
      end
    {% end %}

    it "encrypts five rows in batches of 2" do
      5.times { |row_number| mig_enc_exec("INSERT INTO mig_enc_transparents (name, ssn) VALUES ('n#{row_number}', '000-00-#{1000 + row_number}')") }

      helpers.encrypt_column(MigEncTransparent, :ssn, batch_size: 2, progress: false).should eq(5)
      MigEncTransparent.order(id: :asc).select.compact_map(&.ssn).size.should eq(5)
    end

    context "at the boundary: 1 and Int32::MAX (the Int32 type limit, so no larger value exists)" do
      it "encrypts every row one batch of 1 at a time" do
        2.times { |row_number| mig_enc_exec("INSERT INTO mig_enc_transparents (name, ssn) VALUES ('n#{row_number}', '000-00-#{1000 + row_number}')") }

        entries = mig_enc_capture { helpers.encrypt_column(MigEncTransparent, :ssn, batch_size: 1, progress: false).should eq(2) }
        mig_enc_raw("mig_enc_transparents", "ssn").compact.each(&.should_not(start_with("000-00-")))
        MigEncTransparent.order(id: :asc).select.compact_map(&.ssn).should eq(["000-00-1000", "000-00-1001"])
        mig_enc_batch_selects(entries).size.should eq(3) # 1 + 1, then an empty batch ends the loop
      end

      it "reads every row in one batch with Int32::MAX" do
        3.times { |row_number| mig_enc_exec("INSERT INTO mig_enc_transparents (name, ssn) VALUES ('n#{row_number}', '000-00-#{1000 + row_number}')") }

        entries = mig_enc_capture { helpers.encrypt_column(MigEncTransparent, :ssn, batch_size: Int32::MAX, progress: false).should eq(3) }
        mig_enc_raw("mig_enc_transparents", "ssn").compact.each(&.should_not(start_with("000-00-")))
        MigEncTransparent.order(id: :asc).select.compact_map(&.ssn).should eq(["000-00-1000", "000-00-1001", "000-00-1002"])
        mig_enc_batch_selects(entries).size.should eq(1)
        entries.count(&.starts_with?("UPDATE")).should eq(1)
      end

      it "decrypts every row with a batch of 1 and with Int32::MAX" do
        {1, Int32::MAX}.each do |size|
          mig_enc_reset
          2.times { |row_number| MigEncTransparent.create!(name: "n#{row_number}", ssn: "secret-#{row_number}") }

          entries = mig_enc_capture { helpers.decrypt_column(MigEncTransparent, :ssn, batch_size: size, progress: false).should eq(2) }
          mig_enc_raw("mig_enc_transparents", "ssn").should eq(["secret-0", "secret-1"])
          mig_enc_batch_selects(entries).size.should eq(size == 1 ? 3 : 1)
        end
      end

      it "rotates every row with a batch of 1 and with Int32::MAX" do
        {1, Int32::MAX}.each do |size|
          mig_enc_reset
          Grant::Encryption.with_context(primary_key: old_primary, deterministic_key: old_determ) do
            2.times { |row_number| MigEncTransparent.create!(name: "n#{row_number}", ssn: "rot-#{row_number}") }
          end

          entries = mig_enc_capture do
            helpers.rotate_encryption(MigEncTransparent, :ssn, old_keys: {primary: old_primary, deterministic: old_determ}, batch_size: size, progress: false).should eq(2)
          end
          MigEncTransparent.order(id: :asc).select.map(&.ssn).should eq(["rot-0", "rot-1"])
          mig_enc_batch_selects(entries).size.should eq(size == 1 ? 3 : 1)
        end
      end

      it "returns 0 and writes nothing for an empty table, for each helper" do
        old_keys = {primary: old_primary, deterministic: old_determ}
        {1, Int32::MAX}.each do |size|
          entries = mig_enc_capture do
            helpers.encrypt_column(MigEncTransparent, :ssn, batch_size: size, progress: false).should eq(0)
            helpers.decrypt_column(MigEncTransparent, :ssn, batch_size: size, progress: false).should eq(0)
            helpers.rotate_encryption(MigEncTransparent, :ssn, old_keys: old_keys, batch_size: size, progress: false).should eq(0)
          end
          entries.none?(&.starts_with?("UPDATE")).should be_true
        end
        mig_enc_raw("mig_enc_transparents", "ssn").should be_empty
      end
    end

    context "just past the boundary: 0, -1 and Int32::MIN" do
      it "refuses each before reading any row, for each helper, and leaves the rows as they were" do
        mig_enc_exec("INSERT INTO mig_enc_transparents (name, ssn) VALUES ('n', '000-00-1000')")
        old_keys = {primary: old_primary, deterministic: nil}

        {0, -1, Int32::MIN}.each do |size|
          entries = mig_enc_capture do
            expect_raises(ArgumentError, /\Abatch_size must be positive\z/) do
              helpers.encrypt_column(MigEncTransparent, :ssn, batch_size: size, progress: false)
            end
            expect_raises(ArgumentError, /\Abatch_size must be positive\z/) do
              helpers.decrypt_column(MigEncTransparent, :ssn, batch_size: size, progress: false)
            end
            expect_raises(ArgumentError, /\Abatch_size must be positive\z/) do
              helpers.rotate_encryption(MigEncTransparent, :ssn, old_keys: old_keys, batch_size: size, progress: false)
            end
          end
          entries.should be_empty
        end
        mig_enc_raw("mig_enc_transparents", "ssn").should eq(["000-00-1000"])
      end
    end
  end

  describe ".rotate_encryption" do
    it "re-encrypts a transparent attribute written under other keys" do
      old_primary = Base64.strict_encode("old_primary_key_32_bytes_long!!!".to_slice)
      old_determ = Base64.strict_encode("old_determ_key_32_bytes_long!!!!".to_slice)
      Grant::Encryption.with_context(primary_key: old_primary, deterministic_key: old_determ) do
        5.times { |i| MigEncTransparent.create!(name: "n#{i}", ssn: "rot-#{i}") }
      end
      expect_raises(Grant::Encryption::Cipher::DecryptionError) { MigEncTransparent.all.to_a }

      helpers.rotate_encryption(MigEncTransparent, :ssn, old_keys: {primary: old_primary, deterministic: old_determ}, batch_size: 2, progress: false).should eq(5)
      MigEncTransparent.order(id: :asc).select.map(&.ssn).should eq((0...5).map { |i| "rot-#{i}" })
      MigEncTransparent.where(ssn: "rot-3").count.should eq(1)
    end
  end

  describe ".generate_migration" do
    it "describes a transparent column and the data migration" do
      text = helpers.generate_migration(MigEncTransparent, :ssn)
      text.should contain("alter_table :mig_enc_transparents")
      text.should contain("change_column :ssn, :text")
      text.should contain("add_index :ssn")
      text.should contain("Grant::Encryption::MigrationHelpers.encrypt_column(")
      text.should contain("MigEncTransparent")
    end

    it "describes the extra column of the <attr>_encrypted form, without an index when not deterministic" do
      text = helpers.generate_migration(MigEncLegacy, :ssn)
      text.should contain("add_column :ssn_encrypted, :text")
      text.should_not contain("add_index")
      text.should contain("drop_column :ssn")
    end

    it "rejects attributes that are not encrypted" do
      expect_raises(ArgumentError) { helpers.generate_migration(MigEncLegacy, :name) }
    end
  end
end
