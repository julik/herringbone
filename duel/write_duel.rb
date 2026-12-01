# frozen_string_literal: true

require_relative "duel_helper"

# The rows and the schema are built in once: what is measured is the writer, not the recipe.

duel "write: typed rows" do
  once do
    @schema = Corpus.schema
    @rows = Corpus.rows(0)
  end
  Scenarios.write(@schema, @rows)
end

duel "write: coercible rows" do
  once do
    @schema = Corpus.schema
    @rows = Corpus.rows(0, coercible: true)
  end
  Scenarios.write(@schema, @rows)
end
