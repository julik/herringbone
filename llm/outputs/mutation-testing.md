# Mutation testing: Mutineer vs mutant

Both tools were set up on their own branch over the same library code (`mutineer` and `mutant`,
both on top of the `bigdecimal` fix the first run turned up) and run over all of `lib/` on an
M-series Mac with 12 cores (8 performance, 4 efficiency), Ruby 3.4.8, one after the other.

Verdict: **Mutineer.** It ran the whole library in 28 minutes with nothing to work around, and its
470 survivors are a list one can actually go through. mutant found more (it tries far more kinds of
mutation) but needed three workarounds, reported 3,104 survivors that are an artefact of how it
patches methods, and had not finished after 7.4 hours.

## Setup

| | Mutineer 1.11.0 | mutant 0.17.1 + mutant-minitest |
|---|---|---|
| Licence | MIT | Commercial; `usage: opensource` is free for public open-source repos |
| Ruby | 3.4+ (Prism) | 3.4 here (parser gem, which warns it only knows 3.4.0-dev syntax) |
| Config | `.mutineer.yml`: `boot:` and the operator list | `mutant.yml`, a `test/support/mutant.rb` that eager-loads, a SimpleCov block in `test_helper.rb` |
| Test selection | Its own per-line coverage map, captured each run (cached in `.mutineer/`) | A SimpleCov `track_tests` recording made beforehand, re-recorded after any change to `lib/` or the tests; `cover` declarations as the fallback |
| Changes to tests | None | `cover` lines in 32 test classes, Ractor tests skipped while recording (starting a Ractor wipes `Coverage`), a `cover` stub on `Minitest::Test` |
| Granularity | Whole test files | Single test methods |
| Timeouts | Left out of the score | Count as kills |

Things that broke with mutant, each fatal to the whole run until worked around:

1. `"\xFF".b` in `codecs/lz4.rb`: the parser gem raises a `SyntaxError` on it, and `ignore:` does
   not help since the file is parsed before matching. `Herringbone*` had to become an explicit list
   of 35 namespaces leaving `Codecs::LZ4` out, so mutant checks nothing in LZ4.
2. `Schema::Merge#label`: Unparser cannot write `"#{"u" unless signed}int#{bits}"` back out. Ignored.
3. Autoload: mutant finds subjects among loaded constants, so it found none until a require file
   called `Herringbone.eager_load!`.

And two that silently skew the result:

4. `module_function`: 16 files use it, which leaves two copies of each method. mutant mutates the
   instance copy (`LZO#copy_match`), the code calls the module copy (`LZO.copy_match`), so nothing
   can kill it: replacing the whole body of `copy_match` with `raise` passes all 10 LZO tests.
   That is 3,104 of its survivors (1,438 in LZO alone). Fixing it means rewriting those modules
   as `extend self`, for the tool's sake.
5. One-line `def x = ...` methods get no tests from the SimpleCov recording; the `cover` fallback
   fixes most, but the recording also credits some lines to the wrong test (`Key#bits` is credited
   to a CLI test that never checks it), which gives false survivors the fallback can't reach.

Also `XXHash::Generator` writes code as the file loads, so neither tool can kill its mutations
(mutineer reloads the file, so it at least runs it); mutant needs it ignored.

## Time

| Phase | Mutineer | mutant |
|---|--:|--:|
| Coverage / recording | 103 s (serial, one test file at a time) | 92 s (`RECORD_TEST_COVERAGE=1 rake test`) |
| Clean check / subject listing | 85 s (serial) | about 4 min (single core, parsing 803 subjects) |
| Mutants | 1,495 s | stopped after 26,585 s at 78,831 of 86,603 (91%) |
| **Total** | **28 min** | **7.5 h, unfinished** |
| Mutants per second | 4.4 | 6.6 at the start, under 1 at the end |

mutant's per-mutation speed is better (single test methods instead of files), but its main process
rewrites the whole result file (234 MB of JSON, gzipped) as it goes and ends up pegged on one core
with the workers idle: in its last hour the time spent in tests grew by about 150 s.

Mutineer's own serial phases (coverage and clean check, 3 minutes) are why the CPU sits low at the
start. A second run reuses the coverage cache.

Machine load moves both results: run alongside mutant's pilot, Mutineer reported 367 survivors and
1,304 timeouts instead of 470 and 1,088, as slow survivors crossed the 10 s timeout.

## Results

| | Mutineer | mutant (91% done) |
|---|--:|--:|
| Mutants | 6,534 | 78,831 of 86,603 |
| Killed | 4,712 | 58,037 |
| Timed out | 1,088 | 10,217 |
| Errored | 113 | - |
| No coverage | 151 | - |
| Survived | **470** | 10,577 |
| of which false (`module_function`) | 0 | 3,104 |
| Real survivors | **470** | **7,473** |
| Score, timeouts left out | 90.9% | 88.6% (false survivors left out) |
| Score, timeouts as kills | 92.5% | 90.1% (false survivors left out) |

Mutineer was limited to five operator groups (arithmetic, comparison, boolean connectors, boolean
literals, statement removal). mutant's "light" set also drops arguments, swaps `||` for `&&` in
strings, removes hash keys, replaces `[]` with `fetch`, removes `freeze` and so on, hence the 13x
mutants.

Per file (mutant leaves LZ4 and ZSTD out, see above):

