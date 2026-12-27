# Agent instructions

`shire` is a Gleam library for back-office workflows on Erlang and PostgreSQL. An
application writes each workflow as a pure decision; Shire runs it as one
serializable transaction with its receipt, queued work and deadlines.

Read [README.md](README.md) for what it does, and [DESIGN.md](DESIGN.md) before
you change `src/`: it states the guarantees and how each is kept.

| Document | Holds |
| --- | --- |
| [TUTORIAL.md](TUTORIAL.md) | One workflow with memory and PostgreSQL ports |
| [examples/README.md](examples/README.md) | Examples by task and the commands that run them |
| [DESIGN.md](DESIGN.md) | The design: what a turn guarantees, the tables, what Shire cannot check |
| [STORAGE.md](STORAGE.md) | For applications: ports, queries, migrations, shared rules |
| [OPERATIONS.md](OPERATIONS.md) | For operators: releases, monitoring, repairs, erasure |
| [SURFACE.md](SURFACE.md) | The public modules, and why they have this shape |
| [FAILURES.md](FAILURES.md) | Each failure looked at, and the check that shows what happens |
| [RESULTS.md](RESULTS.md) | What was measured, and how |
| [PROPOSALS.md](PROPOSALS.md) | Changes that are open, and gaps left on purpose |
| [RELEASE.md](RELEASE.md) | What 1.0 still needs |

## Layout

| Path | Holds |
| --- | --- |
| `src/shire/` | The public modules. `src/shire/internal/` is not public. |
| `test/` | Unit tests (`*_test.gleam`), and programs that the gate runs on a disposable cluster (`*_check.gleam`) |
| `examples/` | Applications that use the library, each run by the gate; the guides quote them |
| `pilot/` | A packaged application under a restricted database role |
| `consumers/` | Three larger applications, each with its design and a report of what was hard. [`energy`](consumers/energy/README.md) is the most complete. |
| `hosts/` | Several nodes in containers. Only `scripts/hosts` runs it; it needs Docker. |
| `benchmarks/` | Shire beside Commanded and SQL by hand. Only `benchmarks/run` runs it; it needs Docker. |
| `scripts/` | The gate and its tools |

## Commands

Run them in `nix develop`, or with direnv.

| Command | Does |
| --- | --- |
| `gleam test` | the unit tests, without a database |
| `scripts/check` | the whole gate; it starts and removes its own PostgreSQL clusters |
| `scripts/check <part>` | one part of it |
| `scripts/check 2/4` | the share of the second of four machines, as in CI |
| `scripts/qualify` | the gate with 100,000 simulated schedules and the measurements |
| `scripts/generate <project>` | the code of a project's queries, after a change of its SQL |
| `scripts/docs` | Build the API reference with links to this commit |
| `scripts/excerpts` | whether the code in the guides is the code that runs |
| `nix fmt` | formats Gleam, Nix and YAML |
| `nix flake check` | the formatting, and the designs of the three consumers |

## Rules

- Write a failing test first, and see it fail for the right reason.
- Do not weaken a guarantee, or what a check asks, to make the gate pass.
- A guard that a guarantee rests on has a line in `scripts/planted`, which takes
  it out and expects a check to fail.
- What a store does on PostgreSQL it does in memory. `test/both_check.gleam` runs
  the same steps on both.
- Edit a query's `.sql` file and run `scripts/generate`, never `sql.gleam`.
- A change of the public API updates SURFACE.md, a change of a guarantee DESIGN.md.
- Never point a check at a database that it did not make.
- A change of a workflow, a message or a table of a consumer updates its design in
  `consumers/<name>/docs/design`; the README of [energy](consumers/energy/README.md),
  [ledger](consumers/ledger/README.md) or
  [reservations](consumers/reservations/README.md) has the commands. Never edit a
  PDF of a design, or the generated part of an `AGENTS.md`.
- Before you write a design, read the skills `document-design` and
  `design-document-syntax` in `.agents/skills`. Opening `nix develop` links them
  there; without it, run `nix run .#design-skills`.
- Name no application that uses the library, in code, documents or commits.

## Commits

The title is `type(scope): subject`, with `!` before the colon if the change
breaks an application. The subject starts in lower case and says what is so
afterwards. Add no trailers and no attribution. Commits are GPG-signed; never use
`--no-verify`.

`main` takes a pull request by fast-forward or by squash, never by a merge
commit. Fast-forward keeps each commit with its signature: rebase the branch on
`main` if it has moved, let CI pass, then `git push origin <branch>:main`.
