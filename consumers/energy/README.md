# Energy supplier

A household has a meter, a tariff and a bill each month. It can try another
tariff on its own past months, and switch to it. Three contexts do this, each a
Gleam package with its own schema, migrations and generated queries. An
application joins them on one PostgreSQL database.

| Package | Decides | Workflows |
| --- | --- | --- |
| [`metering`](metering/src/metering.gleam) | What a household used, and whether its meter counts the night apart | `meter`, `reading` |
| [`contracts`](contracts/src/contracts.gleam) | Which tariff it has, and how it changes to another one | `tariff`, `contract`, `use`, `offer`, `switch` |
| [`billing`](billing/src/billing.gleam) | What it owes | `account`, `bill`, `debt` |
| [`supplier`](supplier/src/supplier.gleam) | Nothing. It joins the three, and talks to the grid operator and the post | |

Each context also has `closing`, which deletes a household.

No package imports another one. What one says is put into the words of the other
in [`supplier/links.gleam`](supplier/src/supplier/links.gleam):

```text
metering ──use_known──────────► contracts, billing     an event
contracts ─tariff_started─────► billing                an event
billing ───payment_overdue────► contracts              an event
billing ───is this month right?─► metering             a request, answered up to two weeks later
contracts ─has it a debt?─────► billing                a request
contracts ─can it do night prices?─► metering          a request, answered after the meter is exchanged
contracts ─switch, or undo────► the grid operator      outside, answers at once or days later
billing ───letters────────────► the post               outside
```

The [design](docs/design/design-layer.pdf) draws each context on a page: its
workflows by key, what arrives and what leaves, the states and rules of each
workflow, and how the tables join.

## How it works

If Shire is new to you, read this part from the top. It follows one workflow, the
switch of a tariff, from the message to the row in the table.

### The words

- A **command** is a message, such as "accept this offer".
- A **workflow** handles the commands for one kind of thing. Each instance has a
  key, here mostly the household.
- A **turn** handles one command in one database transaction. The application's
  rows, the answer and the messages that follow are saved together or not at all.
- A **worker** delivers those messages after the turn.
- A **context** is a group of workflows with a schema of its own.

A workflow is five functions:

| Function | It answers | Database |
| --- | --- | --- |
| `load` | What do I need to know? | reads |
| `decide` | Is this allowed, and what changes? | none |
| `evolve` | What is the state now? | none |
| `save` | How is the change stored? | writes |
| `react` | What has to happen next? | none |

`load` and `save` together are a **port**. The tables and the SQL are the
application's own. Each context has its ports twice, on PostgreSQL and in memory,
so the same rules run in a test or a simulation without a database.

### The files

```text
contracts/                       metering and billing are laid out like it
  src/contracts.gleam            the definition: workflows, deadlines, events
  src/contracts/switch.gleam     the rules of one workflow, as plain functions
  src/contracts/postgres.gleam   load and save on PostgreSQL
  src/contracts/memory.gleam     load and save in memory
  src/contracts/formats.gleam    how values are written as text and as columns
  src/contracts/sql/             the queries; sql.gleam is generated from them
  priv/migrations/               one file for Shire's tables, one for our own
supplier/
  src/supplier.gleam             opens the three contexts and starts the workers
  src/supplier/links.gleam       who hears whom
```

The way in is `supplier.open`, which joins the contexts to the database and to
each other, and `supplier.start`, which runs a worker for each.

### The definition

`contracts.new` in [`contracts.gleam`](contracts/src/contracts.gleam) is the place
to look first. It gives each workflow an address, which is a name, a key and the
formats of its messages:

```gleam
let #(ctx, switch) =
  workflow.at(
    ctx,
    "switch",
    command: codec.initial("switch", formats.switch_command()),
    key: fn(c) { c.household },
    answer: codec.initial("switch answer", formats.stage()),
    refusal: codec.initial("switch refusal", formats.switch_refusal()),
  )
```

It declares what the workflow uses, a deadline and a question to somebody outside
the context:

```gleam
let #(ctx, patience) =
  workflow.deadline(ctx, "switch waits", of: switch, to: switch)
```

```gleam
let #(ctx, debt) = workflow.outlet(ctx, "debt", question)
```

Then `workflow.define` puts the five functions behind the address, and
`context.build` makes one definition of all workflows.

### A switch, turn by turn

