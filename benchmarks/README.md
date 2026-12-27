# Shire beside other ways to do the same work

Shire, Commanded with EventStore, and SQL by hand do the same three pieces of
work. Marten and Equinox are not here: they need a client for .NET.

**Do not quote the times.** They come from containers on one laptop, with a disk
that is simulated. What a command costs in WAL and attempts depends less on the
machine.

```sh
nix develop -c benchmarks/run                                 # everything
nix develop -c benchmarks/run shire/rule commanded/rule       # some of it
```

It needs Docker and the two images that `hosts/containers.sh` names. The first
run downloads packages from Hex and Elixir from the Nix cache. It is no part of
`scripts/check`.

## What is compared

| System | What it is |
| --- | --- |
| `sql` | SQL by hand: `READ COMMITTED`, and a lock on the row that the rule is about |
| `shire` | One workflow. For `rule` each invoice is an instance, so only serializable transactions keep the rule. |
| `shire_keyed` | The same rule with the customer as the instance, so that a VM runs its turns one after another |
| `commanded` | Commanded 1.4.12 and EventStore 1.4.12 with their defaults. The account or the customer is the aggregate. |
| `commanded_tuned` | For `transfer`: an event handler with 16 processes and few checkpoints in place of the process manager that `commanded` uses |
| `sql_unlocked` | The control: `sql` without its lock. It must break the rule, or the check proves nothing. |

| Workload | A command | What must hold at the end |
| --- | --- | --- |
| `guarantee` | Adds 1 to one of 1,000 accounts, keeps its answer for a retry, and queues one message, in one transaction | Every accepted command is there once, with its message |
| `rule` | Issues an invoice of 100 to a customer whose limit has room for ten. Each customer gets 20, about four at a time. | No customer is over the limit, and none that was finished is under it |
| `transfer` | Moves 10 from one of 1,000 accounts to another. Each begins with 100. | No account is below zero, no money is made or lost, and every accepted transfer is carried through |

In all, one command in 50 is sent again and must get the same answer.

Each run has three phases, after a warm-up of 3 seconds: one caller, 32 callers
that never pause, and a fixed rate. At the fixed rate a latency counts from when
the command was due, so a system that stalls pays for all that waited.

Every system has a new PostgreSQL 17 with the same settings, a pool of 16
connections, and the same Erlang/OTP 29. The database and the client have six
cores each. By default the database is in memory and a flush of the WAL waits
1 ms (`commit_delay`), because Docker's disk varied more than the systems did.
`BENCH_FLUSH_US` sets that wait, and the results depend on it.
`BENCH_DISK=real` uses that disk.

## Where the systems are not equal

- **Repeated commands.** Commanded does not know them, so the aggregate here
  remembers its IDs. That covers one aggregate and grows with it. A receipt of
  Shire or of `sql` covers all of them.
- **Reads.** Commanded decides from an aggregate that it holds in memory, and
  its credit limit is a constant. The others read both from tables.
- **The message.** Shire and `sql` write a row for it. In Commanded the event is
  the message. Nothing delivers it in any of them.
- **The rule.** `rule` fits one aggregate, which is the best case for Commanded.
  `transfer` spans two. Shire and `sql` write both accounts in one commit.
  Commanded answers when the money has left the first, and the credit follows in a
  commit of its own. So for `transfer` two speeds are given, and between them money
  is on its way.
- **Drivers.** Commanded uses Postgrex, and the others pog.
- **Names of customers.** They are far apart, in tables that begin with 100,000
  paid invoices. With neighbours in empty tables `shire_keyed` needed about 1.5
  attempts for a command, because customers shared pages of an index.

Not measured: delivery, crashes, long histories, several clients, and a network
between hosts.

## Results

2026-12-26, commit f782122, Apple M2 Max, Docker 29.10.1, PostgreSQL 17.11,
Erlang/OTP 29, `BENCH_SECONDS` 4. Each number is the median of three rounds, and
the speeds have their range. WAL, attempts and CPU are for one command, with 32
callers.

Every system kept its data right in every run, and the control `sql_unlocked`
broke the rule in every run.

- **With many callers Shire serves several times what Commanded does, and how
  many times depends on the disk.** With 32 callers it was 1.2 times as many
  where a commit took 0.13 ms, 4.2 to 7.3 times at 1.4 to 1.5 ms, and 12 times
  at 4.6 ms.
- **With one caller Commanded answers a little sooner:** after 2.0 to 2.9 ms, and
  Shire after 2.8 to 3.1 ms.
- **SQL by hand is faster than both** in most rows, and Shire costs two to three
  times its processor time in the database. With a commit of 4.6 ms the two
  serve as many.

### How long a commit takes

`guarantee`, 32 callers, commands a second. The first two columns say what wait
was set, and how long the smallest commit then took from the client.

| Wait | A commit | `sql` | `shire` | `commanded` |
| ---: | ---: | ---: | ---: | ---: |
| 0 | 0.13 ms | 12,129 (11,671 to 12,440) | 5,809 (5,655 to 5,917) | 4,864 (4,813 to 4,864) |
| 0.1 ms | 0.36 ms | 11,156 (11,012 to 11,231) | 5,306 (5,050 to 5,521) | 2,208 (2,202 to 2,213) |
| 0.3 ms | 0.66 ms | 10,221 (9,856 to 10,384) | 5,379 (4,484 to 5,386) | 1,352 (1,347 to 1,365) |
| 1 ms | 1.50 ms | 6,762 (6,635 to 6,823) | 4,752 (4,580 to 4,835) | 649 (645 to 651) |
| 3 ms | 4.59 ms | 2,960 (2,957 to 3,000) | 2,879 (2,870 to 2,920) | 232 (227 to 232) |

