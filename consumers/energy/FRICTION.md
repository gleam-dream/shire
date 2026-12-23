# Energy supplier: friction report

Three contexts, each a package of its own, and an application that joins them on
one database. Each point says what was wanted, what happened and what was done
instead. The heaviest stands first.

## 1. Nothing says how several packages migrate one database

**Wanted.** Each package keeps its migrations and generates its queries without
the others. The application applies the files of all three to one database.

**Happened.** `OPERATIONS.md` says that Cigogne keeps one table,
`public._migrations`, for all contexts of a database. That is so only if all
their files stand in one folder. With a folder for each package the second one
fails, because Cigogne refuses a history that names a file which it does not
find.

**Done.** Each package has a history of its own, `public.<package>_migrations`.
[`supplier/migrate.gleam`](supplier/src/supplier/migrate.gleam) makes a Cigogne
engine for each package and applies what is missing. Cigogne finds a
dependency's `priv/migrations` by the package's name, also in a shipment.

What was tried with Cigogne 5.0.6, on empty databases:

| Way | What happened |
| --- | --- |
| `cigogne all` in each package's folder | The second package: `Could not find a matching migration file for …-shire_metering_1` |
| `schema = "metering"` under `[migration-table]` in the package's `priv/cigogne.toml` | `schema "metering" does not exist`. Cigogne makes its table before the first file makes the schema. |
| `table = "metering_migrations"` in the same place | The command ignores it and uses `_migrations`. `merge_migration_table_config` in Cigogne takes the table from the flags only. |
| `--migrations-table metering_migrations` in each folder | Works, as long as nobody forgets the flag. |
| `cigogne include --name metering` in the application | Needs a `priv/cigogne.toml` in the package, even an empty one: without it Cigogne looks into its own folder. Then it copies the package's files into one new file. The names are gone, so `shire/migration -- check` refuses it. |
| One folder in the application with a link to each package's file | Applies all six in one history, and the check passes. A new file needs a link by hand, and nothing says that one is missing. |
| **A history for each package, by a program of the application** | Works, and is the shortest: one module, no copies and no links |

The cases asked for:

| Case | `include` | One folder of links | A history for each package |
| --- | --- | --- | --- |
| Run a second time | changes nothing | changes nothing | changes nothing |
| A package adds a file that is older than another package's newest | applied, after another `include` | applied, once it is linked | applied |
| A package adds a file that is older than **its own** newest | left out. It says `Could not merge 0 migrations`, not which file. | applied | applied |
| Two packages with files of the same second | works | works, in the order of the names | works, they never meet |
| Undo the last one | undoes the newest copy, which can hold several files of a package | **undoes the file with the newest stamp, which was another package's** and not the one applied last | undoes the last file of the package that is named |

The files of `metering` and `billing` here do have the same seconds.

What to know about the way chosen:

- **There is no last migration of the application**, only one of each package.
  The down names the package. That fits: a context is released by itself.
- **Each package is one transaction.** If the second fails, the first stays
  applied. Repair the file and run it again.
- **A package's files may not name another package's schema.** The order of the
  packages then does not matter.
- **Within one package the old rule holds**: a file that is stamped before the
  last one is applied, but the next down undoes the newer one. In a trial that
  dropped a table, and with it an index that the history still calls applied.
  `shire/migration` stamps behind every file of its folder, so this takes a
  stamp written by hand or a merge of two branches.
- A dump of one context needs its own history table, `-t` with that name.

**Queries need nothing new.** `scripts/generate consumers/energy/metering`
applies one package's files to a database of its own and runs Squirrel there.
`squirrel check` in `run.sh` does the same.

*Proposal: a section in `OPERATIONS.md` on contexts in packages of their own, and
the sentence about one table corrected. For Cigogne: the table of
`cigogne.toml`, and `include` without that file.*

## 2. Erasing a person is a protocol that each application writes again

**Wanted.** Delete one household everywhere, also while something is under way.

**Happened.** `runtime.erase` does its part and says what waits. Around it an
application needs a workflow in each context that deletes its rows, a function
`about` that names every workflow, outlet and event once more with its codec, and
a loop: delete, erase, deliver what waits, look whether rows came back, begin
again under another ID. A workflow or outlet that `about` misses is reported as
unread, but one whose codec it wraps in another way than the definition does
is too, and looks the same. And no turn can disarm the deadline of another
instance. So the household of an unpaid bill is erased after two weeks at the
earliest, when `fall_due` has been delivered to nothing, and one with an open
offer when that expires, unless somebody discards it first.

