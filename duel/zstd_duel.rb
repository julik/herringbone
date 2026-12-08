# frozen_string_literal: true

require_relative "duel_helper"
require_relative "zstd_corpus"

ZstdCorpus::KINDS.each do |kind|
  duel "read: zstd #{kind} rows" do
    once do
      raise "ZSTD benchmarks require the pure-Ruby decoder; do not load zstd-ruby" if defined?(::Zstd)
      @input = ZstdCorpus.bytes(kind)
    end
    Scenarios.read_rows(@input)
  end
end
