---
name: benchmarking
description: Compare Herringbone performance against a baseline with Duel, and prepare benchmark results for a performance PR.
---

# Benchmarking

[Duel](https://github.com/sferik/duel-ruby) owns the comparison: it checks out the baseline, runs
both versions interleaved across worker processes, and decides what is a regression. Do not build
worktrees, time anything by hand, or assemble a results table yourself. Read `duel/README.md` first.

Duel needs Ruby 3.4+. From the repository root:

```sh
bundle exec rake duel                   # against where HEAD left origin/main
bundle exec duel --base v1.0.0          # against a release
bundle exec duel --filter "^write:"     # one area, while iterating
bundle exec duel --markdown report.md   # the report a PR quotes
```

`duel --force` runs a comparison Duel would otherwise skip, because nothing in `lib/` changed or
another run holds the lock. With `lib/` untouched that compares the tree against itself, which is
the check a new or edited benchmark has to clear: it passes only when the benchmarks are sound.
Once `lib/` differs it compares against the real baseline like any other run, so it is not a
self-comparison while a performance change is being worked on.

The benchmarks, the helper and `.duel.rb` come from the working tree and measure both versions, so
only use API the baseline also has — Duel skips a benchmark the baseline cannot run, which silently
drops it from the comparison. Verdicts are ratios with confidence intervals against a baseline
measured in the same run; they are not comparable with a run from another day or another machine.
Do not run competing work on the machine while a comparison is going.

A run reports `same`, a regression, or that it could not settle an interval. Report what it said.
Do not read a trend into `same`, and do not quote a ratio inside the interval as a result. For a
regression, the report already names the CPU hotspots StackProf found; start there.

Adding a benchmark: one `duel` block per scenario in a `duel/*_duel.rb` file, named `"area: what it
does"`, with the work in a `Scenarios` method so `test/duel_benchmarks_test.rb` can check what it
produces. Build inputs in `once`, which is not timed. Keep an iteration in the tens of milliseconds
at most. Changing the corpus recipe means `rake duel:corpus` and committing the result.

For a performance PR, quote Duel's Markdown report and say which Ruby and machine produced it. Get
authorization before posting results.
