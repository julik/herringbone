# frozen_string_literal: true

require "json"

module ZstdCorpus
  KINDS = %w[text json].freeze
  ROWS = 2000
  WORDS = %w[customer parcel invoice service update delivered pending warehouse account
    requested confirmed address balance payment shipment Tuesday local priority].freeze

  def self.path(kind) = File.join(__dir__, "corpus", "zstd-#{kind}.parquet")

  def self.bytes(kind) = File.binread(path(kind))

  def self.expected(kind, index)
    row = {"id" => index, "bucket" => index % 97, "amount" => (index % 100_003) / 100.0}
    row["payload"] = if kind == "text"
      words = 20.times.map { |n| WORDS[((index + 17) * (n + 3) + index / (n + 1)) % WORDS.length] }
      "Order #{index}: #{words.join(" ")}. Reference #{(index * 7919) % 1_000_003}; café delivery."
    else
      JSON.generate(id: index, customer: "user#{index % 7919}", active: index.even?,
        tags: [WORDS[index % WORDS.length], WORDS[(index / 7) % WORDS.length]],
        message: "Shipment #{index} is #{index.even? ? "confirmed" : "pending"}", total: row["amount"])
    end
    row
  end

  def self.generate!
    require "zstd-ruby"
    schema = Herringbone::Schema.define do |s|
      s.int64 :id, null: false
      s.int32 :bucket, null: false
      s.double :amount, null: false
      s.string :payload, null: false
    end
    KINDS.each do |kind|
      File.open(path(kind), "wb") do |io|
        Herringbone::Writer.open(io, schema, compression: :zstd, compression_level: 3,
          page_rows: 256, row_group_rows: 500) do |writer|
          ROWS.times { |index| writer << expected(kind, index) }
        end
      end
    end
  end
end
