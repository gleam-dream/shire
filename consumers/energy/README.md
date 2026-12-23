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

## One switch

1. Ben tries the night tariff. [`supplier/simulate`](supplier/src/supplier/simulate.gleam)
   runs billing's own rules in memory over his real months. Nothing is written.
2. He saves the result as an offer, and accepts it. The offer rests on a version
   of each month. If one was corrected since then, he is refused.
3. `switch` asks billing about a debt and metering about the meter, at the same
   time. A small debt goes to a person, and a large one ends the switch.
4. The grid operator gets the order, again if need be, under the same ID.
5. On the first of the month the deadline of the switch starts the tariff.
   Billing hears of it, and prices the next month with it.

He can withdraw until the first of the month. If the grid operator has the order,
it is asked to undo it, and may say that it is too late.

## Run it

```sh
consumers/energy/run.sh
```

It takes about a minute, on a PostgreSQL cluster that it makes and deletes. The
gate runs it as the part `energy`.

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

## Where to start reading

[`contracts/switch.gleam`](contracts/src/contracts/switch.gleam) has the rules of
a switch as plain functions, and
[`contracts.gleam`](contracts/src/contracts.gleam) says what each stage sends and
how long it waits. [FRICTION.md](FRICTION.md) says what was hard.

It is an example. The post and the grid operator are stand-ins, nobody signs in,
and there are no web pages.
