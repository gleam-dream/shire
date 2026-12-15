# Agent Instructions

## About this repo

`canton` (working name) turns a business area into an isolated context: pure
decide/evolve rules per partition, one transaction per command under a
partition lock, a transactional outbox with a relay, timers as rows, workflows
as state machines, and a reconciliation, with a Postgres backend and an
in-memory twin used for deterministic simulation testing. Erlang target. It is
under design and has no public API yet.

## Layout

| Path            | Holds                                                                                             |
| --------------- | ------------------------------------------------------------------------------------------------- |
| `src/`          | The core package `canton`.                                                                        |
| `integrations/` | Planned, not yet created: optional packages, each its own Gleam package that depends on the core. |
| `test/`         | The core's gleeunit tests.                                                                        |

The core never depends on an integration.

## Tooling

- `nix develop` (or direnv): dev shell with `gleam`, Erlang/OTP 29, `rebar3` and `lefthook`.
- `nix fmt`: formats the repository via treefmt (`gleam format`, `nixfmt`, `prettier`).
- `nix flake check`: fails iff the tree is not formatted.
- `lefthook install`: the pre-commit hook formats staged files and re-stages them, then runs `gleam build --warnings-as-errors` and `gleam test`. Commit from inside the dev shell.
- Dependencies use Hex version requirements, and `manifest.toml` is the lock. Update one with `gleam deps update <package>`.

## Validation

```sh
nix flake check
nix develop --command gleam build --warnings-as-errors
nix develop --command gleam test
```

## Rules

- Build test first: write a failing test, see it fail for the right reason, then write the code.
- The library is general-purpose: do not name any application that uses it, in code, docs, tests or commits.
- Do not invent API or design claims in documentation ahead of the code that realizes them.

## Commit messages

Use a conventional subject (`feat: …`, `fix: …`, `chore: …`) and an optional
explanatory body. Do not add any commit footers or trailers, including
`Co-authored-by`, `Signed-off-by`, `Reviewed-by`, `Acked-by`, or tool/AI
attribution. Do not use `git commit --signoff` or let an automated tool append
a footer. Commits are GPG-signed; never commit with `--no-verify`.
