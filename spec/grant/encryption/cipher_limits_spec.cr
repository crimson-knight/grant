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
  def self.authenticated_version_1_payload(size : UInt32) : Bytes
    body = payload(Grant::Encryption::Cipher::VERSION_1, size)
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

      it "accepts MIN_VERSION_1_PAYLOAD_SIZE (65) bytes in version 1" do
        Grant::Encryption::Cipher::MIN_VERSION_1_PAYLOAD_SIZE.should eq(65)
        Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(1_u8, 65_u32)).should be_true
      end

      it "accepts header versions 1 and 2 with the deterministic flag set" do
        Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(0x81_u8, 65_u32)).should be_true
        Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(0x82_u8, 42_u32)).should be_true
      end
    end

    context "just past the boundary: 41 and 64 bytes, header versions 0 and 3, empty bytes" do
      it "refuses 41 bytes in version 2 and 64 in version 1" do
        Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(2_u8, 41_u32)).should be_false
        Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(1_u8, 64_u32)).should be_false
      end

      it "refuses header versions 0 and 3, with or without the flag, and empty bytes" do
        {0_u8, 3_u8, 0x80_u8, 0x83_u8, 0x7f_u8}.each do |header|
          Grant::Encryption::Cipher.encrypted_payload?(CipherLimits.payload(header, 65_u32)).should be_false
        end
        Grant::Encryption::Cipher.encrypted_payload?(Bytes.empty).should be_false
      end
    end
  end

  describe ".decrypt" do
    it "reads back a value encrypt wrote, and a 1 MiB value, since a payload has no upper size" do
      Grant::Encryption::Cipher.decrypt(Grant::Encryption::Cipher.encrypt("hello", CipherLimits::KEY), CipherLimits::KEY).should eq("hello")
      large = "z" * 1_048_576
      Grant::Encryption::Cipher.decrypt(Grant::Encryption::Cipher.encrypt(large, CipherLimits::KEY), CipherLimits::KEY).should eq(large)
    end

    context "at the boundary: empty bytes, 41 bytes in version 2, 33 bytes and 17 authenticated bytes in version 1" do
      it "reads empty bytes as the empty value" do
        Grant::Encryption::Cipher.decrypt(Bytes.empty, CipherLimits::KEY).should eq("")
      end

      it "reads 41 bytes (header, nonce and tag) as a value whose tag does not match" do
        short = CipherLimits.payload(2_u8, 41_u32)
        Grant::Encryption::Cipher.decrypt?(short, CipherLimits::KEY).should be_nil
        expect_raises(Grant::Encryption::Cipher::DecryptionError, /\AHMAC verification failed - data may have been tampered with\z/) do
          Grant::Encryption::Cipher.decrypt(short, CipherLimits::KEY)
        end
      end

      it "reads 33 bytes (header and HMAC) in version 1 as a value whose HMAC does not match" do
        Grant::Encryption::Cipher.decrypt?(CipherLimits.payload(1_u8, 33_u32), CipherLimits::KEY).should be_nil
      end

      it "passes the IV check with an authenticated payload of 17 bytes and refuses its empty ciphertext" do
        error = expect_raises(Grant::Encryption::Cipher::DecryptionError, /\ADecryption failed/) do
          Grant::Encryption::Cipher.decrypt?(CipherLimits.authenticated_version_1_payload(17_u32), CipherLimits::KEY)
        end
        error.message.to_s.should_not contain("too short")
      end
    end

    context "just past the boundary: 40 bytes in version 2, 32 bytes and 16 authenticated bytes in version 1, one byte" do
      it "refuses 40 bytes in version 2 as too short" do
        expect_raises(Grant::Encryption::Cipher::DecryptionError, /\AEncrypted data too short\z/) do
          Grant::Encryption::Cipher.decrypt?(CipherLimits.payload(2_u8, 40_u32), CipherLimits::KEY)
        end
      end

      it "refuses 32 bytes in version 1, and a lone header byte, as too short" do
        expect_raises(Grant::Encryption::Cipher::DecryptionError, /\AEncrypted data too short\z/) do
          Grant::Encryption::Cipher.decrypt?(CipherLimits.payload(1_u8, 32_u32), CipherLimits::KEY)
        end
        expect_raises(Grant::Encryption::Cipher::DecryptionError, /\AEncrypted data too short\z/) do
          Grant::Encryption::Cipher.decrypt?(CipherLimits.payload(1_u8, 1_u32), CipherLimits::KEY)
        end
      end

      it "refuses an authenticated version 1 payload of 16 bytes as too short for the IV" do
        expect_raises(Grant::Encryption::Cipher::DecryptionError, /\AEncrypted data too short for IV\z/) do
          Grant::Encryption::Cipher.decrypt?(CipherLimits.authenticated_version_1_payload(16_u32), CipherLimits::KEY)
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

      it "refuses text that is not base64" do
        expect_raises(Grant::Encryption::KeyProvider::KeyError, /\AInvalid base64-encoded key/) do
          Grant::Encryption::KeyProvider.decode_key("not*base64")
        end
      end
    end
  end