The state of a switch is one type, `Stage` in
[`switch.gleam`](contracts/src/contracts/switch.gleam). This is the way of Ben, who
tried the night tariff, saved the result as an offer and accepted it:

| Command | Stage after it | What `react` asks for |
| --- | --- | --- |
| `Start`, from the accepted offer | `Checking` | a question to billing about a debt, and one to metering about the meter |
| `DebtAnswered`, no debt | `Checking`, one answer to come | |
| `MeterAnswered`, it is ready | `AskingGrid` | the order to the grid operator, and a deadline in ten days |
| `GridAnswered`, accepted | `Scheduled` | a deadline on the first of the month |
| `TimeUp` | `Active` | a command to `contract`, which starts the tariff |

`contract` announces that, and billing prices the next month with the new tariff.

It can go another way. A small debt goes to a person, and a large one ends the
switch. If the grid operator says nothing for ten days, a person asks by
telephone, and a late answer still counts. Ben can withdraw until the first of the
month. If the grid operator has the order by then, it is asked to undo it, and may
say that it is too late. If a month of the offer was corrected before he accepted,
he is refused.

The rules only compare the stage with the command. Either answer can come first, so
each has its line:

```gleam
AwaitingBoth, Clear -> Ok(Checking(AwaitingMeter(None), overdue))
```

```gleam
AwaitingBoth, Ready -> Ok(Checking(AwaitingDebt, overdue))
```

`react` calls nobody. It gives a list of what has to happen, and the turn saves
that list with the new stage. So no crash keeps the stage and forgets the order:

```gleam
workflow.publish(grid, order),
wait_until(timestamp.add(now, waits.grid)),
```

### Load: from the row to the type

The switch of a household is a row in a table of our own:

```text
contracts.switches
household | number | stage     | cents | overdue | starts
ben       | 1      | scheduled |       |         | 24324     (January 2027)
```

The query is a file, [`sql/switch.sql`](contracts/src/contracts/sql/switch.sql):

```sql
SELECT number, stage, cents, overdue, starts FROM contracts.switches WHERE household = $1
```

Squirrel makes the function `sql.switch` from it, with the type of each column.
`load` calls it and builds the state:

```gleam
use row <- result.try(port.optional(db, sql.switch(_, household.id)))
case row {
  None -> Ok(None)
  Some(row) -> {
    use stage <- result.map(stage(
      row.stage,
      row.cents,
      row.overdue,
      row.starts,
    ))
    Some(Switch(row.number, stage))
  }
}
```

`load` gives the state, and also **facts**, which the workflow only reads. For a
switch the fact is whether a month of the offer has been corrected.

A type has variants and a table has columns. Two plain functions in
[`formats.gleam`](contracts/src/contracts/formats.gleam) stand between them.
`stage_row` writes a stage:

```gleam
Scheduled(from) -> starting("scheduled", from)
```

`row_stage` reads it. Its last line is for a row that is no stage, such as one that
is scheduled for no month. That is an error, and never a wrong value. A `CHECK` on
the table refuses such a row too:

```gleam
Row("scheduled", None, None, Some(from)) -> Ok(Scheduled(from))
```

```gleam
_ -> Error(Nil)
```

### Save: from the type to the row

`save` gets the change that `decide` made, and goes the other way:

```gleam
let Switch(number:, stage:) = s.change
let Row(stage:, cents:, overdue:, starts:) = formats.stage_row(stage)
```

It ends in `port.wrote(…, rows: 1)`: if anything but one row was written, the whole
turn is undone.

### Between the contexts

An event passes three places:

1. The context that says it **declares** it, with `event.declare`.
2. A workflow **announces** it in `react`, with `event.announce`.
3. The application **subscribes** a workflow of another context to it, in
   [`links.gleam`](supplier/src/supplier/links.gleam):

```gleam
fn use_to_contracts(from: Metering(a), to: Contracts(b)) -> Link {
  use known <- event.subscribe(from.use_known, "contracts", to: to.use_known)
  let household = Household(known.household)
  usage.Heard(household, Month(known.month), known.reading.version)
}
```

The last line puts the event into the listener's words. Contracts does not need the
amounts, so they are left out.

What then happens is several transactions, and each can be repeated:

1. Metering saves the reading and queues the event. It does not look who listens.
2. Metering's worker reads the subscriptions, and queues a copy for each listener.
3. It delivers each copy: contracts takes its turn, in its own schema.
4. When that is saved, the copy leaves the queue.

