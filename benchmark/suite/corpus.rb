# frozen_string_literal: true

require "bigdecimal"
require "date"
require "time"
require "json"

module BenchmarkSuite
  class Corpus
    DEFAULT = {
      "rows" => 20_000,
      "runs" => 5,
      "page_bytes" => 16_384,
      "page_rows" => 256,
      "group_rows" => 1000
    }.freeze
    LONG = DEFAULT.merge("rows" => 1_000_000, "runs" => 5).freeze
    SIGNED = %w[int8 int16 int32 int64].freeze
    UNSIGNED = %w[uint8 uint16 uint32 uint64].freeze
    LABELS = {"pending" => 0, "paid" => 1, "shipped" => 2}.freeze
    TEXT = ["Leave the parcel by the door", "東京 — café — مرحبا", "An ordinary customer note"].freeze
    TIMESTAMP_NANOSECONDS = {"millis" => 123_000_000, "micros" => 123_456_000, "nanos" => 123_456_789}.freeze

    attr_reader :directory, :config

    def initialize(directory, config)
      @directory = directory
      @config = config
      positive = config.values.all? { |value| value.is_a?(Integer) && value > 0 }
      unless positive && config.fetch("rows") % 40 == 0
        raise ArgumentError, "positive settings and rows divisible by 40 required"
      end
    end

    def prepare
      FileUtils.mkdir_p(directory)
      File.open(File.join(directory, ".lock"), "w") do |lock|
        lock.flock(File::LOCK_EX)
        settings = File.join(directory, "settings.json")
        if File.exist?(settings)
          raise "corpus settings differ; choose another directory" unless JSON.parse(File.read(settings)) == config.except("runs")
        else
          files.each { |shard, legacy| write(path(shard, legacy: legacy), shard, legacy: legacy) }
          File.write(settings, JSON.generate(config.except("runs")))
        end
        files.each do |shard, legacy|
          verify([path(shard, legacy: legacy)], "read", shards: [shard])
        end
      end
    end

    def write(path, shard, legacy: false, rows: nil)
      File.open(path, "wb") do |io|
        Herringbone::Writer.open(io, schema(legacy), **writer_options) do |writer|
          if rows
            rows.each { |row| writer << row }
          else
            range(shard).each { |index| writer << record(index, legacy: legacy) }
          end
        end
      end
    end

    def verify(paths, scenario, shards: (0...4).to_a)
      count = paths.sum do |path|
        File.open(path, "rb") { |io| Herringbone::Reader.new(io).num_rows }
      end
      wanted = shards.sum { |shard| range(shard).size }
      wanted -= wanted / 10 if scenario == "delete"
      raise "row count mismatch: #{count} != #{wanted}" unless count == wanted

      count
    end

    def schema(legacy = false)
      Herringbone::Schema.define do |schema|
        legacy ? schema.int32(:id, null: false) : schema.int64(:id, null: false)
        schema.int32 :bucket, null: false
        (SIGNED + UNSIGNED).each { |type| schema.public_send(type, type) }
        schema.float :float32
        schema.double :float64
        schema.boolean :enabled
        schema.decimal :amount, precision: 12, scale: 2
        schema.string :email
        schema.string :notes
        schema.enum :status, values: LABELS
        schema.json :document
        schema.binary :bytes
        schema.fixed :fixed, length: 8
        schema.uuid :uuid
        schema.date :day
        schema.time :clock, unit: :micros
        %i[millis micros nanos].each { |unit| schema.timestamp unit, unit: unit }
        schema.string :segment unless legacy
      end
    end

    def record(index, legacy: false, coercible: false)
      row = expected(index, legacy: legacy)
      row["clock"] = Time.utc(2020, 1, 1) + Rational(row["clock"], 1_000_000)
      coercible ? coercible_record(row, index) : row
    end

    def expected(index, legacy: false)
      row = {
        "id" => index,
        "bucket" => index % 10,
        "int8" => index % 128 - 64,
        "int16" => index % 32_768 - 16_384,
        "int32" => index % 8_388_608 - 4_194_304,
        "int64" => -(1 << 40) + index,
        "uint8" => (1 << 7) + index % 127,
        "uint16" => (1 << 15) + index % 127,
        "uint32" => (1 << 31) + index % 127,
        "uint64" => (1 << 63) + index % 127,
        "float32" => (index % 2048 - 1024) / 8.0,
        "float64" => (index % 100_000 - 50_000) / 8.0,
        "enabled" => index.even?,
        "amount" => (index % 11 == 0) ? nil : BigDecimal(index % 100_000 - 50_000) / 100,
        "email" => "user#{index}@example.com",
        "notes" => (index % 7 == 0) ? nil : "#{TEXT[index % 3]}: order #{index}",
        "status" => LABELS.keys[index % 3],
        "document" => JSON.generate(id: index, tags: ["order", nil]),
        "bytes" => [index, index ^ 0xabcdef].pack("VV"),
        "fixed" => [index, 0].pack("VV"),
        "uuid" => format("00000000-0000-0000-0000-%012x", index),
        "day" => Date.new(2020, 1, 1) + index % 365,
        "clock" => (45_000 + index % 60) * 1_000_000 + 123_456
      }
      TIMESTAMP_NANOSECONDS.each do |name, fraction|
        row[name] = Time.at(1_700_000_000 + index, fraction, :nsec).utc
      end
      row["segment"] = index.even? ? "retail" : "business" unless legacy
      row
    end

    def files
      current = (0...4).map { |shard| [shard, false] }
      current + [[0, true], [2, true]]
    end

    def range(shard)
      shard_rows = config.fetch("rows") / 4
      (shard * shard_rows)...((shard + 1) * shard_rows)
    end

    def path(shard, legacy: false)
      File.join(directory, "#{legacy ? "legacy" : "current"}-#{shard}.parquet")
    end

    def writer_options
      {
        compression: :snappy,
        page_bytes: config.fetch("page_bytes"),
        page_rows: config.fetch("page_rows"),
        row_group_rows: config.fetch("group_rows"),
        row_group_bytes: 1 << 30
      }
    end

    private

    def coercible_record(row, index)
      (SIGNED + UNSIGNED + %w[id bucket float32 float64 amount]).each do |field|
        row[field] = row[field].to_s unless row[field].nil?
      end
      row["enabled"] = row["enabled"] ? "yes" : "no"
      row["status"] = LABELS.fetch(row["status"])
      row["document"] = {id: index, tags: ["order", nil]}
      row["uuid"] = row["uuid"].delete("-")
      row["day"] = row["day"].iso8601
      row["clock"] = row["clock"].strftime("%H:%M:%S.%6N")
      TIMESTAMP_NANOSECONDS.each_key { |name| row[name] = row[name].iso8601(9) }
      row
    end
  end
end
