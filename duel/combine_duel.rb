# frozen_string_literal: true

require_relative "duel_helper"

duel "combine: identical schemas" do
  once { @inputs = Corpus.current }
  Scenarios.combine(@inputs)
end

duel "combine: schema union" do
  once { @inputs = Corpus.mixed }
  Scenarios.combine(@inputs, schema: :union)
end

duel "combine: schema intersection" do
  once { @inputs = Corpus.mixed }
  Scenarios.combine(@inputs, schema: :intersect)
end
