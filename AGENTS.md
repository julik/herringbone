# Instructions for agents

## Ruby comments

Follow the skill in [llm/skills/ruby-commenting](llm/skills/ruby-commenting/SKILL.md) (read its
[exemplars](llm/skills/ruby-commenting/exemplars.md) too) for implementation comments in Ruby: no
comment unless the code can't say it, and terse when there is one. It doesn't cover YARD, which
documents every method here, private ones included (`bundle exec rake yard:lint` checks it).
Claude Code picks the skill up through the symlink in `.claude/skills/`.

Mark what users are not meant to call with `@api private`: classes and modules that only the
library uses (YARD carries the tag down to everything inside them, so a public struct nested in
one gets `@api public`), and public methods kept public only for other parts of the library.
Private methods need no tag.

## Loading

`lib/herringbone.rb` loads nothing but StringIO and the version: every other file is autoloaded
(`autoload` in `lib/herringbone.rb`, or in the file of the class it belongs to, like
`Reader::Filter`). A new file gets an `autoload` entry, not a `require_relative`; reopening a
class from another file (as `reader/bloom_filters.rb` does) is required by that class's own file.
`test/autoload_test.rb` checks that `Herringbone.eager_load!` reaches every file under `lib/`.

## Type signatures

`rbi/herringbone.rbi` and `sig/herringbone.rbs` are generated from the YARD docs by
[sord](https://github.com/AaronC81/sord) with `bundle exec rake types` (also part of the default
`rake`), which then checks the RBS with `rbs validate`. Both are packaged in the gem. Never edit
them by hand. When a change touches a signature or a doc comment in `lib/`, regenerate them and
commit the result before pushing a PR; CI fails when they are out of date. They leave out
constants and declare `VERSION` as a plain `String`, so bumping the version needs no regeneration.
`sig/manifest.yaml` is written by hand: it lists the standard libraries the RBS refers to, as
`RBS_LIBRARIES` in the `Rakefile` does.

## Benchmarks

`duel/` holds the performance benchmarks, which [Duel](https://github.com/sferik/duel-ruby) runs on
two versions of the library and fails when the candidate is slower. Read `duel/README.md` before
touching them, and follow the skill in [llm/skills/benchmarking](llm/skills/benchmarking/SKILL.md)
when comparing versions. For a benchmark-only change, `bundle exec duel --force` compares identical
library code, and that is the check such a change has to clear: `--force` only bypasses change
detection, so once `lib/` differs it compares against the real baseline like any other run. The
benchmarks measure both versions, so they may only use API the baseline also has. Duel needs Ruby
3.4+ and is in the bundle only there; `rake` and `rake test` work without it.

`benchmark/` is a different thing: hand-run scripts that measure Herringbone against other
libraries or in settings Duel cannot reach, with a bundle of their own. Nothing checks them.

## CHANGELOG

`CHANGELOG.md` lists user-visible changes per version, newest first. Add the entry in the same
commit or PR as the change itself.

- Changes that are not released yet go under `## Unreleased` at the top. Do not bump the version
  or invent a version heading for them. On release, `## Unreleased` is renamed to the new version
  (`## 0.4.0`, matching `lib/herringbone/version.rb` and the `v0.4.0` tag).
- One bullet per change, one sentence (two at most), ending with a period. Terse: say what a user
  can now do or what behaves differently, not how it was implemented.
- Lead with the public name in backticks when there is one: `` `Herringbone::SimpleWriter`: ... ``,
  `` `read(as: :numo)` and `each_batch(as: :numo)` return ... ``, `` `herringbone inspect ...` ``.
- Name the optional gem a feature needs, in backticks: "(optional `numo-narray-alt`)".
- Give a number when a speedup was measured, once: "27x faster compression".
- Mark incompatible changes with `**Breaking:**` and say what replaces the old API:
  "**Breaking:** `herringbone inspect` takes `--format=text|json|html` instead of `--json`/`--html`."
  Put them after the other entries of their version.
- Leave out what users never see: CI, linting, tests, refactors, benchmarks, `llm/` write-ups, and
  README edits that only rephrase.
- Wrap lines at 100 characters, indenting continuation lines by two spaces.

For example:

```markdown
## Unreleased

- `Herringbone.write(io, rows) { json :payload }` declares fields that replace inferred ones.
- `Herringbone.write` without `schema:` reads the rows once, holding back only the first 1000 for
  inference, so cursors and one-shot Enumerators no longer lose rows.
- **Breaking:** `herringbone inspect` takes `--format=text|json|html` instead of `--json`/`--html`.
```
