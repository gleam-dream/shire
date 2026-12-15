# canton

canton (working name) is a small Gleam library that turns a business area into
an isolated context: pure decide/evolve rules per partition, one transaction
per command under a partition lock, a transactional outbox with a relay, timers
as rows, workflows as state machines, and a reconciliation. It has a Postgres
backend and an in-memory twin used for deterministic simulation testing. It
targets Erlang.

**Status:** under design, no public API yet.

## Running the tests

```sh
nix develop --command gleam test
```
