# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/writer_helpers"
require "json"
require "open3"
require "tmpdir"

# Herringbone.combine
class CombineTest < Minitest::Test
  include WriterHelpers

  F = Herringbone::Format

  SCHEMA = Herringbone::Schema.define do |s|
    s.int64 :id, null: false
    s.string :email
    s.struct :address do |a|
      a.string :city
      a.int32 :zip
    end
    s.list :tags, :string
    s.timestamp :at
  end

  KEY = "K" * 16

  def rows(range)
    range.map do |i|
      {"id" => i, "email" => (i % 7).zero? ? nil : "user#{i}@example.com",
       "address" => (i % 5).zero? ? nil : {"city" => "City #{i % 3}", "zip" => 1000 + i},
       "tags" => ["t#{i % 3}"] * (i % 3), "at" => Time.at(1_700_000_000 + i, in: "UTC")}
    end
  end

  def file(range, schema: SCHEMA, **options)
    write_to_string(schema, rows(range), row_group_rows: 100, page_rows: 30, bloom_filters: %w[email], **options)
  end

  def combine(files, **options)
    out = StringIO.new("".b)
    report = Herringbone.combine(files.map { |bytes| StringIO.new(bytes) }, out, **options)
    [out.string, report]
  end

  # A list as pyarrow writes it, with its element named "item"
  def pyarrow_list_schema
    Herringbone::Schema.new(Herringbone::Schema::Node.new(name: "schema", repetition: :required, children: [
      Herringbone::Schema::Node.new(name: "tags", converted_type: F::ConvertedType::LIST,
        logical_type: F::LogicalType.new(list: F::ListType.new), children: [
          Herringbone::Schema::Node.new(name: "list", repetition: :repeated, children: [
            Herringbone::Schema::Node.new(name: "item", **Herringbone::Types.physical_attributes(:string))
          ])
        ])
    ]))
  end

  def pages(bytes, row_group, path)
    chunk = Herringbone::Inspector.new(StringIO.new(bytes)).row_groups[row_group].column(path)
    chunk.pages.map { |p| bytes.byteslice(p.offset, p.total_size) }
  end

  # Every OffsetIndex entry points at a page header of the stated size, and page CRCs hold
  def assert_well_formed(bytes, msg = nil)
    reader_for(bytes).row_groups.each do |rg|
      rg.columns.each do |c|
        next unless c.offset_index_offset
        F::OffsetIndex.decode(bytes, c.offset_index_offset).first.page_locations.each do |loc|
          header, body = F::PageHeader.decode(bytes, loc.offset)
          assert_equal loc.compressed_page_size, body - loc.offset + header.compressed_page_size, msg
        end
      end
    end
    assert_equal 0, Herringbone::Inspector.new(StringIO.new(bytes)).verify_checksums[:mismatch], msg
  end

  # --- Herringbone.combine ---

  def test_combine_copies_every_row_group
    a = file(0...250)
    b = file(250...400)
    out, report = combine([a, b])
    assert_equal 400, report.rows
    assert_equal({copied: 5, rewritten: 0}, report.row_groups)
    assert_well_formed out
    assert_roundtrip SCHEMA, rows(0...400), out
    assert_equal pages(a, 1, "address.zip"), pages(out, 1, "address.zip")
    assert_equal pages(b, 1, "tags.list.element"), pages(out, 4, "tags.list.element")
    reader = reader_for(out)
    assert_equal [100, 100, 50, 100, 50], reader.row_groups.map(&:num_rows)
    assert_equal rows([300, 314]).map { |r| r["email"] }, reader.read(where: {email: %w[user300@example.com user314@example.com]}).map { |r| r["email"] }
    assert reader.row_groups.all? { |rg| rg.columns[1].meta_data.bloom_filter_offset }, "bloom filters come along"
    assert reader.bloom_filter(4, "email").might_contain?("user351@example.com")
    assert_equal rows(380...390), reader.read(from: 380, limit: 10), "page indexes are rebased"
  end

  def test_combine_one_file_and_empty_files
    a = file(0...120)
    out, = combine([a])
    assert_equal reader_for(a).read, reader_for(out).read
    empty = write_to_string(SCHEMA, [])
    out, report = combine([empty, a, empty])
    assert_equal 120, report.rows
    assert_equal 2, reader_for(out).row_groups.size
  end

  def test_combine_keeps_metadata_and_sorting_columns
    a = file(0...100, metadata: {"source" => "a"})
    b = file(100...200, metadata: {"source" => "b"})
    out, = combine([a, b])
    assert_equal({"source" => "a"}, reader_for(out).metadata)
    out, = combine([a, b], metadata: {"source" => "both"})
    assert_equal({"source" => "both"}, reader_for(out).metadata)

    footer_len = b.byteslice(-8, 4).unpack1("V")
    meta = F::FileMetaData.decode(b.byteslice(-8 - footer_len, footer_len)).first
    meta.row_groups.each { |rg| rg.sorting_columns = [F::SortingColumn.new(column_idx: 0, descending: false, nulls_first: false)] }
    footer = meta.encode
    sorted = b.byteslice(0, b.bytesize - 8 - footer_len) + footer + [footer.bytesize].pack("V") + "PAR1"
    out, = combine([a, sorted])
    assert_equal [nil, [0]], reader_for(out).row_groups.map { |rg| rg.sorting_columns&.map(&:column_idx) }
  end

  def test_combine_refuses_different_schemas
    other = Herringbone::Schema.define do |s|
      s.int64 :id, null: false
      s.string :email
      s.struct(:address) { |a|
        a.string :city
        a.string :zip
      }
      s.list :tags, :string
      s.timestamp :at
    end
    renamed = Herringbone::Schema.define do |s|
      s.int64 :id
      s.string :mail
      s.struct(:address) { |a|
        a.string :city
        a.int32 :zip
      }
      s.list :tags, :string
      s.timestamp :at, unit: :millis
    end
    reordered = Herringbone::Schema.from_elements(SCHEMA.to_elements.values_at(0, 2, 1, 3..))
    legacy = Herringbone::Schema.from_elements(SCHEMA.to_elements.tap { |e| e[2].logical_type = nil })
    Dir.mktmpdir do |dir|
      bytes = [file(0...10), file(10...20), write_to_string(other, [{"id" => 1, "address" => {"zip" => "1234"}}]),
        write_to_string(renamed, [{"id" => 2}]), write_to_string(reordered, rows(20...21)), write_to_string(legacy, rows(21...22))]
      paths = bytes.each_with_index.map { |b, k| File.join(dir, "#{k}.parquet").tap { |path| File.binwrite(path, b) } }
      ios = paths.map { |path| File.open(path, "rb") }
      error = assert_raises(Herringbone::IncompatibleSchema) { Herringbone.combine(ios, StringIO.new) }
      assert_equal <<~MESSAGE.chomp, error.message
        4 of 6 inputs have another schema than input 0 (#{paths[0]}):

          input 2 (#{paths[2]})
            address.zip  int32 in input 0, string here

          input 3 (#{paths[3]})
            id     required in input 0, nullable here
            email  missing here, input 0 has it
            at     timestamp(micros, UTC) in input 0, timestamp(millis, UTC) here
            mail   only here, input 0 lacks it

          input 4 (#{paths[4]})
            the fields are in another order than in input 0

          input 5 (#{paths[5]})
            the same fields as input 0, annotated or laid out another way

        Combine files with the same schema, or pass schema: :union to fill the fields an input lacks
        with nulls and widen the others, or schema: :intersect to keep only the fields all inputs have.
      MESSAGE
      assert_equal [2, 3, 3, 3, 3, 4, 5], error.conflicts.map(&:input)
      assert_equal ["string", "nullable", nil, "timestamp(millis, UTC)", nil, nil, nil], error.conflicts.map(&:right)
      assert_kind_of Herringbone::Error, error
      chosen = [0, 1, 4, 5].map { |k| ios[k] }
      report = Herringbone.combine(chosen, out = StringIO.new("".b), schema: SCHEMA)
      assert_equal({copied: 4, rewritten: 0}, report.row_groups, "fields are matched by name, and legacy annotations copy")
      assert_equal ["input 0 (#{paths[0]})", "input 1 (#{paths[1]})"], report.inputs.first(2).map(&:name)
      assert_roundtrip SCHEMA, rows(0...22), out.string
    ensure
      ios&.each(&:close)
    end
  end

  def test_combine_with_a_union_schema_fills_gaps_with_nulls
    narrow = Herringbone::Schema.define do |s|
      s.int64 :id, null: false
      s.string :phone, null: false
    end
    phones = [{"id" => 1000, "phone" => "555-1"}, {"id" => 1001, "phone" => "555-2"}]
    a = file(0...150, metadata: {"ARROW:schema" => "stale", "source" => "a"})
    b = write_to_string(narrow, phones)
    schema = reader_for(a).schema + reader_for(b).schema
    out, report = combine([a, b], schema: :union)
    assert_equal({copied: 0, rewritten: 3}, report.row_groups, "the widened id column is encoded again")
    assert_well_formed out
    assert_equal schema, reader_for(out).schema
    expected = rows(0...150).map { |r| r.merge("phone" => nil) } +
      phones.map { |r| {"email" => nil, "address" => nil, "tags" => nil, "at" => nil}.merge(r) }
    assert_roundtrip schema, expected, out
    assert_equal({"source" => "a"}, reader_for(out).metadata, "metadata describing the columns goes")
    assert_equal pages(a, 0, "email"), pages(out, 0, "email"), "unchanged columns are still copied"
    assert_equal [%w[phone], %w[email address tags at]], report.inputs.map(&:filled)
    assert_equal [[], %w[phone]], report.inputs.map(&:widened)
    assert_equal [[], []], report.inputs.map(&:dropped)
    assert_equal({rows: 152, row_groups: {copied: 0, rewritten: 3}}, report.to_h.except(:inputs))
  end

  def test_union_that_does_not_fit_names_every_input
    a = write_to_string(Herringbone::Schema.define { |s|
      s.int64 :id
      s.string :zip
    }, [{"id" => 1}])
    b = write_to_string(Herringbone::Schema.define { |s| s.double :id }, [{"id" => 1.5}])
    c = write_to_string(Herringbone::Schema.define { |s| s.int32 :zip }, [{"zip" => 1}])
    d = write_to_string(Herringbone::Schema.define { |s| s.string :id }, [{"id" => "x"}])
    error = assert_raises(Herringbone::IncompatibleSchema) { combine([a, b, c, d], schema: :union) }
    assert_equal <<~MESSAGE.chomp, error.message
      Cannot unite the schemas of the inputs, 3 of 4 inputs do not fit those before it:

        input 1
          id  int64 in the inputs before it, double here (int64 does not fit a double exactly)

        input 2
          zip  string in the inputs before it, int32 here (no common type)

        input 3
          id  int64 in the inputs before it, string here (no common type)
    MESSAGE
  end

  def test_combine_with_the_intersection_drops_fields
    narrow = Herringbone::Schema.define do |s|
      s.int32 :id, null: false
      s.struct(:address) { |x| x.string :city }
      s.string :phone
    end
    a = file(0...150)
    b = write_to_string(narrow, [{"id" => 1000, "address" => {"city" => "Lyon"}, "phone" => "555"}])
    out, report = combine([a, b], schema: :intersect)
    expected_schema = Herringbone::Schema.define do |s|
      s.int64 :id, null: false
      s.struct(:address) { |x| x.string :city }
    end
    assert_equal expected_schema, reader_for(out).schema
    assert_equal [%w[email address.zip tags at], %w[phone]], report.inputs.map(&:dropped)
    assert_equal [[], %w[id]], report.inputs.map(&:widened)
    assert_equal pages(a, 0, "address.city"), pages(out, 0, "address.city"), "kept members are still copied"
    assert_equal pages(a, 0, "id"), pages(out, 0, "id")
    expected = rows(0...150).map { |r| {"id" => r["id"], "address" => r["address"]&.slice("city")} } +
      [{"id" => 1000, "address" => {"city" => "Lyon"}}]
    assert_roundtrip expected_schema, expected, out
  end

  def test_intersection_without_common_fields
    a = write_to_string(Herringbone::Schema.define { |s| s.int64 :id }, [{"id" => 1}])
    b = write_to_string(Herringbone::Schema.define { |s| s.string :zip }, [{"zip" => "x"}])
    error = assert_raises(Herringbone::IncompatibleSchema) { combine([a, b], schema: :intersect) }
    assert_equal <<~MESSAGE.chomp, error.message
      Cannot intersect the schemas of the inputs, 1 of 2 inputs does not fit those before it:

        input 1
          no fields in common
            the inputs before it: id
            here: zip
    MESSAGE
  end

  def test_combine_with_a_schema_that_does_not_fit
    schema = Herringbone::Schema.define do |s|
      s.int32 :id, null: false
      s.string :email, null: false
      s.struct(:address) { |x| x.string :city }
      s.int32 :zip
      s.int32 :x, null: false
    end
    fits_but_zip = Herringbone::Schema.define do |s|
      s.int32 :id, null: false
      s.string :email, null: false
      s.string :zip
      s.int32 :x, null: false
    end
    b = write_to_string(fits_but_zip, [{"id" => 1, "email" => "e", "x" => 1}])
    c = write_to_string(Herringbone::Schema.define { |s| s.string :phone }, [{"phone" => "1"}])
    error = assert_raises(Herringbone::IncompatibleSchema) { combine([file(0...10), b, c], schema: schema) }
    assert_equal <<~MESSAGE.chomp, error.message
      3 of 3 inputs do not fit the schema (given as schema:):

        input 0
          x            missing here, and the schema requires it
          id           int32 in the schema, int64 here
          email        required in the schema, nullable here
          address.zip  only here, the schema lacks it
          tags         only here, the schema lacks it
          at           only here, the schema lacks it

        input 1
          zip  int32 in the schema, string here (no common type)

        input 2
          no fields in common with the schema
            the schema: id, email, address, zip, x
            here: phone

      Pass a schema every input fits (schema: :union makes one), or schema: :intersect to keep only
      the fields all inputs have.
    MESSAGE
    assert_equal [0, 0, 0, 0, 0, 0, 1, 2], error.conflicts.map(&:input)
    assert_equal [nil, "int64", "nullable", nil, nil, nil, "string", "phone"], error.conflicts.map(&:right)
    error = assert_raises(Herringbone::IncompatibleSchema) { combine([file(0...10)], schema: Herringbone::Schema.define { |s| s.int64 :id, null: false }) }
    assert_match(/\AThe input does not fit the schema \(given as schema:\):\n/, error.message)
  end

  def test_different_field_ids_do_not_combine
    a = write_to_string(Herringbone::Schema.define { |s| s.int64 :id, field_id: 1 }, [{"id" => 1}])
    b = write_to_string(Herringbone::Schema.define { |s| s.int64 :id, field_id: 2 }, [{"id" => 2}])
    error = assert_raises(Herringbone::IncompatibleSchema) { combine([a, b]) }
    assert_equal [["id", "field_id 1", "field_id 2", nil]], error.conflicts.map { |c| [c.path, c.left, c.right, c.reason] }
  end

  def test_conflicts_inside_lists_and_maps_name_the_member
    a = write_to_string(Herringbone::Schema.define { |s|
      s.list :tags, :int32
      s.map :scores, :string, :int32
      s.map :names, :int32, :string
    }, [{"tags" => [1], "scores" => {"a" => 1}, "names" => {1 => "a"}}])
    b = write_to_string(Herringbone::Schema.define { |s|
      s.list :tags, :string
      s.map :scores, :string, :string
      s.map :names, :string, :string
    }, [{"tags" => ["x"], "scores" => {"a" => "b"}, "names" => {"1" => "a"}}])
    error = assert_raises(Herringbone::IncompatibleSchema) { combine([a, b]) }
    assert_equal ["tags.element", "scores.value", "names.key"], error.conflicts.map(&:path)
  end

  def test_timestamps_in_another_unit_are_encoded_again
    millis = Herringbone::Schema.define { |s| s.local_timestamp :at, unit: :millis }
    micros = Herringbone::Schema.define { |s| s.local_timestamp :at, unit: :micros }
    at = Time.utc(2026, 1, 2, 3, 4, 5.678r)
    out, report = combine([write_to_string(millis, [{"at" => at}]), write_to_string(micros, [{"at" => at}])], schema: :union)
    assert_equal({copied: 1, rewritten: 1}, report.row_groups)
    assert_equal [at, at], reader_for(out).read.map { |r| r["at"].utc }
  end

  def test_combine_with_a_union_schema_widens_types
    narrow = Herringbone::Schema.define do |s|
      s.int32 :id, null: false
      s.int8 :score
      s.timestamp :at, unit: :millis
      s.struct(:address) { |a| a.string :city }
      s.list :tags, :string
    end
    wide = Herringbone::Schema.define do |s|
      s.int64 :id, null: false
      s.uint16 :score
      s.timestamp :at, unit: :micros
      s.struct(:address) { |a|
        a.string :city
        a.string :zip
      }
      s.list :tags, :binary
    end
    at = Time.utc(2026, 10, 9, 12, 0, 0, 123_000)
    a = write_to_string(narrow, [{"id" => 1, "score" => -3, "at" => at, "address" => {"city" => "Lyon"}, "tags" => ["x"]}])
    b = write_to_string(wide, [{"id" => 2**40, "score" => 65_535, "at" => at + Rational(1, 1_000_000), "address" => {"zip" => "69001"}, "tags" => ["\xFF".b]}])
    out, report = combine([a, b], schema: :union)
    assert_equal({copied: 1, rewritten: 1}, report.row_groups, "b has the union's types already")
    assert_well_formed out
    # Widening the annotation alone keeps the bytes, so those chunks of a are still copied
    %w[score address.city tags.list.element].each do |path|
      assert_equal pages(a, 0, path), pages(out, 0, path), path
    end
    %w[id at].each { |path| refute_equal pages(a, 0, path), pages(out, 0, path), path }
    read = reader_for(out).read
    assert_equal [1, 2**40], read.map { |r| r["id"] }
    assert_equal [-3, 65_535], read.map { |r| r["score"] }
    assert_equal [at, at + Rational(1, 1_000_000)], read.map { |r| r["at"] }
    assert_equal [{"city" => "Lyon", "zip" => nil}, {"city" => nil, "zip" => "69001"}], read.map { |r| r["address"] }
    assert_equal [["x"], ["\xFF".b]], read.map { |r| r["tags"] }
  end

  def test_list_elements_named_another_way_are_still_copied
    ours = Herringbone::Schema.define { |s| s.list :tags, :string }
    a = write_to_string(ours, [{"tags" => %w[a b]}])
    b = write_to_string(pyarrow_list_schema, [{"tags" => ["c", nil]}, {"tags" => nil}])
    out, report = combine([a, b], schema: :union)
    assert_equal ours, reader_for(out).schema
    assert_equal({copied: 2, rewritten: 0}, report.row_groups)
    assert_equal pages(b, 0, "tags.list.item"), pages(out, 1, "tags.list.element")
    assert_equal [%w[tags list element]] * 2, reader_for(out).row_groups.map { |rg| rg.columns[0].meta_data.path_in_schema }
    assert_equal [%w[a b], ["c", nil], nil], reader_for(out).read.map { |r| r["tags"] }
  end

  def test_a_schema_storing_the_same_values_another_way_fits
    a = write_to_string(Herringbone::Schema.define { |s| s.list :tags, :string }, [{"tags" => %w[a b]}])
    out, report = combine([a], schema: pyarrow_list_schema)
    assert_equal({copied: 1, rewritten: 0}, report.row_groups)
    assert_equal [{"tags" => %w[a b]}], reader_for(out).read

    fixed = Herringbone::Schema.define { |s| s.decimal :price, precision: 8, scale: 2, physical: :fixed }
    b = write_to_string(fixed, [{"price" => BigDecimal("12.34")}])
    out, report = combine([b], schema: Herringbone::Schema.define { |s| s.decimal :price, precision: 8, scale: 2 })
    assert_equal({copied: 0, rewritten: 1}, report.row_groups, "the physical type differs, the values do not")
    assert_equal [{"price" => BigDecimal("12.34")}], reader_for(out).read
  end

  def test_columns_that_become_nullable_are_encoded_again
    required = Herringbone::Schema.define do |s|
      s.struct(:address, null: false) { |a| a.string :city }
      s.string :name
    end
    optional = Herringbone::Schema.define do |s|
      s.struct(:address) { |a| a.string :city }
      s.string :name
    end
    a = write_to_string(required, [{"address" => {"city" => "Lyon"}, "name" => "x"}])
    out, report = combine([a], schema: optional)
    assert_equal({copied: 0, rewritten: 1}, report.row_groups)
    refute_equal pages(a, 0, "address.city"), pages(out, 0, "address.city"), "a definition level more"
    assert_equal pages(a, 0, "name"), pages(out, 0, "name")
    assert_equal [{"address" => {"city" => "Lyon"}, "name" => "x"}], reader_for(out).read
  end

  def test_combine_argument_errors
    assert_raises(ArgumentError) { combine([]) }
    error = assert_raises(ArgumentError) { Herringbone.combine(StringIO.new(file(0...10)), StringIO.new) }
    assert_match "takes an Enumerable of IOs or Herringbone::Readers", error.message
    assert_raises(ArgumentError) { Herringbone.combine(reader_for(file(0...10)), StringIO.new) }
    unseekable = Object.new
    def unseekable.read(*) = nil
    error = assert_raises(ArgumentError) { Herringbone.combine([unseekable], StringIO.new) }
    assert_match "Input 0 is a Object, not an IO or a Herringbone::Reader", error.message
    error = assert_raises(ArgumentError) { Herringbone.combine([StringIO.new(file(0...10)), "b.parquet"], StringIO.new) }
    assert_equal "Input 1 is a String, not an IO or a Herringbone::Reader; Herringbone does not open files by path, " \
      "pass File.open(path, \"rb\")", error.message
    error = assert_raises(ArgumentError) { combine([file(0...10)], schema: :everything) }
    assert_match "schema: takes :union, :intersect or a Herringbone::Schema", error.message
    error = assert_raises(ArgumentError) { combine([file(0...10)], row_group_rows: 5) }
    assert_match "row_group_rows", error.message
  end

  def test_readers_and_enumerators_as_inputs
    a = file(0...100)
    b = file(100...150)
    reader = Herringbone::Reader.new(StringIO.new(b), keys: :symbol, time_zone: "+05:00")
    narrow = write_to_string(Herringbone::Schema.define { |s| s.int64 :id, null: false }, [{"id" => 999}])
    inputs = [StringIO.new(a), reader, Herringbone::Reader.new(StringIO.new(narrow))].each
    out = StringIO.new("".b)
    report = Herringbone.combine(inputs, out, schema: :union)
    assert_equal 151, report.rows
    expected = rows(0...150) + [{"id" => 999, "email" => nil, "address" => nil, "tags" => nil, "at" => nil}]
    assert_roundtrip SCHEMA, expected, out.string, "a Reader's own read options do not change what is written"
  end

  def test_combine_re_encodes_with_codecs_of_the_source
    a = file(0...100, compression: :gzip)
    b = write_to_string(Herringbone::Schema.define { |s| s.int64 :id }, [{"id" => 5}], compression: :gzip)
    out, = combine([a, b], schema: :union)
    codecs = reader_for(out).row_groups.map { |rg| rg.columns.map { |c| c.meta_data.codec } }
    assert_equal [F::Codec::GZIP] * 6, codecs[0], "the widened id of input 0 keeps its codec"
    assert_equal [F::Codec::GZIP] + [F::Codec::SNAPPY] * 5, codecs[1], "columns of nulls take the writer's codec"
    out, = combine([a, b], schema: :union, compression: :none)
    assert_equal F::Codec::UNCOMPRESSED, reader_for(out).row_groups[0].columns[0].meta_data.codec
    assert_equal F::Codec::GZIP, reader_for(out).row_groups[0].columns[1].meta_data.codec, "copied as it is"
  end

  def test_corrupt_page_header_raises
    a = file(0...100)
    meta = reader_for(a).row_groups[0].columns[0].meta_data
    a = a.dup
    a[meta.data_page_offset, 8] = "\xFF".b * 8
    error = assert_raises(Herringbone::FormatError) { combine([a]) } # used to retry forever at the end of the file
    assert_match "Corrupt page header in id", error.message
  end

  # --- Encryption ---

  def test_the_output_is_encrypted_like_the_inputs
    encrypted = file(0...100, encryption: {footer_key: KEY})
    out, report = combine([file(100...200), encrypted], decryption: {footer_key: KEY})
    assert_equal({copied: 0, rewritten: 2}, report.row_groups, "plaintext chunks are encrypted too")
    assert_raises(Herringbone::DecryptionError) { reader_for(out) }
    reader = Herringbone::Reader.new(StringIO.new(out), decryption: {footer_key: KEY})
    assert_equal canonical_lines(SCHEMA, rows(100...200) + rows(0...100)), canonical_lines(SCHEMA, reader.read)
    assert reader.encryption[:columns].values.all? { |c| c[:key] == :footer }
    assert reader.bloom_filter(0, "email"), "encoded again, email keeps its bloom filter"
    assert_raises(Herringbone::DecryptionError) { combine([encrypted]) }

    out, report = combine([file(100...200), encrypted], decryption: {footer_key: KEY}, encryption: false)
    assert_equal({copied: 1, rewritten: 1}, report.row_groups, "plaintext chunks are copied into a plaintext file")
    assert_well_formed out
    assert_roundtrip SCHEMA, rows(100...200) + rows(0...100), out
    key = Herringbone::Key.generate
    out, = combine([file(100...200), encrypted], decryption: {footer_key: KEY}, encryption: key)
    reader = Herringbone::Reader.new(StringIO.new(out), decryption: key)
    assert_equal canonical_lines(SCHEMA, rows(100...200) + rows(0...100)), canonical_lines(SCHEMA, reader.read)
  end

  def test_column_keys_are_inherited
    settings = {footer_key: KEY, columns: {"email" => "E" * 16}, plaintext_footer: true}
    keys = {footer_key: KEY, columns: {"email" => "E" * 16}}
    a = file(0...100, encryption: settings)
    b = file(100...150, encryption: settings)
    out, = combine([a, b, file(150...160)], decryption: keys)
    reader = Herringbone::Reader.new(StringIO.new(out), decryption: keys)
    assert_equal canonical_lines(SCHEMA, rows(0...160)), canonical_lines(SCHEMA, reader.read)
    assert_equal :plaintext, reader.encryption[:footer]
    assert_equal :column, reader.encryption[:columns]["email"][:key]
    assert_equal pages(a, 0, "id"), pages(out, 0, "id"), "unencrypted columns of encrypted inputs are still copied"
    error = assert_raises(Herringbone::DecryptionError) { combine([a], decryption: {footer_key: KEY}) }
    assert_match "needs the key of email", error.message
  end

  def test_inputs_with_different_column_keys_or_aad_prefixes_need_encryption_for_the_output
    a = file(0...10, encryption: {footer_key: KEY, columns: {"email" => "E" * 16}, aad_prefix: "a"})
    b = file(10...20, encryption: {footer_key: KEY, columns: {"email" => "F" * 16}, aad_prefix: "b"})
    readers = [Herringbone::Reader.new(StringIO.new(a), decryption: {footer_key: KEY, columns: {"email" => "E" * 16}}),
      Herringbone::Reader.new(StringIO.new(b), decryption: {footer_key: KEY, columns: {"email" => "F" * 16}})]
    error = assert_raises(ArgumentError) { Herringbone.combine(readers, StringIO.new) }
    assert_equal <<~MESSAGE.chomp, error.message
      The encrypted inputs are encrypted differently, so there is no "encrypted like the inputs":

        AAD prefix differs: input 0 / input 1
        email is encrypted with another key in input 1 than in input 0

      Pass encryption: for the output (a Herringbone::Key or an EncryptionConfiguration), or
      encryption: false to write it in plaintext.
    MESSAGE
  end

  def test_inputs_encrypted_differently_need_encryption_for_the_output
    other_key = "O" * 16
    a = file(0...100, encryption: {footer_key: KEY})
    b = file(100...150, encryption: {footer_key: other_key, algorithm: :aes_gcm_ctr})
    # Each Reader brings its own key
    readers = -> { [Herringbone::Reader.new(StringIO.new(a), decryption: {footer_key: KEY}), Herringbone::Reader.new(StringIO.new(b), decryption: {footer_key: other_key})] }
    error = assert_raises(ArgumentError) { Herringbone.combine(readers.call, StringIO.new) }
    assert_equal <<~MESSAGE.chomp, error.message
      The encrypted inputs are encrypted differently, so there is no "encrypted like the inputs":

        footer key differs: input 0 / input 1
        algorithm differs: input 0 (:aes_gcm) / input 1 (:aes_gcm_ctr)

      Pass encryption: for the output (a Herringbone::Key or an EncryptionConfiguration), or
      encryption: false to write it in plaintext.
    MESSAGE
    out = StringIO.new("".b)
    Herringbone.combine(readers.call, out, encryption: false)
    assert_equal canonical_lines(SCHEMA, rows(0...150)), canonical_lines(SCHEMA, reader_for(out.string).read)
  end

  def test_columns_encrypted_with_the_footer_key_are_inherited
    settings = {footer_key: KEY, columns: {"email" => :footer}}
    out, = combine([file(0...100, encryption: settings)], decryption: {footer_key: KEY})
    reader = Herringbone::Reader.new(StringIO.new(out), decryption: {footer_key: KEY})
    assert_equal ["email"], reader.encryption[:columns].keys
    assert_equal canonical_lines(SCHEMA, rows(0...100)), canonical_lines(SCHEMA, reader.read)
  end

  def test_only_encrypted_columns_are_re_encoded
    a = file(0...100)
    out, = combine([a], encryption: {footer_key: KEY, columns: {"email" => "E" * 16}, plaintext_footer: true})
    assert_equal pages(a, 0, "address.zip"), pages(out, 0, "address.zip")
    refute_equal pages(a, 0, "email"), pages(out, 0, "email")
    reader = Herringbone::Reader.new(StringIO.new(out), decryption: {footer_key: KEY, columns: {"email" => "E" * 16}})
    assert_equal canonical_lines(SCHEMA, rows(0...100)), canonical_lines(SCHEMA, reader.read)
  end

  # --- Files from other writers ---

  # Files written by pyarrow, parquet-mr and others combine with themselves
  def test_fixtures_combine_with_themselves
    paths = Dir[File.join(FIXTURES_DIR, "generated", "*.parquet")] +
      %w[alltypes_plain.parquet alltypes_dictionary.parquet nested_structs.rust.parquet dict-page-offset-zero.parquet
        data_index_bloom_encoding_stats.parquet datapage_v2.snappy.parquet nulls.snappy.parquet].map { |f| File.join(FIXTURES_DIR, "parquet-testing", f) }
    paths.each do |path|
      bytes = File.binread(path)
      reader = reader_for(bytes)
      begin
        original = reader.read
      rescue Herringbone::UnsupportedError
        next # a codec gem this run goes without
      end
      name = File.basename(path)
      out, report = combine([bytes, bytes])
      assert_equal 2 * original.size, report.rows, name
      assert_well_formed out, name
      expected = (original + original).map { |r| Canonical.dump(Canonical.row(reader.schema, r)) }
      assert_equal expected, reader_for(out).read.map { |r| Canonical.dump(Canonical.row(reader.schema, r)) }, name
    end
  end

  def test_pyarrow_reads_combined_files
    python = ENV["HERRINGBONE_PYTHON"]
    skip "HERRINGBONE_PYTHON is not set" if python.nil? || python.empty?
    dump = File.expand_path("support/pyarrow_dump.py", __dir__)
    _, status = Open3.capture2e(python, dump, "--check")
    skip "#{python} cannot import pyarrow" unless status.success?
    narrow = Herringbone::Schema.define { |s| s.int64 :id, null: false }
    a = file(0...250)
    b = write_to_string(narrow, [{"id" => 1000}])
    Dir.mktmpdir do |dir|
      same = File.join(dir, "same.parquet")
      union = File.join(dir, "union.parquet")
      File.binwrite(same, combine([a, file(250...300)]).first)
      File.binwrite(union, combine([a, b], schema: SCHEMA + narrow).first)
      out, err, st = Open3.capture3(python, dump, same, union)
      assert st.success?, err
      results = JSON.parse(out)
      {same => rows(0...300), union => rows(0...250) + [{"id" => 1000}]}.each do |path, expected|
        r = results.fetch(path)
        assert_nil r["error"], path
        assert_nil r["checksum"], path
        assert_equal [], r["stats_errors"], path
        assert_equal expected.size, r["num_rows"]
        assert_equal expected.map { |row| row["id"] }, r["rows"].map { |row| row["id"] }
        assert_equal expected.map { |row| row["email"] }, r["rows"].map { |row| row["email"] }
        assert_equal expected.map { |row| row["tags"] }, r["rows"].map { |row| row["tags"] }
      end
    end
  end
end