From the third row on, Commanded serves about as many commands as commits fit
into a second one after another. EventStore adds each event to its stream of all
events by an update of one row, which stays locked until the commit. The turns of
Shire share a flush.

To place a database in this table, run this beside it, on a copy with the same
storage. It gives the time of a commit as the average latency:

```sh
echo "SELECT pg_logical_emit_message(true, 'bench', 'x')" | pgbench -n -c 1 -T 10 -f - <database>
```

### `guarantee`, a flush waits 1 ms

500 commands a second at the fixed rate. A commit took 1.4 ms.

| System | Data | Commands/s, 32 callers | p50 ms, one caller | p50 / p99 ms, fixed rate | WAL bytes | Attempts | CPU µs, database / client |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `sql` | right | 6,203 (6,181 to 6,847) | 2.1 | 1.9 / 3.0 | 509 | 1.00 | 397 / 473 |
| `shire` | right | 4,150 (3,907 to 4,257) | 2.8 | 2.6 / 4.4 | 1,400 | 1.06 | 1,024 / 884 |
| `commanded` | right | 686 (669 to 690) | 2.0 | 2.0 / 2.6 | 1,234 | 1.00 | 985 / 891 |

### `rule`, a flush waits 1 ms

500 commands a second at the fixed rate. A commit took 1.5 ms. Half of the commands
are refused, as the limit asks.

| System | Data | Commands/s, 32 callers | p50 ms, one caller | p50 / p99 ms, fixed rate | WAL bytes | Attempts | CPU µs, database / client |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `sql` | right | 4,068 (4,054 to 4,123) | 2.8 | 2.0 / 3.7 | 443 | 1.00 | 387 / 468 |
| `shire` | right | 2,828 (2,721 to 2,948) | 3.1 | 2.4 / 4.1 | 1,312 | 1.51 | 1,229 / 1,186 |
| `shire_keyed` | right | 3,131 (3,051 to 3,141) | 3.1 | 2.5 / 4.2 | 962 | 1.06 | 895 / 878 |
| `commanded` | right | 666 (663 to 666) | 2.9 | 2.1 / 2.6 | 1,244 | 1.00 | 1,177 / 1,196 |
| `sql_unlocked` | **rule broken** | 7,013 (6,941 to 7,027) | 2.9 | 2.1 / 3.0 | 393 | 1.00 | 332 / 400 |

### `transfer`, a flush waits 1 ms

The fixed rate is 100 transfers a second here. For Commanded the latencies end
when the money has left the first account. A transfer that is refused, because the
payer has no money left, counts in neither speed.

| System | Data | Accepted/s, 32 callers | Carried through/s | On its way after 4 s | p50 / p99 ms, fixed rate | WAL bytes | Transactions |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `sql` | right | 6,736 (6,724 to 6,764) | the same | 0 | 4.4 / 13.4 | 491 | 1.00 |
| `shire` | right | 4,069 (3,166 to 4,316) | the same | 0 | 5.0 / 14.0 | 806 | 1.14 |
| `commanded` | right in the end | 626 (625 to 628) | 126 (126 to 127) | 2,498 | 1.9 / 8.4 | 3,190 | 5.98 |
| `commanded_tuned` | right in the end | 625 (616 to 625) | 244 (240 to 245) | 2,455 | 2.6 / 5.5 | 2,448 | 2.02 |
| `sql_unlocked` | **money made or lost** | 7,241 (7,216 to 7,276) | the same | 0 | 4.7 / 13.6 | 379 | 1.00 |

At 100 transfers a second both forms of Commanded kept up, with one on its way at
the end. The processor time is left out: the harness counts events while it waits,
and only Commanded makes it wait.

### How to run it again

Nothing else may work on the machine. A first try beside a compiler gave Shire
298 commands a second in one round of `transfer`, and SQL 1,810.

```sh
export BENCH_SECONDS=4
benchmarks/run {sql,shire,commanded}/guarantee {sql,shire,shire_keyed,commanded,sql_unlocked}/rule
BENCH_RATE=100 benchmarks/run {sql,shire,commanded,commanded_tuned,sql_unlocked}/transfer
BENCH_PHASES=many BENCH_FLUSH_US="0 100 300 1000 3000" benchmarks/run {sql,shire,commanded}/guarantee
```

### Where the extra attempts of Shire come from

In `guarantee` turns of one account never run at once in a VM, and still some
attempts are lost. The cause is the index of `shire_journal` while the table is
small: a turn looks its ID up there, PostgreSQL remembers the page, and another
turn adds its receipt to the same page. `BENCH_SETUP` changed one thing at a time,
over three rounds on 2026-12-24, before commit 8ac72d5:

| Before the run | Attempts for a command |
| --- | ---: |
| Nothing | 1.08 to 1.13 |
| Free space in the pages of `accounts`, for updates that leave its index alone | 1.07 to 1.09 |
| 200,000 receipts in the journal | 1.02, 1.02 and 1.02 |
| Both | 1.02, 1.02 and 1.02 |

So it is the cost of a new installation that
[RESULTS.md](../RESULTS.md) also names, and it goes as the journal grows. The speed
varied too much between these rounds to say what it gains. The 1.51 of `shire` in
`rule` was not taken apart. There, invoices of one customer do conflict, and with
the customer as the instance it was 1.06.