end

describe Grant::Encryption::Config do
  describe ".primary_keys=" do
    it "makes the first key primary and keeps the others, newest first, for reading" do
      CipherLimits.keeping_keys do
        Grant::Encryption::Config.primary_keys = [CipherLimits.encoded_key(32_u32, 1_u8), CipherLimits.encoded_key(32_u32, 2_u8)]
        Grant::Encryption::KeyProvider.primary_key.should eq(Bytes.new(32, 1_u8))
        Grant::Encryption::KeyProvider.previous_primary_keys.should eq([Bytes.new(32, 2_u8)])
      end
    end

    context "at the boundary: one key" do
      it "makes it primary and keeps no older keys" do
        CipherLimits.keeping_keys do
          Grant::Encryption::Config.primary_keys = [CipherLimits.encoded_key(32_u32)]
          Grant::Encryption::KeyProvider.primary_key.should eq(Bytes.new(32, 7_u8))
          Grant::Encryption::KeyProvider.previous_primary_keys.should be_empty
        end
      end
    end

    context "just past the boundary: an empty list, and a list whose first key is invalid" do
      it "refuses an empty list and keeps the keys set before" do
        CipherLimits.keeping_keys do
          Grant::Encryption::Config.primary_keys = [CipherLimits.encoded_key(32_u32, 1_u8), CipherLimits.encoded_key(32_u32, 2_u8)]
          expect_raises(Grant::Encryption::KeyProvider::KeyError, /\Aprimary_keys cannot be empty\z/) do
            Grant::Encryption::Config.primary_keys = [] of String
          end
          Grant::Encryption::KeyProvider.primary_key.should eq(Bytes.new(32, 1_u8))
          Grant::Encryption::KeyProvider.previous_primary_keys.should eq([Bytes.new(32, 2_u8)])
        end
      end

      it "refuses a list whose first key has 31 bytes and keeps the keys set before, older keys included" do
        CipherLimits.keeping_keys do
          Grant::Encryption::Config.primary_keys = [CipherLimits.encoded_key(32_u32, 1_u8), CipherLimits.encoded_key(32_u32, 2_u8)]
          expect_raises(Grant::Encryption::KeyProvider::KeyError, /\AInvalid key size: expected 32 bytes, got 31\z/) do
            Grant::Encryption::Config.primary_keys = [CipherLimits.encoded_key(31_u32), CipherLimits.encoded_key(32_u32, 3_u8)]
          end
          Grant::Encryption::KeyProvider.primary_key.should eq(Bytes.new(32, 1_u8))
          Grant::Encryption::KeyProvider.previous_primary_keys.should eq([Bytes.new(32, 2_u8)])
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

    context "at the boundary: one key" do
      it "makes it current and keeps no older keys" do
        CipherLimits.keeping_keys do
          Grant::Encryption::Config.deterministic_keys = [CipherLimits.encoded_key(32_u32)]
          Grant::Encryption::KeyProvider.deterministic_key.should eq(Bytes.new(32, 7_u8))
          Grant::Encryption::KeyProvider.previous_deterministic_keys.should be_empty
        end
      end
    end

    context "just past the boundary: an empty list, and a list whose first key is invalid" do
      it "refuses an empty list and keeps the keys set before" do
        CipherLimits.keeping_keys do
          Grant::Encryption::Config.deterministic_keys = [CipherLimits.encoded_key(32_u32, 1_u8)]
          expect_raises(Grant::Encryption::KeyProvider::KeyError, /\Adeterministic_keys cannot be empty\z/) do
            Grant::Encryption::Config.deterministic_keys = [] of String
          end
          Grant::Encryption::KeyProvider.deterministic_key.should eq(Bytes.new(32, 1_u8))
        end
      end

      it "refuses a list whose first key has 33 bytes and keeps the keys set before, older keys included" do
        CipherLimits.keeping_keys do
          Grant::Encryption::Config.deterministic_keys = [CipherLimits.encoded_key(32_u32, 1_u8), CipherLimits.encoded_key(32_u32, 2_u8)]
          expect_raises(Grant::Encryption::KeyProvider::KeyError, /\AInvalid key size: expected 32 bytes, got 33\z/) do
            Grant::Encryption::Config.deterministic_keys = [CipherLimits.encoded_key(33_u32), CipherLimits.encoded_key(32_u32, 3_u8)]
          end
          Grant::Encryption::KeyProvider.deterministic_key.should eq(Bytes.new(32, 1_u8))
          Grant::Encryption::KeyProvider.previous_deterministic_keys.should eq([Bytes.new(32, 2_u8)])
        end
      end
    end
  end
end
