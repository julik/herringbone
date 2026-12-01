# Benchmarks

[Duel](https://github.com/sferik/duel-ruby) runs these on two versions of the library side by side
and fails when the candidate is slower. It needs Ruby 3.4+, so the gem is only in the bundle there.

```sh
bundle exec rake duel                   # against where HEAD left origin/main
bundle exec duel --base v1.0.0          # against any git ref
bundle exec duel --filter "^read:"      # one area
bundle exec duel --force                # compare even when lib/ has not changed
```

Duel checks out the baseline itself, so there is no worktree to prepare and nothing to pass. The
benchmarks, the helper and `.duel.rb` always come from the working tree: both versions are measured
by the candidate's harness, and a benchmark the baseline cannot run is skipped rather than failing
the run. A pull request gets the same comparison from `.github/workflows/perf.yml`, against the
branch it targets.

## What is measured

| Area | Benchmarks |
|---|---|
| `write:` | typed rows, coercible rows |
| `read:` | rows, row batches, columnar batches, projected columns, pure-Ruby ZSTD text/JSON rows |
| `redact:` | replace selected rows, replace a whole column, delete selected rows |
| `combine:` | identical schemas, schema union, schema intersection |
| `load:` | require the library, eager load every file |

Everything but `load:` runs in a worker that already has the library loaded, and is judged on CPU
time, retired instructions and allocations. The `load:` pair are process benchmarks: a fresh Ruby
for each sample, judged on CPU time and peak memory, guarding the cost and the footprint of the
autoload graph in `lib/herringbone.rb`.

Instructions and allocations are the signals worth having - both are all but noise-free, where CPU
time on this workload often cannot resolve 2% at all. **Instructions come from hardware counters,
which GitHub's runners do not offer**: the Perf workflow judges CPU time and allocations only, with
CPU intervals around three points wide against a 1.02 limit. So allocations carry the guard in CI,
which is tolerable for a pure-Ruby library where almost anything slower also allocates more, but it
has a hole: a regression that costs CPU without allocating can come back `unsettled`, and an
unsettled timing does not fail the run. Treat `unsettled` as something to look into locally, not as
a pass, and do a local run before trusting a green Perf job on a change meant to be faster.

A deliberate 5% slowdown in `Reader#build_rows` (swapping its `while` loop for `each_with_index`)
was caught on all three row-building read benchmarks and not on `read: columnar batches`, which does
not build row hashes. Instructions read 1.053 [1.052, 1.053] and allocations 28689 → 29189, while
CPU time stayed unsettled at [1.013, 1.031] across four confirmation runs. That is the sensitivity
these benchmarks actually have, and where it comes from.

`.duel.rb` pins the Snappy backend to the pure-Ruby one and eager loads before any sample, so a
comparison does not depend on whether the native `snappy` gem happens to be installed, and autoload
never lands on one version's first sample alone.
Each ZSTD scenario rejects a loaded `zstd-ruby` in `once`, so only the pure-Ruby decoder is
measured. Other scenarios can run with `zstd-ruby` loaded.

Inputs and outputs are `StringIO`, not files: what is compared is the library, not the filesystem
cache. Rows, schemas and corpus bytes are built in `once`, which Duel does not time.

## The corpus

`duel/corpus` holds the Parquet inputs the reading, redacting and combining benchmarks read: four
shards under the current schema and two of them again under an older one, so combining has both a
compatible copy and a schema to reconcile. They are committed, because generating them with the
library under test is what Duel's docs warn against — two versions can write different bytes, and
then a read benchmark is not comparing like with like.

`rake duel:corpus` regenerates them from the recipe in `duel_helper.rb`, which covers numeric, text,
binary and temporal types, nulls and the legacy schema. Commit the result. The bytes are not
reproducible across releases: the footer carries the writer's version.

The sizes are tuned for a comparison and not for coverage — a shard is 500 rows, enough to span
several row groups and pages while an iteration stays in the tens of milliseconds. Correctness is
`test/`'s job. `test/duel_benchmarks_test.rb` checks that the committed corpus still matches the
recipe, that every scenario does what its name says, and that every benchmark body runs; it stubs
Duel's DSL, so it runs on every Ruby the gem supports.

`zstd-text.parquet` and `zstd-json.parquet` each contain 2,000 rows, four 500-row groups, and
256-row pages compressed at ZSTD level 3. They reuse the fixed inputs from the sequence-decoder
investigation; `zstd_corpus.rb` holds their recipe. `rake duel:corpus` regenerates them too and
requires `zstd-ruby` for writing. Reading and benchmarking the committed files needs no native gem.
Run just these cases with `bundle exec duel --filter '^read: zstd'`. Their allocation guard is
unchanged, so a CPU improvement that allocates more still fails the comparison.

## Reading a result

A timing is slower when a 99% confidence interval for the candidate-to-baseline ratio sits above
1.02. Anything else is `same`, and a run that cannot resolve an interval says so instead of
guessing. Duel points StackProf at whatever regressed, so the report names the CPU hotspots rather
than leaving the next step to be worked out by hand.

Nothing here is a fixed number to quote: ratios are against the baseline measured in the same run,
on the same machine, interleaved. Do not compare today's seconds with last week's.
