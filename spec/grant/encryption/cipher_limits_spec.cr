require "../../spec_helper"

# Boundary specs for the payload sizes Grant::Encryption::Cipher accepts and
# the key sizes Grant::Encryption::KeyProvider accepts.
private module CipherLimits
  KEY = Bytes.new(32) { |index| (index * 7 + 3).to_u8 }

  # A payload of *size* bytes whose header byte is *header*; the rest is zero.
  # `Bytes.new` takes an Int32 size, so *size* converts once here.
  def self.payload(header : UInt8, size : UInt32) : Bytes
    Bytes.new(size.to_i32).tap { |bytes| bytes[0] = header unless bytes.empty? }
  end

  # A version 1 payload of *size* bytes before its HMAC, with a valid HMAC
  # under KEY, so decryption reaches the checks behind the HMAC.
  def self.authenticated_version_1_payload(size : UInt32, header : UInt8 = Grant::Encryption::Cipher::VERSION_1) : Bytes
    body = payload(header, size)
    mac_key = hmac(KEY, "authentication".to_slice)
    tag = hmac(mac_key, body)
    Bytes.new(body.size + tag.size).tap do |bytes|
      body.copy_to(bytes)
      tag.copy_to(bytes + body.size)
    end
  end

  def self.hmac(key : Bytes, message : Bytes) : Bytes
    ::Beryl::Crypto::V1::HMAC(::Beryl::Crypto::V1::SHA256).authenticate(message, key: key)
  end

  # The base64 text of a key of *size* bytes, each byte *fill*.
  def self.encoded_key(size : UInt32, fill : UInt8 = 7_u8) : String
    Base64.strict_encode(Bytes.new(size.to_i32, fill))
  end

  # Runs the block and puts back the primary and deterministic keys, and the
  # older keys of each, that were set before it.
  def self.keeping_keys(&) : Nil
    provider = Grant::Encryption::KeyProvider
    primary = provider.primary_key
    deterministic = provider.deterministic_key
    previous_primary = provider.previous_primary_keys
    previous_deterministic = provider.previous_deterministic_keys
    begin
      yield
    ensure
      provider.previous_primary_keys = previous_primary
      provider.previous_deterministic_keys = previous_deterministic
      provider.primary_key = primary
      provider.deterministic_key = deterministic
    end
  end

  # The key lists a refused `Config.primary_keys=` or `deterministic_keys=`
  # must leave as they were: each bad key before a valid one, an empty key
  # alone, and each bad key after a valid one.
  def self.refused_key_lists : Array(Array(String))
    valid = encoded_key(32_u32, 3_u8)
    [
      [encoded_key(31_u32), valid],
      [encoded_key(33_u32), valid],
      ["not*base64", valid],
      [""],
      ["", valid],
      [valid, encoded_key(31_u32)],
      [valid, encoded_key(33_u32)],
      [valid, "not*base64"],
      [valid, ""],
    ]
  end
end