| File | Mutineer mutants | Mutineer survived | Mutineer score | mutant mutations | mutant survived (real) | mutant false survivors |
|---|--:|--:|--:|--:|--:|--:|
| `herringbone.rb` | 37 | 7 | 80.0% | 521 | 1 | 64 |
| `active_record.rb` | 41 | 4 | 90.2% | 842 | 30 | 72 |
| `bloom_filter.rb` | 233 | 0 | 100.0% | 3084 | 107 | 0 |
| `byte_values.rb` | 55 | 0 | 100.0% | 702 | 42 | 0 |
| `codecs/lz4.rb` | 277 | 21 | 90.5% | - | - | - |
| `codecs/lzo.rb` | 152 | 35 | 76.8% | 1540 | 0 | 1438 |
| `codecs/snappy.rb` | 376 | 3 | 98.6% | 2603 | 0 | 470 |
| `codecs/zstd.rb` | 570 | 134 | 75.3% | - | - | - |
| `combiner.rb` | 155 | 16 | 89.6% | 2759 | 302 | 0 |
| `compression.rb` | 55 | 1 | 97.5% | 1025 | 21 | 37 |
| `encodings/delta.rb` | 131 | 5 | 95.9% | 1511 | 0 | 122 |
| `encodings/plain.rb` | 56 | 0 | 100.0% | 804 | 0 | 0 |
| `encodings/rle.rb` | 188 | 6 | 96.3% | 1822 | 0 | 48 |
| `encryption.rb` | 265 | 27 | 88.4% | 3219 | 499 | 91 |
| `encryption_configuration.rb` | 64 | 3 | 94.1% | 1174 | 218 | 0 |
| `format.rb` | 4 | 0 | 100.0% | 109 | 36 | 0 |
| `inferring_writer.rb` | 68 | 4 | 93.4% | 1105 | 285 | 0 |
| `inspector.rb` | 750 | 43 | 90.8% | 12564 | 2986 | 464 |
| `key.rb` | 17 | 2 | 81.8% | 435 | 140 | 0 |
| `reader.rb` | 389 | 6 | 98.1% | 4923 | 25 | 0 |
| `reader/bloom_filters.rb` | 46 | 9 | 79.1% | 513 | 45 | 0 |
| `reader/chunk_copier.rb` | 80 | 20 | 73.7% | 873 | 207 | 0 |
| `reader/column_chunk_reader.rb` | 218 | 18 | 89.5% | 2183 | 162 | 0 |
| `reader/column_cursor.rb` | 117 | 0 | 100.0% | 886 | 0 | 0 |
| `reader/numo.rb` | 162 | 0 | 100.0% | 2103 | 0 | 93 |
| `reader/page_stream.rb` | 326 | 4 | 98.3% | 3179 | 86 | 0 |
| `reader/scan.rb` | 148 | 6 | 93.6% | 1977 | 39 | 0 |
| `redaction.rb` | 40 | 5 | 87.5% | 611 | 94 | 0 |
| `redaction/rewriter.rb` | 171 | 17 | 90.1% | 2834 | 358 | 0 |
| `restricted_readable_io.rb` | 7 | 0 | 100.0% | 193 | 1 | 0 |
| `schema.rb` | 206 | 0 | 100.0% | 3955 | 431 | 105 |
| `schema/merge.rb` | 114 | 16 | 85.8% | 2441 | 266 | 0 |
| `thrift.rb` | 168 | 0 | 100.0% | 2366 | 64 | 0 |
| `types.rb` | 241 | 7 | 96.1% | 4352 | 0 | 100 |
| `visualizer.rb` | 58 | 22 | 61.4% | 1812 | 700 | 0 |
| `writer.rb` | 486 | 19 | 94.8% | 7305 | 245 | 0 |
| `xxhash.rb` | 63 | 10 | 63.0% | 506 | 83 | 0 |

Mutineer survivors by operator: 195 statement removal, 107 comparison, 83 arithmetic, 46 boolean
literal, 39 boolean connector.

## What the survivors say

The two agree on where the tests are thin: corrupt-input checks in the codecs (90 of ZSTD's 134
survivors are on `raise` lines), the Inspector and Visualizer report text, `ChunkCopier`, `Key`
and the encryption guards. Both found real gaps the suite missed, for example:

- `FileEncryptor#chunk` works with its `row_group > MAX_ORDINAL` guard removed.
- `Cipher#ctr`'s empty-data branch is never exercised.
- `Key#==`, `#hash` and `#inspect` are barely checked.
- Delta and RLE accept some corrupt inputs their checks are meant to refuse.

mutant's extra survivors are mostly low-value: about 3,700 of its 7,473 are in the Inspector and
Visualizer, wording and hash keys of report output (`cols || "?"` to `cols && "?"`, `max_exact:`
dropped from a hash).

Getting the suite to kill everything isn't the goal: some survivors are equivalent mutants (a
`freeze` removed, a bounds check that a later check also catches), and those should be ignored in
the config rather than tested.

## Assessment

Mutineer fits Herringbone better:

- Nothing to work around: it parses all of `lib/` with Prism, reloads files so `module_function`,
  load-time code and autoload all work, and needs no changes to the tests.
- A full run takes half an hour, so it can be run on a branch before a PR; mutant's would take a
  night, and its main process, not the tests, is the bottleneck.
- Its survivor list is short enough to triage, and with five operator groups it mostly finds
  missing checks rather than untested string formatting.

mutant is the stronger tool on paper (per-test selection, a much richer operator set, timeouts as
kills), and its incremental mode would cut the run time for a single change. But the parser gem
lagging Ruby, Unparser's round-trip limits and `module_function` all hit this codebase, and keeping
the SimpleCov recording current is a chore of its own.

How to run it: `bundle exec mutineer run lib --test test` (Ruby 3.4+). To check one file:
`bundle exec mutineer run lib/herringbone/key.rb --test test`.