If the program is killed between 3 and 4, the copy comes again under the same ID.
Contracts finds the ID among its receipts and does not run the turn again. Each
listener has a queue of its own, so one that is broken does not hold up another.
Events may overtake each other, and that is why this one has a version.

A service outside gets the same promise and has to keep its side: the grid operator
and the post must know an ID that comes again.

A question, such as the one about a debt, is a `link.request`. Its answer comes back
as a command to the workflow that asked, at once or after weeks.

### What Shire keeps

Shire's tables stand in the same schema as our own, because one transaction writes
both:

| Table | Holds |
| --- | --- |
| `shire_journal` | A receipt for each message: its ID, the command, and what came of it |
| `shire_pending` | The queue: messages to deliver, and deadlines with their time |
| `shire_instances` | The latest turn of each instance, so that two at once cannot both count |
| `shire_obligations` | Answers that are owed, such as one that waits for a new meter |
| `shire_links` | Who listens to which event |
| `shire_formats`, `shire_deployment`, `shire_erased` | The formats of a release, the identity of the database, and digests of erased messages |

**The state of a switch is not among them.** It is the row in `contracts.switches`,
which any query can read. Shire does not build it from the journal. That serves to
know a repeated message, and for an audit.

So this is the turn in which the grid operator accepts, in one transaction:

```text
shire_journal         have I seen this ID?
contracts.switches    load: asking
                      decide: scheduled for January 2027
contracts.switches    save: scheduled, 24324
shire_journal         the receipt
shire_pending         the deadline on the first of January
```

## Run it

```sh
consumers/energy/run.sh
```

It takes about a minute, on a PostgreSQL cluster that it makes and deletes. The
gate runs it as the part `energy`. Without a database, the three contexts run in
memory:

```sh
cd consumers/energy/supplier && gleam run -m supplier_memory
```

| Question | Program |
| --- | --- |
| Do both stores come to the same? | `<package>_postgres`, by `shire/conformance` |
| Do the rules hold in any order, with messages twice, late or lost? | [`explore_memory`](supplier/src/explore_memory.gleam), 800 schedules |
| What do eleven households live through? | [`scenarios_postgres`](supplier/src/scenarios_postgres.gleam) |
| How can the grid operator answer? | [`grid_postgres`](supplier/src/grid_postgres.gleam) |
| What if two come at the same moment? | [`races_postgres`](supplier/src/races_postgres.gleam) |
| What if a worker or the program is killed? | [`crash_postgres`](supplier/src/crash_postgres.gleam) |
| What if a listener breaks, or comes late? | [`listener_postgres`](supplier/src/listener_postgres.gleam), [`late_listener_postgres`](supplier/src/late_listener_postgres.gleam) |
| Can a next release read what waits from this one? | [`release_postgres`](supplier/src/release_postgres.gleam), with [`metering_2.patch`](metering_2.patch) |
| What is an operator told? | [`overview_postgres`](supplier/src/overview_postgres.gleam) |
| Why did a switch end as it did? | [`audit_postgres`](supplier/src/audit_postgres.gleam) |
| How is a household deleted everywhere? | [`erasure_postgres`](supplier/src/erasure_postgres.gleam) |

## Change the design

The design is written in [`docs/design`](docs/design/design.typ), a file for each
context. It is kept by hand: a check compares it with itself, and not with the
code. From the root of the repository:

```sh
nix run .#design-units -- consumers/energy/docs/design consumers/energy
nix run .#design-render -- consumers/energy/docs/design consumers/energy/docs/design/design-layer.pdf
nix run .#design-check -- consumers/energy/docs/design consumers/energy
```

The first writes the `AGENTS.md` of each package, the second the PDF. CI runs the
third, by `nix flake check`.

## Read on

Begin with [`tariff.gleam`](contracts/src/contracts/tariff.gleam), the smallest
workflow, then [`switch.gleam`](contracts/src/contracts/switch.gleam),
[`contracts.gleam`](contracts/src/contracts.gleam) and
[`links.gleam`](supplier/src/supplier/links.gleam). The
[tutorial](../../TUTORIAL.md) builds a context from nothing, and
[FRICTION.md](FRICTION.md) says what was hard here.

It is an example. The post and the grid operator are stand-ins, nobody signs in,
and there are no web pages.