**Done.** A workflow `closing` and a function `about` in each context, and
[`supplier/erasure.gleam`](supplier/src/supplier/erasure.gleam). Two contexts can
refuse: metering while a visit is to come, since nobody could answer the question
after that, and contracts while a switch is under way, since the grid operator may
have the order. There is no turn over several contexts. So all are asked first,
and one that refuses only after that leaves the ones before it without their rows
until the next pass.

*Proposal: an address, an outlet and an event give their codec, or
`runtime.erase` takes a function for each address instead of a name and a text.*

## 3. What an overview needs is spread over five calls

**Wanted.** One answer to what waits, for whom, since when, and whether a person
has to act.

**Happened.** `backlog` has no reason and no listener. `queues` gives the reason
of the oldest item alone, and leaves out a listener that this program does not
know as long as nothing waits for it, which `event.overview` lists.
`quarantined` has every reason, and the telemetry event says only `rejected` where
it says `rejected storage 42P01`. `unanswered` gives IDs without a time, so each is
looked up with `audit_delivery`. An outlet to a service outside is in none of
them: the grid operator answers with an ordinary command, days after the delivery
of its order. The application reads from its own table which switches wait for
it, and cannot say since when.

**Done.** [`supplier/overview.gleam`](supplier/src/supplier/overview.gleam) puts
them together, 302 lines of which some 60 are about energy.

## 4. A link does not say which stores it joins

**Wanted.** One list of the links, for memory and PostgreSQL.

**Happened.** `simulation.new` takes a list of links and finds the contexts
itself. `runtime.link` wants the store of the sender and that of the listener with
each link, and gives back a new store of the sender.

**Done.** [`supplier/links.gleam`](supplier/src/supplier/links.gleam) is one list
for both, in which each link also names its two contexts. `supplier.open` looks up
their stores by these names and folds over the seven links. Memory ignores the
names, so a wrong one shows only on PostgreSQL, as `Mismatch` when the application
opens. An outlet to the outside is still joined twice: `runtime.connect` for the
letters and the grid operator there, and `simulation.outside` here.

A worker does not start before every outlet of its context is connected. So a
context of which only some neighbours exist yet has no worker, and the first
programs of this example delivered by hand.

*Proposal: `runtime.join(stores, links)`, as `simulation.new` has it.*

## 5. A rule cannot refuse a number that `load` puts into a query

**Wanted.** The rule of `bill` refuses the month 2147483648 as `InvalidMonth`, on
both stores.

**Happened.** In memory it does. On PostgreSQL `load` runs first and fails with
`Port("a parameter does not fit int4")`, so a wrong command looks like a fault of
the system.

**Done.** Nothing. The step `past` of `billing/test/billing_postgres.gleam` shows
it with `only_postgres`. In `contracts` the codec of `use` refuses such a version,
so that both stores fail alike. Then a rule of the domain stands in a codec, and
the caller gets a fault and no refusal.

## 6. `react` is not given the facts

**Wanted.** When a tariff starts, `account` reprices the months that are billed
already. Its port loads them as a fact, and `react` sends a command for each.

**Happened.** `decide` sees the fact, but `react` gets only the step and the time.

**Done.** `decide` copies the months into the change: `Started(tariff, billed)`.
The change holds something that has not changed, and the port has to know not to
save it. The same in `contracts`, where a corrected month is sent on to what rests
on it: `Newest(version, corrects)`.

## 7. Codecs are much of the code

Each command, answer, refusal and event is written out once as a type and again as
a codec. In `contracts` that is `formats.gleam`, 520 of 2,254 lines. A switch has
nine kinds of stages, some with a value of two or three shapes, and each is a
variant, a row of the table and a name in the codec. The codec of a stage goes
through its row, which saves the third list.

## 8. On PostgreSQL nothing public tells how often a listener was reached

**Wanted.** Show that each listener took each event once.

