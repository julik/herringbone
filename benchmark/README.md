# Standalone benchmarks

Scripts that measure Herringbone against something other than itself, or in a setting a worker
process cannot reach. For guarding against regressions between two versions of the library, see
[duel/README.md](../duel/README.md) instead: `rake duel` compares a change with its baseline and
fails when it is slower.

These are run by hand, print absolute numbers, and need a bundle of their own, because the
comparison gem must never become a dependency of Herringbone:

```sh
cd benchmark
bundle install
bundle exec ruby compare_parquet_ruby.rb
```

| Script | What it measures |
|---|---|
| `compare_parquet_ruby.rb` | Herringbone against [parquet-ruby](https://github.com/njaremko/parquet-ruby) (Rust) |
| `streaming_read.rb` | Reading a large file without holding it in memory |
| `rails_export.rb` | Exporting ActiveRecord rows |
| `s3_upload_stream.rb` | Writing straight to S3 through a streaming upload |
| `numo_read.rb` | Reading into Numo narrays (optional `numo-narray-alt`) |
| `bloom_filters.rb` | Building and probing bloom filters |
| `dataset.rb` | The Rails-shaped dataset the others share |

`RESULTS.md` records what they printed, with the machine, Ruby and versions that produced it. Those
numbers are a snapshot and go stale; nothing checks them.
