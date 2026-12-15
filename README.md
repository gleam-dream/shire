# canton

canton (working name) is a small Gleam library that turns a business area into
an isolated context: pure decide/evolve rules per partition, one transaction
per command under a partition lock, a transactional outbox with a relay, timers
as rows, workflows as state machines, and a reconciliation, on a Postgres
backend or an in-memory twin used for deterministic simulation testing. It
targets Erlang.

**Status:** under design. Contexts, their turns, and the stepping of their
facts, tells, asks and answers, outside calls, and timers run on the in-memory
backend and on the Postgres backend, as do workflows and the reconciliation;
the deterministic simulation runs on the in-memory backend.

## Running the tests

```sh
nix develop --command gleam test
```

That runs every test on the in-memory backend, and says the Postgres runs were
skipped. To run them on Postgres too, start the private test cluster first:

```sh
nix develop --command sh -c 'scripts/test-db.sh start && gleam test; s=$?; scripts/test-db.sh stop; exit $s'
```

The simulation runs each of its scenarios over 150 seeds with every fault on.
To run more, and to print how many seeds a second each scenario runs:

```sh
CANTON_SEEDS=5000 nix develop --command gleam test
```

A failing seed prints one line that names the seed and how to run it again;
`simulation.replay` reruns a failure from its trace exactly.
