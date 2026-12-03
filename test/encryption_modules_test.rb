# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/writer_helpers"

# Herringbone::Encryption below the Writer and Reader: the ciphers, module framing and footer
# reading, on hand-made and edited modules
class EncryptionModulesTest < Minitest::Test
  include WriterHelpers

  E = Herringbone::Encryption
  KEY = "K" * 16
  COLUMN_KEY = "C" * 16

  SCHEMA = Herringbone::Schema.define do |s|
    s.int64 :id, null: false
    s.string :secret
    s.struct(:address) { |a| a.string :city }
  end

  def rows = Array.new(30) { |i| {"id" => i, "secret" => "s#{i}", "address" => {"city" => "c#{i}"}} }

  def write(**encryption)
    write_to_string(SCHEMA, rows, row_group_rows: 10, encryption: {footer_key: KEY}.merge(encryption))
  end

  # The bytes between the data and the footer length, and a file with +region+ there instead
  def footer_region(bytes) = bytes.byteslice(-8 - bytes.byteslice(-8, 4).unpack1("V")...-8)

  def with_footer_region(bytes, region)
    bytes.byteslice(0, bytes.bytesize - 8 - footer_region(bytes).bytesize) + region + [region.bytesize].pack("V") + bytes.byteslice(-4, 4)
  end

  def test_gcm_modules_of_empty_plaintext
    cipher = E::Cipher.new(KEY)
    mod = cipher.gcm_encrypt("".b, "aad")
    assert_equal E::NONCE + E::TAG + 4, mod.bytesize
    assert_equal "", cipher.gcm_decrypt(mod.byteslice(4..), "aad")
    error = assert_raises(Herringbone::FormatError) { cipher.gcm_decrypt(mod.byteslice(4, E::NONCE + E::TAG - 1), "aad") }
    assert_equal "Encrypted module of 27 bytes is too short", error.message
  end

  def test_ctr_modules_of_empty_plaintext
    cipher = E::Cipher.new(KEY)
    mod = cipher.ctr_encrypt("".b)
    assert_equal E::NONCE + 4, mod.bytesize
    assert_equal "", cipher.ctr_decrypt(mod.byteslice(4..))
    assert_equal "abc", cipher.ctr_decrypt(cipher.ctr_encrypt("abc").byteslice(4..))
    assert_raises(Herringbone::FormatError) { cipher.ctr_decrypt(mod.byteslice(4, E::NONCE - 1)) }
  end

  def test_every_encryption_counts_towards_the_key_limit
    {gcm_encrypt: ["x", "aad"], gcm_sign: ["x", "aad"], ctr_encrypt: ["x"]}.each do |method, args|
      cipher = E::Cipher.new(KEY)
      cipher.instance_variable_set(:@invocations, E::MAX_INVOCATIONS - 1)
      cipher.public_send(method, *args)
      error = assert_raises(Herringbone::Error) { cipher.public_send(method, *args) }
      assert_match(/at most 2\^32 encryptions per key/, error.message)
    end
  end

  def test_module_length_prefix_must_match_its_size
    crypto = E::ModuleCrypto.new(E::Cipher.new(KEY), "file".b, false, 0, 0, "id (row group 0)")
    mod = crypto.encrypt(E::COLUMN_INDEX, "index bytes")
    assert_equal "index bytes", crypto.decrypt(E::COLUMN_INDEX, mod)
    [mod.byteslice(0, mod.bytesize - 1), mod + "x", ""].each do |bad|
      error = assert_raises(Herringbone::FormatError) { crypto.decrypt(E::COLUMN_INDEX, bad) }
      assert_equal "Encrypted column index of id (row group 0) is truncated or corrupt", error.message
    end
  end

  def test_page_ordinals_fit_in_16_bits
    crypto = E::ModuleCrypto.new(E::Cipher.new(KEY), "file".b, false, 0, 0)
    assert crypto.encrypt(E::DATA_PAGE_HEADER, "header", E::MAX_ORDINAL)
    error = assert_raises(Herringbone::UnsupportedError) { crypto.encrypt(E::DATA_PAGE_HEADER, "header", E::MAX_ORDINAL + 1) }
    assert_equal "Encrypted column chunks hold at most 32768 pages", error.message
  end

  def test_row_group_and_column_ordinals_fit_in_16_bits
    config = Herringbone::EncryptionConfiguration.new(footer_key: KEY)
    encryptor = E::FileEncryptor.new(config, SCHEMA)
    assert encryptor.chunk(E::MAX_ORDINAL, 0)
    error = assert_raises(Herringbone::UnsupportedError) { encryptor.chunk(E::MAX_ORDINAL + 1, 0) }
    assert_equal "Encrypted files hold at most 32768 row groups", error.message

    # Only the column count matters here, and building a real schema this wide takes seconds
    wide = ->(n) { Struct.new(:columns).new(Array.new(n)) }
    assert E::FileEncryptor.new(config, wide.call(E::MAX_ORDINAL + 1))
    error = assert_raises(Herringbone::UnsupportedError) { E::FileEncryptor.new(config, wide.call(E::MAX_ORDINAL + 2)) }
    assert_equal "Encrypted files hold at most 32768 columns", error.message
  end

  def test_chunk_key_of_a_plaintext_chunk
    bytes = write(columns: {"secret" => COLUMN_KEY})
    reader = Herringbone::Reader.new(StringIO.new(bytes), decryption: {footer_key: KEY, columns: {"secret" => COLUMN_KEY}})
    chunks = reader.row_groups[0].columns
    assert_nil reader.decryptor.chunk_key(chunks[0], "id")
    assert_equal COLUMN_KEY, reader.decryptor.chunk_key(chunks[1], "secret")
  end

  def test_metadata_of_footer_key_columns_stays_in_an_encrypted_footer
    bytes = write(columns: {"secret" => COLUMN_KEY, "id" => :footer})
    chunks = Herringbone::Reader.new(StringIO.new(bytes), decryption: {footer_key: KEY, columns: {"secret" => COLUMN_KEY}}).row_groups[0].columns
    assert_nil chunks[0].encrypted_column_metadata
    assert chunks[1].encrypted_column_metadata
  end

  def test_length_prefixed
    assert_equal [6].pack("V") + "abcdef", E.length_prefixed("abcdef".b)
    assert_equal [5].pack("V") + "abcde", E.length_prefixed([5].pack("V") + "abcde")
    assert_equal "\0\0\0\0".b, E.length_prefixed("\0\0\0\0".b), "an empty module, prefix included"
    assert_equal [3].pack("V") + "abc", E.length_prefixed("abc".b)
  end

  def test_columns_named
    columns = ->(name) { E.columns_named(SCHEMA, name).map(&:dotted_path) }
    assert_equal ["secret"], columns.call(:secret)
    assert_equal ["address.city"], columns.call(%w[address city])
    assert_equal ["address.city"], columns.call(:address)
    assert_equal [], columns.call(:addr)
  end

  def test_read_footer_of_a_plaintext_file
    region = footer_region(write_to_string(SCHEMA, rows))
    meta, decryptor = E.read_footer(region, Herringbone::Writer::MAGIC, nil)
    assert_equal 30, meta.num_rows
    assert_nil decryptor
  end

  def test_plaintext_footer_without_its_signature
    bytes = write(plaintext_footer: true)
    region = footer_region(bytes)
    cut = with_footer_region(bytes, region.byteslice(0, region.bytesize - E::SIGNATURE))
    error = assert_raises(Herringbone::FormatError) { reader_for(cut) }
    assert_equal "Footer signature is missing", error.message
  end

  # Writers before ordinals existed leave them out of the footer; AADs then take the row
  # group's position
  def test_row_groups_without_ordinals
    bytes = write(plaintext_footer: true, columns: {"secret" => COLUMN_KEY})
    region = footer_region(bytes)
    meta, pos = Herringbone::Format::FileMetaData.decode(region)
    assert_equal [0, 1, 2], meta.row_groups.map(&:ordinal)
    meta.row_groups.each { |rg| rg.ordinal = nil }
    stripped = with_footer_region(bytes, meta.encode + region.byteslice(pos..))
    # Without the footer key the signature of the edited footer goes unchecked
    reader = Herringbone::Reader.new(StringIO.new(stripped), decryption: {columns: {"secret" => COLUMN_KEY}})
    assert_equal rows.map { |r| r.slice("id", "secret") }, reader.read(columns: %w[id secret])
  end

  def test_footer_without_key_metadata_and_a_keyring
    bytes = write
    error = assert_raises(Herringbone::DecryptionError) { Herringbone::Reader.new(StringIO.new(bytes), decryption: {keys: {"other" => KEY}}) }
    assert_match(/The footer is encrypted and no key was given for it/, error.message)
  end

  def test_resolver_objects_and_procs
    bytes = write(columns: {"secret" => {key: COLUMN_KEY, key_metadata: "c"}})
    resolver = Object.new
    def resolver.call(metadata) = {nil => KEY, "c" => COLUMN_KEY}[metadata]
    reader = Herringbone::Reader.new(StringIO.new(bytes), decryption: {keys: resolver})
    assert_equal rows.map { |r| r.slice("id", "secret") }, reader.read(columns: %w[id secret])

    asked = []
    two = proc do |metadata, owner|
      asked << owner
      (owner == :footer) ? KEY : COLUMN_KEY
    end
    assert_equal rows.map { |r| r.slice("id", "secret") }, Herringbone::Reader.new(StringIO.new(bytes), decryption: {keys: two}).read(columns: %w[id secret])
    assert_equal [:footer, "secret"], asked, "a proc taking two parameters learns what each key is for"
  end
end