describe Grant::Encryption::Cipher do
  describe ".encrypted_payload?" do
    it "recognizes a value encrypt wrote and refuses the same text unencrypted" do
      Grant::Encryption::Cipher.encrypted_payload?(Grant::Encryption::Cipher.encrypt("hello", CipherLimits::KEY)).should be_true
      Grant::Encryption::Cipher.encrypted_payload?("hello".to_slice).should be_false
    end

    context "at the boundary: 42 bytes in version 2, 65 in version 1, header versions 1 and 2" do
      it "accepts MIN_PAYLOAD_SIZE (42) bytes, the size encrypt writes for a one-byte value" do
        Grant::Encryption::Cipher::MIN_PAYLOAD_SIZE.should eq(42)
        Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(2_u8, 42_u32)).should be_true
        sealed = Grant::Encryption::Cipher.encrypt("x", CipherLimits::KEY)
        sealed.size.should eq(42)
        Grant::Encryption::Cipher.encrypted_payload?(sealed).should be_true
      end

      it "accepts MIN_VERSION_1_PAYLOAD_SIZE (65) bytes in version 1, the size encrypt_in_version_1 writes for a one-byte value" do
        Grant::Encryption::Cipher::MIN_VERSION_1_PAYLOAD_SIZE.should eq(65)
        Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(1_u8, 65_u32)).should be_true
        sealed = Grant::Encryption::Cipher.encrypt_in_version_1("x", CipherLimits::KEY)
        sealed.size.should eq(65)
        Grant::Encryption::Cipher.encrypted_payload?(sealed).should be_true
      end

      it "accepts header versions 1 and 2 without the deterministic flag" do
        Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(1_u8, 65_u32)).should be_true
        Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(2_u8, 42_u32)).should be_true
      end

      it "accepts header versions 1 and 2 with the deterministic flag set" do
        Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(0x81_u8, 65_u32)).should be_true
        Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(0x82_u8, 42_u32)).should be_true
      end
    end

    context "no upper bound: a payload carries a value of any size" do
      it "accepts a 1 MiB value in version 2 and in version 1" do
        large = "z" * 1_048_576
        Grant::Encryption::Cipher.encrypted_payload?(Grant::Encryption::Cipher.encrypt(large, CipherLimits::KEY)).should be_true
        Grant::Encryption::Cipher.encrypted_payload?(Grant::Encryption::Cipher.encrypt_in_version_1(large, CipherLimits::KEY)).should be_true
      end
    end

    context "just past the boundary: 41 and 64 bytes, a lone header byte, header versions 0 and 3, empty bytes" do
      it "refuses 41 bytes in version 2 and 64 in version 1, with or without the flag" do
        Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(2_u8, 41_u32)).should be_false
        Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(0x82_u8, 41_u32)).should be_false
        Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(1_u8, 64_u32)).should be_false
        Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(0x81_u8, 64_u32)).should be_false
      end

      it "refuses a lone header byte of version 2 or version 1" do
        Grant::Encryption::Cipher.encrypted_payload?(Bytes[2_u8]).should be_false
        Grant::Encryption::Cipher.encrypted_payload?(Bytes[1_u8]).should be_false
      end

      it "refuses header versions 0, 3 and 127, with or without the flag, and empty bytes" do
        {0_u8, 3_u8, 0x80_u8, 0x83_u8, 0x7f_u8, 0xff_u8}.each do |header|
          Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(header, 65_u32)).should be_false
        end
        Grant::Encryption::Cipher.encrypted_payload?(Bytes.empty).should be_false
      end
    end
  end

  describe ".decrypt" do
    it "reads back a value encrypt wrote, through decrypt and decrypt?" do
      sealed = Grant::Encryption::Cipher.encrypt("hello", CipherLimits::KEY)
      Grant::Encryption::Cipher.decrypt(sealed, CipherLimits::KEY).should eq("hello")
      Grant::Encryption::Cipher.decrypt?(sealed, CipherLimits::KEY).should eq("hello")
    end

    context "at the boundary: empty bytes, 41 and 42 bytes in version 2" do
      it "reads empty bytes as the empty value, through decrypt and decrypt?" do
        Grant::Encryption::Cipher.decrypt(Bytes.empty, CipherLimits::KEY).should eq("")
        Grant::Encryption::Cipher.decrypt?(Bytes.empty, CipherLimits::KEY).should eq("")
      end

      it "reads 41 bytes (header, nonce and tag) as a value whose tag does not match, with or without the flag" do
        {2_u8, 0x82_u8}.each do |header|
          short = CipherLimits.payload(header, 41_u32)
          Grant::Encryption::Cipher.decrypt?(short, CipherLimits::KEY).should be_nil
          expect_raises(Grant::Encryption::Cipher::DecryptionError, /\AHMAC verification failed - data may have been tampered with\z/) do
            Grant::Encryption::Cipher.decrypt(short, CipherLimits::KEY)
          end
        end
      end

      it "reads back the 42 bytes encrypt writes for a one-byte value, through decrypt and decrypt?" do
        sealed = Grant::Encryption::Cipher.encrypt("x", CipherLimits::KEY)
        sealed.size.should eq(42)
        Grant::Encryption::Cipher.decrypt(sealed, CipherLimits::KEY).should eq("x")
        Grant::Encryption::Cipher.decrypt?(sealed, CipherLimits::KEY).should eq("x")
      end
    end

    context "at the boundary: 33 bytes, 17 and 33 authenticated bytes in version 1" do
      it "reads 33 bytes (header and HMAC) in version 1 as a value whose HMAC does not match, with or without the flag" do
        {1_u8, 0x81_u8}.each do |header|
          short = CipherLimits.payload(header, 33_u32)
          Grant::Encryption::Cipher.decrypt?(short, CipherLimits::KEY).should be_nil
          expect_raises(Grant::Encryption::Cipher::DecryptionError, /\AHMAC verification failed - data may have been tampered with\z/) do
            Grant::Encryption::Cipher.decrypt(short, CipherLimits::KEY)
          end
        end
      end

      it "passes the IV check with an authenticated payload of 17 bytes and refuses its empty ciphertext" do
        expect_raises(Grant::Encryption::Cipher::DecryptionError, /\ADecryption failed: the padding of the value is invalid\z/) do
          Grant::Encryption::Cipher.decrypt?(CipherLimits.authenticated_version_1_payload(17_u32), CipherLimits::KEY)
        end
      end

      it "reads back the 65 bytes (33 before the HMAC) encrypt_in_version_1 writes for a one-byte value, through decrypt and decrypt?" do
        sealed = Grant::Encryption::Cipher.encrypt_in_version_1("x", CipherLimits::KEY)
        sealed.size.should eq(65)
        Grant::Encryption::Cipher.decrypt(sealed, CipherLimits::KEY).should eq("x")
        Grant::Encryption::Cipher.decrypt?(sealed, CipherLimits::KEY).should eq("x")
      end

      it "refuses an authenticated payload of 32 bytes, whose ciphertext is not a whole block" do
        expect_raises(Grant::Encryption::Cipher::DecryptionError, /\ADecryption failed: the padding of the value is invalid\z/) do
          Grant::Encryption::Cipher.decrypt?(CipherLimits.authenticated_version_1_payload(32_u32), CipherLimits::KEY)
        end
      end
    end

    context "no upper bound: a payload carries a value of any size" do
      it "reads back a 1 MiB value in version 2 and in version 1, through decrypt and decrypt?" do
        large = "z" * 1_048_576
        {Grant::Encryption::Cipher.encrypt(large, CipherLimits::KEY), Grant::Encryption::Cipher.encrypt_in_version_1(large, CipherLimits::KEY)}.each do |sealed|
          Grant::Encryption::Cipher.decrypt(sealed, CipherLimits::KEY).should eq(large)
          Grant::Encryption::Cipher.decrypt?(sealed, CipherLimits::KEY).should eq(large)
        end
      end
    end

    context "just past the boundary: 40 bytes in version 2, 32 bytes and 16 authenticated bytes in version 1, one byte" do
      it "refuses 40 bytes in version 2, with or without the flag, and a lone header byte, as too short" do
        [CipherLimits.payload(2_u8, 40_u32), CipherLimits.payload(0x82_u8, 40_u32), Bytes[2_u8]].each do |short|
          expect_raises(Grant::Encryption::Cipher::DecryptionError, /\AEncrypted data too short\z/) do
            Grant::Encryption::Cipher.decrypt?(short, CipherLimits::KEY)
          end
          expect_raises(Grant::Encryption::Cipher::DecryptionError, /\AEncrypted data too short\z/) do
            Grant::Encryption::Cipher.decrypt(short, CipherLimits::KEY)
          end
        end
      end

      it "refuses 32 bytes in version 1, with or without the flag, and a lone header byte, as too short" do
        [CipherLimits.payload(1_u8, 32_u32), CipherLimits.payload(0x81_u8, 32_u32), Bytes[1_u8]].each do |short|
          expect_raises(Grant::Encryption::Cipher::DecryptionError, /\AEncrypted data too short\z/) do
            Grant::Encryption::Cipher.decrypt?(short, CipherLimits::KEY)
          end
          expect_raises(Grant::Encryption::Cipher::DecryptionError, /\AEncrypted data too short\z/) do
            Grant::Encryption::Cipher.decrypt(short, CipherLimits::KEY)
          end
        end
      end

      it "refuses authenticated version 1 payloads of 16 bytes and of 1 byte as too short for the IV" do
        {16_u32, 1_u32}.each do |size|
          expect_raises(Grant::Encryption::Cipher::DecryptionError, /\AEncrypted data too short for IV\z/) do
            Grant::Encryption::Cipher.decrypt?(CipherLimits.authenticated_version_1_payload(size), CipherLimits::KEY)
          end
        end
      end

      it "refuses an authenticated payload whose header names version 0, 3 or 127, with or without the flag" do
        {0_u8 => 0, 0x80_u8 => 0, 3_u8 => 3, 0x83_u8 => 3, 0x7f_u8 => 127, 0xff_u8 => 127}.each do |header, version|
          forged = CipherLimits.authenticated_version_1_payload(65_u32, header)
          expect_raises(Grant::Encryption::Cipher::DecryptionError, /\AUnsupported encryption version: #{version}\z/) do
            Grant::Encryption::Cipher.decrypt?(forged, CipherLimits::KEY)
          end
          expect_raises(Grant::Encryption::Cipher::DecryptionError, /\AUnsupported encryption version: #{version}\z/) do
            Grant::Encryption::Cipher.decrypt(forged, CipherLimits::KEY)
          end
        end
      end
    end
  end
end

describe Grant::Encryption::KeyProvider do
  describe ".decode_key" do
    it "decodes a base64 key of 32 random bytes back to the same bytes" do
      key = Random::Secure.random_bytes(32)
      Grant::Encryption::KeyProvider.decode_key(Base64.strict_encode(key)).should eq(key)
    end

    context "at the boundary: exactly KEY_SIZE (32) bytes" do
      it "accepts 32 bytes, all zero or all 0xff" do
        Grant::Encryption::KeyProvider::KEY_SIZE.should eq(32)
        Grant::Encryption::KeyProvider.decode_key(CipherLimits.encoded_key(32_u32, 0_u8)).should eq(Bytes.new(32, 0_u8))
        Grant::Encryption::KeyProvider.decode_key(CipherLimits.encoded_key(32_u32, 0xff_u8)).should eq(Bytes.new(32, 0xff_u8))
      end
    end

    context "just past the boundary: 31, 33, 0 and 1,048,576 bytes, and text that is not base64" do
      it "refuses 31 and 33 bytes, an empty key and a 1 MiB key, naming the size" do
        {31_u32, 33_u32, 0_u32, 1_048_576_u32}.each do |size|
          expect_raises(Grant::Encryption::KeyProvider::KeyError, /\AInvalid key size: expected 32 bytes, got #{size}\z/) do
            Grant::Encryption::KeyProvider.decode_key(CipherLimits.encoded_key(size))
          end
        end
      end

      it "refuses text that is not base64, naming the byte" do
        expect_raises(Grant::Encryption::KeyProvider::KeyError, /\AInvalid base64-encoded key: Unexpected byte 0x2a at 3\z/) do
          Grant::Encryption::KeyProvider.decode_key("not*base64")
        end
      end
    end
  end
end

describe Grant::Encryption::Config do
  describe ".primary_keys=" do
    it "makes the first key current and keeps the others, newest first, for reading" do
      CipherLimits.keeping_keys do
        Grant::Encryption::Config.primary_keys = [CipherLimits.encoded_key(32_u32, 1_u8), CipherLimits.encoded_key(32_u32, 2_u8)]
        Grant::Encryption::KeyProvider.primary_key.should eq(Bytes.new(32, 1_u8))
        Grant::Encryption::KeyProvider.previous_primary_keys.should eq([Bytes.new(32, 2_u8)])
      end
    end

    it "rotates [k1, k2] to [k3, k1]: the key, the older keys, the key sets and the generation move together" do
      CipherLimits.keeping_keys do
        Grant::Encryption::Config.primary_keys = [CipherLimits.encoded_key(32_u32, 1_u8), CipherLimits.encoded_key(32_u32, 2_u8)]
        before = Grant::Encryption::KeyProvider.generation
        Grant::Encryption::KeyProvider.previous_key_sets.first.primary_key.should eq(Bytes.new(32, 2_u8))

        Grant::Encryption::Config.primary_keys = [CipherLimits.encoded_key(32_u32, 3_u8), CipherLimits.encoded_key(32_u32, 1_u8)]
        Grant::Encryption::KeyProvider.primary_key.should eq(Bytes.new(32, 3_u8))
        Grant::Encryption::KeyProvider.previous_primary_keys.should eq([Bytes.new(32, 1_u8)])
        Grant::Encryption::KeyProvider.previous_key_sets.first.primary_key.should eq(Bytes.new(32, 1_u8))
        Grant::Encryption::KeyProvider.generation.should be > before
      end
    end

    context "at the boundary: one key" do
      it "makes it current and keeps no older keys" do
        CipherLimits.keeping_keys do
          Grant::Encryption::Config.primary_keys = [CipherLimits.encoded_key(32_u32)]
          Grant::Encryption::KeyProvider.primary_key.should eq(Bytes.new(32, 7_u8))
          Grant::Encryption::KeyProvider.previous_primary_keys.should be_empty
        end
      end
    end

    context "no upper bound: every key after the first is kept for reading" do
      it "keeps 99 older keys, in order, from a list of 100" do
        CipherLimits.keeping_keys do
          keys = Array.new(100) { |index| CipherLimits.encoded_key(32_u32, index.to_u8) }
          Grant::Encryption::Config.primary_keys = keys
          Grant::Encryption::KeyProvider.primary_key.should eq(Bytes.new(32, 0_u8))
          Grant::Encryption::KeyProvider.previous_primary_keys.should eq(Array.new(99) { |index| Bytes.new(32, (index + 1).to_u8) })
          Grant::Encryption::KeyProvider.previous_key_sets.map(&.primary_key).should eq(Array.new(99) { |index| Bytes.new(32, (index + 1).to_u8) })
        end
      end
    end

    context "just past the boundary: an empty list, and a list with an invalid key in any place" do
      it "refuses an empty list and keeps the keys, older keys, key sets and generation set before" do
        CipherLimits.keeping_keys do
          Grant::Encryption::Config.primary_keys = [CipherLimits.encoded_key(32_u32, 1_u8), CipherLimits.encoded_key(32_u32, 2_u8)]
          generation = Grant::Encryption::KeyProvider.generation
          expect_raises(Grant::Encryption::KeyProvider::KeyError, /\Aprimary_keys cannot be empty\z/) do
            Grant::Encryption::Config.primary_keys = [] of String
          end
          Grant::Encryption::KeyProvider.primary_key.should eq(Bytes.new(32, 1_u8))
          Grant::Encryption::KeyProvider.previous_primary_keys.should eq([Bytes.new(32, 2_u8)])
          Grant::Encryption::KeyProvider.previous_key_sets.map(&.primary_key).should eq([Bytes.new(32, 2_u8)])
          Grant::Encryption::KeyProvider.generation.should eq(generation)
        end
      end

      it "refuses a 31- or 33-byte key, text that is not base64 or an empty key, first or last, and keeps everything set before" do
        expected_errors = [
          /\AInvalid key size: expected 32 bytes, got 31\z/,
          /\AInvalid key size: expected 32 bytes, got 33\z/,
          /\AInvalid base64-encoded key: Unexpected byte 0x2a at 3\z/,
          /\AInvalid key size: expected 32 bytes, got 0\z/,
          /\AInvalid key size: expected 32 bytes, got 0\z/,
          /\AInvalid key size: expected 32 bytes, got 31\z/,
          /\AInvalid key size: expected 32 bytes, got 33\z/,
          /\AInvalid base64-encoded key: Unexpected byte 0x2a at 3\z/,
          /\AInvalid key size: expected 32 bytes, got 0\z/,
        ]
        CipherLimits.keeping_keys do
          Grant::Encryption::Config.primary_keys = [CipherLimits.encoded_key(32_u32, 1_u8), CipherLimits.encoded_key(32_u32, 2_u8)]
          generation = Grant::Encryption::KeyProvider.generation
          CipherLimits.refused_key_lists.zip(expected_errors).each do |keys, message|
            expect_raises(Grant::Encryption::KeyProvider::KeyError, message) do
              Grant::Encryption::Config.primary_keys = keys
            end
            Grant::Encryption::KeyProvider.primary_key.should eq(Bytes.new(32, 1_u8))
            Grant::Encryption::KeyProvider.previous_primary_keys.should eq([Bytes.new(32, 2_u8)])
            Grant::Encryption::KeyProvider.generation.should eq(generation)
          end
        end
      end
    end
  end

  describe ".deterministic_keys=" do
    it "makes the first key current and keeps the others, newest first, for reading" do
      CipherLimits.keeping_keys do
        Grant::Encryption::Config.deterministic_keys = [CipherLimits.encoded_key(32_u32, 1_u8), CipherLimits.encoded_key(32_u32, 2_u8)]
        Grant::Encryption::KeyProvider.deterministic_key.should eq(Bytes.new(32, 1_u8))
        Grant::Encryption::KeyProvider.previous_deterministic_keys.should eq([Bytes.new(32, 2_u8)])
      end
    end

    it "rotates [k1, k2] to [k3, k1]: the key, the older keys, the key sets and the generation move together" do
      CipherLimits.keeping_keys do
        Grant::Encryption::Config.deterministic_keys = [CipherLimits.encoded_key(32_u32, 1_u8), CipherLimits.encoded_key(32_u32, 2_u8)]
        before = Grant::Encryption::KeyProvider.generation
        Grant::Encryption::KeyProvider.previous_key_sets.first.deterministic_key.should eq(Bytes.new(32, 2_u8))

        Grant::Encryption::Config.deterministic_keys = [CipherLimits.encoded_key(32_u32, 3_u8), CipherLimits.encoded_key(32_u32, 1_u8)]
        Grant::Encryption::KeyProvider.deterministic_key.should eq(Bytes.new(32, 3_u8))
        Grant::Encryption::KeyProvider.previous_deterministic_keys.should eq([Bytes.new(32, 1_u8)])
        Grant::Encryption::KeyProvider.previous_key_sets.first.deterministic_key.should eq(Bytes.new(32, 1_u8))
        Grant::Encryption::KeyProvider.generation.should be > before
      end
    end

    context "at the boundary: one key" do
      it "makes it current and keeps no older keys" do
        CipherLimits.keeping_keys do
          Grant::Encryption::Config.deterministic_keys = [CipherLimits.encoded_key(32_u32)]
          Grant::Encryption::KeyProvider.deterministic_key.should eq(Bytes.new(32, 7_u8))
          Grant::Encryption::KeyProvider.previous_deterministic_keys.should be_empty
        end
      end
    end

    context "no upper bound: every key after the first is kept for reading" do
      it "keeps 99 older keys, in order, from a list of 100" do
        CipherLimits.keeping_keys do
          keys = Array.new(100) { |index| CipherLimits.encoded_key(32_u32, index.to_u8) }
          Grant::Encryption::Config.deterministic_keys = keys
          Grant::Encryption::KeyProvider.deterministic_key.should eq(Bytes.new(32, 0_u8))
          Grant::Encryption::KeyProvider.previous_deterministic_keys.should eq(Array.new(99) { |index| Bytes.new(32, (index + 1).to_u8) })
          Grant::Encryption::KeyProvider.previous_key_sets.map(&.deterministic_key).should eq(Array.new(99) { |index| Bytes.new(32, (index + 1).to_u8) })
        end
      end
    end

    context "just past the boundary: an empty list, and a list with an invalid key in any place" do
      it "refuses an empty list and keeps the keys, older keys, key sets and generation set before" do
        CipherLimits.keeping_keys do
          Grant::Encryption::Config.deterministic_keys = [CipherLimits.encoded_key(32_u32, 1_u8), CipherLimits.encoded_key(32_u32, 2_u8)]
          generation = Grant::Encryption::KeyProvider.generation
          expect_raises(Grant::Encryption::KeyProvider::KeyError, /\Adeterministic_keys cannot be empty\z/) do
            Grant::Encryption::Config.deterministic_keys = [] of String
          end
          Grant::Encryption::KeyProvider.deterministic_key.should eq(Bytes.new(32, 1_u8))
          Grant::Encryption::KeyProvider.previous_deterministic_keys.should eq([Bytes.new(32, 2_u8)])
          Grant::Encryption::KeyProvider.previous_key_sets.map(&.deterministic_key).should eq([Bytes.new(32, 2_u8)])
          Grant::Encryption::KeyProvider.generation.should eq(generation)
        end
      end

      it "refuses a 31- or 33-byte key, text that is not base64 or an empty key, first or last, and keeps everything set before" do
        expected_errors = [
          /\AInvalid key size: expected 32 bytes, got 31\z/,
          /\AInvalid key size: expected 32 bytes, got 33\z/,
          /\AInvalid base64-encoded key: Unexpected byte 0x2a at 3\z/,
          /\AInvalid key size: expected 32 bytes, got 0\z/,
          /\AInvalid key size: expected 32 bytes, got 0\z/,
          /\AInvalid key size: expected 32 bytes, got 31\z/,
          /\AInvalid key size: expected 32 bytes, got 33\z/,
          /\AInvalid base64-encoded key: Unexpected byte 0x2a at 3\z/,
          /\AInvalid key size: expected 32 bytes, got 0\z/,
        ]
        CipherLimits.keeping_keys do
          Grant::Encryption::Config.deterministic_keys = [CipherLimits.encoded_key(32_u32, 1_u8), CipherLimits.encoded_key(32_u32, 2_u8)]
          generation = Grant::Encryption::KeyProvider.generation
          CipherLimits.refused_key_lists.zip(expected_errors).each do |keys, message|
            expect_raises(Grant::Encryption::KeyProvider::KeyError, message) do
              Grant::Encryption::Config.deterministic_keys = keys
            end
            Grant::Encryption::KeyProvider.deterministic_key.should eq(Bytes.new(32, 1_u8))
            Grant::Encryption::KeyProvider.previous_deterministic_keys.should eq([Bytes.new(32, 2_u8)])
            Grant::Encryption::KeyProvider.generation.should eq(generation)
          end
        end
      end
    end
  end
end
