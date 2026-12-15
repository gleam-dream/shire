# canton

canton (working name) is a small Gleam library that turns a business area into
an isolated context: pure decide/evolve rules per partition, one transaction
per command under a partition lock, a transactional outbox with a relay, timers
as rows, workflows as state machines, and a reconciliation, on a Postgres
backend or an in-memory twin used for deterministic simulation testing. It
targets Erlang.

**Status:** under design. Contexts, their turns, and the stepping of their
facts, tells, asks and answers, outside calls, and timers run on the in-memory
backend; the Postgres backend is not built yet.

## Running the tests

```sh
nix develop --command gleam test
```
