# frozen_string_literal: true

source "https://rubygems.org"

gemspec

gem "minitest", "~> 5.0"
gem "rake"

group :development do
  # Performance regression guard (`rake duel`, and the perf workflow). Needs Ruby 3.4+, so older
  # Rubies go without it; stackprof gives it the CPU profiles it points at a regression with.
  # Pinned exactly: duel is pre-1.0, and .github/workflows/perf.yml calls its reusable workflow at
  # the matching tag, so a floating gem would drift away from the workflow running it
  gem "duel", "0.3.1" if RUBY_VERSION >= "3.4"
  gem "stackprof", "0.2.27" if RUBY_VERSION >= "3.4"
  # Mutation testing (`bundle exec mutineer run`, config in .mutineer.yml). Needs Ruby 3.4+
  gem "mutineer", "1.11.0", require: false if RUBY_VERSION >= "3.4"
  # Pinned exactly so a new Standard release can't start failing lint on its own; bump deliberately
  gem "standard", "1.56.0"
  # Checks the YARD docs (`rake yard:lint`). Needs Ruby 3.3+, so older Rubies go without it
  gem "yard-lint", "1.12.0" if RUBY_VERSION >= "3.3"
  # Generates rbi/ and rbs/ from the YARD docs (`rake types`)
  gem "sord", "7.1.0" if RUBY_VERSION >= "3.3"
  # sord reads the rbi/ of every gem in the bundle, and its parser (parlour 9.1.2) fails on the
  # files prism 2 ships ("node after a sig must be a method definition")
  gem "prism", "< 2" if RUBY_VERSION >= "3.3"
end

group :test do
  # Optional: only used by test/active_record_test.rb, which skips without them
  gem "activerecord", ">= 7.0", "< 9"
  gem "sqlite3", ">= 1.6"
end

# Optional compression libraries. Herringbone requires them on first use of ZSTD / Brotli.
# CI also runs the suite with BUNDLE_WITHOUT=codecs to check the behaviour without them.
group :codecs do
  gem "zstd-ruby"
  gem "brotli"
end

# Optional native XXH64 for bloom filters. Herringbone uses it when it can be required and falls
# back to pure Ruby otherwise. CI also runs the suite with BUNDLE_WITHOUT=codecs:speedups.
group :speedups do
  gem "xxhash"
end

# Optional: native Snappy (libsnappy), used automatically when it loads. Building it needs a
# system libsnappy (brew install snappy / apt-get install libsnappy-dev) or cmake, so it is only
# installed on request: `bundle config set --local with snappy` (CI sets BUNDLE_WITH=snappy).
group :snappy, optional: true do
  gem "snappy"
end

# Optional: Herringbone requires "numo/narray" on first use of read(as: :numo) / each_batch(as: :numo).
# numo-narray-alt is the maintained fork that Rover and ankane's ML gems depend on (plain
# numo-narray works too). CI also runs the suite with BUNDLE_WITHOUT=codecs:speedups:numo.
group :numo do
  gem "numo-narray-alt"
end