**Happened.** Its tables cannot show it, because it refuses a version that it
has. `runtime.audit_delivery` needs the ID of the delivery, and no call of the
sender or the listener gives it. In memory it is easy: a run of
`shire/simulation` lists every commit and says which was a repeat.

**Done.** For an operator telemetry is enough: a `Called` with the ending
`Accepted` comes for each copy that a worker of this program has delivered, and
[`overview_postgres.gleam`](supplier/src/overview_postgres.gleam) counts them.
It does not hold as proof. The events of a killed program are gone, a slow
observer loses some, and each program sees only its own. So the crash and
listener programs still count the rows of `shire_journal` with their own query,
which an application should not do.

## 9. An answer that is owed for a while cannot be delivered by hand

**Wanted.** Check the joins step by step with `runtime.ready` and
`runtime.deliver`, without workers.

**Happened.** It goes well for each command, event and question. But when the
listener owes the answer and settles it later, only a worker of the asker brings
it back. `ready` has no ticket for it on either side.

**Done.** The programs that need such an answer run the three workers and look
again and again until it is there.

## 10. Comparing both stores takes the same 50 lines in each package

`shire/conformance` needs two definitions, two lists of steps and two functions
that read back. The programs `<package>_postgres.gleam` differ in a few names.
The function that reads the memory store also needs its type written out,
because `runtime.data` inside a callback has none yet. The list of commands is
written once, and the unit test runs it too.

It has one clock and one queue: `deliver` takes the first work that is due, and
both stores begin empty. So the steps cannot wait for one deadline and pass over
another. The waits are arguments of `contracts.new`, a millisecond or three seconds
in these steps, and `waits_test.gleam` checks the real ones in memory.

## 11. An exploration spends the IDs of commands that came too early

A call of `shire/simulation` has one ID, and a refused command is a receipt like
any other. An answer to a switch that has not started is refused and never comes
again. From an empty store no run of 600 came to a switch that takes back a wish
at the grid operator. The exploration of `contracts` begins at three places now,
two of them with a switch under way.

## 12. An address has one answer type for all its commands

A question of its own kind needs a workflow of its own: `debt` is apart from
`account` for this reason, with a port that saves nothing. In `reading` the
commands share the answer of `Verify`, so `Expect` is answered `CannotTell`.

## 13. An event key that is too narrow shows only at the second event

A bill can be overdue twice, after a dispute or a correction. With the household
and the month as its key, the second `payment_overdue` failed with `ReusedId`, and
the turn of the deadline with it. The due time is in the event and its key now.

## 14. A command that only a deadline may send ties a module together

`Clock` is opaque, so that nobody else can make a `FallDue`. Then the command, its
codec and `react` have to be in the module of that type, and `billing/bill.gleam`
and `metering/reading.gleam` are long for it.

## 15. Four packages cost four times the packages of Hex

Each project resolves its own dependencies. A change of one line in a
`gleam.toml` looks up every package again, about 35 calls, and Hex allows 100 a
minute. Changing three packages at once met that limit. In a fresh tree
`scripts/packages` copies the fetched packages to each of them.

## 16. Small

- **One name for everything.** The context, its schema, its package and its main
  module are all `metering`. That is what one wants, but in the application a
  store called `metering` hides the module of that name.
- **`Reading` is taken.** `shire/port` has a type `Reading` for a handle that
  reads. A context with meter readings has to name one of them with its module.
- **`conformance.deliver` also delivers the copying of an event.** With no
  subscriber it comes to `unheard`, and the list of steps needs one such step for
  each event, which says nothing about the ports.
- **A worker cannot be killed from outside.** `runtime.start` gives the process of
  its supervisor. To kill the worker below it, `crash_postgres.gleam` asks the
  supervisor for its children, in Erlang.
- **Squirrel has no parameters that can be null.** An optional time goes in as an
  array of none or one: `($8::timestamp[])[1]`.
- **A load or save cannot be taken out of a port.** To show that the constraints
  hold when a port forgets to look, a test needs the port with another `load`.
  `Port` is opaque, so some loads and saves of `contracts` are public functions.
- **Closures in a record of ports need their types.** The compiler does not know
  `s.change` in a `save` yet, so that says `s: Step(Heard, Option(Int), Newest)`.
- **The size of a store when it is copied to another process is settled.** The
  first join of the three contexts found that codecs doubled with each copy. The
  library has cured it.
