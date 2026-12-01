# frozen_string_literal: true

require_relative "duel_helper"

duel "read: rows" do
  once { @input = Corpus.bytes(0) }
  Scenarios.read_rows(@input)
end

duel "read: row batches" do
  once { @input = Corpus.bytes(0) }
  Scenarios.read_batches(@input)
end

duel "read: columnar batches" do
  once { @input = Corpus.bytes(0) }
  Scenarios.read_columns(@input)
end

duel "read: projected columns" do
  once { @input = Corpus.bytes(0) }
  Scenarios.read_projected(@input)
end
