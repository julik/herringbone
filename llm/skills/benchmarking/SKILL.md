---
name: benchmarking
description: Compare Herringbone performance across Git worktrees and prepare benchmark results for a performance PR.
---

# Benchmarking

Use the candidate checkout's harness for every library in a comparison. Find
existing worktrees with `git worktree list --porcelain`. For a PR baseline, use
its merge base with the target branch; create a detached temporary worktree if
one does not already exist. Preserve dirty worktrees.

Run from the candidate checkout, putting the baseline first:

```sh
ruby benchmark/suite.rb /path/to/baseline/lib /path/to/candidate/lib
```

The suite shares generated inputs beneath the harness repository's Git common
directory. It alternates fresh processes sequentially; do not run competing
benchmarks simultaneously on the same machine. Use the same Ruby, dependencies
and JIT settings for both. `--long` increases rows without imposing a timeout;
materialized write inputs need substantially more memory.

Read `summary.json` and inspect failures in `results.jsonl` before interpreting
changes. Minimum elapsed time determines the time delta; negative is faster.
Allocations come from the fastest sample; peak RSS is the maximum across trial
processes, including setup, materialized inputs and validation. Check sample
counts. A partial comparison is not a successful run.

Prepare the Markdown table for the PR with the library revisions, Ruby version,
JIT settings, machine, command and total runtime. Avoid attributing small timing
changes to the code without repeated evidence. Obtain authorization before
posting results. Remove only temporary worktrees created for this comparison.
