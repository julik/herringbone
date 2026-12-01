# frozen_string_literal: true

require_relative "duel_helper"

duel "redact: replace selected rows" do
  once { @input = Corpus.bytes(0) }
  Scenarios.replace_rows(@input)
end

duel "redact: replace a whole column" do
  once { @input = Corpus.bytes(0) }
  Scenarios.replace_column(@input)
end

duel "redact: delete selected rows" do
  once { @input = Corpus.bytes(0) }
  Scenarios.delete_rows(@input)
end
