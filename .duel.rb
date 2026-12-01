# frozen_string_literal: true

# Duel's configuration: https://github.com/sferik/duel-ruby/blob/main/docs/configuration.md
#
# The conventions already fit: the benchmarks are duel/**/*_duel.rb, each version's lib/ goes first
# on the load path and herringbone is required from it, a change is compared when it touches lib/
# (or the benchmarks, or this file), and releases are tagged v*. This file is the candidate's, and
# every worker loads it, so what it sets applies to both versions.
Duel.configure do |c|
  # Both versions measure the same codecs. The native snappy gem is only installed on request
  # (BUNDLE_WITH=snappy), so without this a comparison would depend on who was running it, and
  # libsnappy's time would count as the library's. Eager loading keeps autoload off the first
  # sample, where it would be one version's cost and not the other's.
  c.in_worker do
    Herringbone::Codecs::Snappy.backend = :ruby
    Herringbone.eager_load!
  end
end
