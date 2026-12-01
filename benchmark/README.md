# Corpus benchmarks

From the repository root:

```sh
ruby benchmark/suite.rb
ruby benchmark/suite.rb ../baseline/lib ./lib
ruby benchmark/suite.rb --long ../baseline/lib ./lib
```

With no paths, the suite benchmarks this checkout. Otherwise, the first `lib/`
directory is the baseline. Each trial starts a fresh Ruby interpreter loading
only its selected library. Trials alternate sequentially between libraries.
All use the shipped pure-Ruby Snappy backend and the same input files.

The default uses 20,000 rows and five repetitions per scenario, aiming for roughly
30 seconds per library; comparisons take longer. `--long` uses one million rows
and five repetitions with no time cap. Write inputs are fully materialized before
timing, so long runs need more memory.

## Options

- `--corpus DIR`: override the shared input location.
- `--output DIR`: save logs in a new or empty directory; otherwise retain a unique
  temporary directory and print its path.
- `--long`: run the larger workload.
- `--help`: print usage.

By default, inputs live under `$(git rev-parse --git-common-dir)/benchmark/`,
shared by all worktrees. Settings select separate cache directories. Generation
is locked; inputs are checked by row count. If the recipe changes, remove the
printed corpus directory or choose a fresh `--corpus` directory to regenerate.
These generated inputs are not committed.

## Scenarios

- Typed and coercible writes.
- Reads as individual rows, row batches, columnar batches and selected columns.
- Selected-row replacement, whole-column replacement and deletion.
- Combining identical schemas, schema union and schema intersection.

Inputs include numeric, text, binary and temporal columns, nulls and older
schemas. Four disjoint shards and two older-schema variants exercise both
compatible copying and schema reconciliation.

## Results

Check `summary.json` for overall success. `results.jsonl` retains each job's
measurements, stderr and exit status. Failed output remains for inspection;
successful temporary output is removed. Independent jobs continue after failures.

The terminal prints a Markdown table, for example (illustrative numbers):

| Scenario | Library | Min seconds | Rows/s | Allocations | Peak RSS MiB | Delta | Samples |
|---|---|---:|---:|---:|---:|---:|---:|
| read | /baseline/lib | 0.200 | 100000 | 300000 | 70.0 | +0.0% | 5/5 |
| read | /candidate/lib | 0.180 | 111111 | 280000 | 68.0 | -10.0% | 5/5 |

Time is the minimum successful sample; negative delta means faster than baseline.
Allocations come from that fastest sample. Peak RSS is the maximum worker peak
across successful samples, including startup, input materialization and checking.
Missing RSS support is shown as `n/a`. Incomplete sample counts or failed jobs
invalidate the overall run even when a timing is available.

Operation wall time, CPU and allocations exclude input materialization and output
validation. Full command time includes preparation and validation. Only row counts
are checked; this is not a substitute for the library's correctness tests.
Filesystem caches are not flushed, writes are not fsynced and all repetitions
are retained. Set JIT options through `RUBYOPT` so every worker inherits them. Flags passed
only to the parent Ruby command are not forwarded to workers.
