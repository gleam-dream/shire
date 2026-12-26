# Public API

[Shire](README.md) · [Architecture](DESIGN.md) · [Tutorial](TUTORIAL.md) · [Examples](examples/README.md)

## Build once per store mode

1. **Declare.** Start with `context.new` or `context.rooted`. Thread the
   returned builder through each address, deadline and outlet declaration.
   Declare addresses first so workflows can refer to one another.
2. **Define.** Pass each address, port and the three pure functions to
   `workflow.define`. Add the results with `context.workflow`. Keep the
   addresses alongside the definition returned by `context.build`.
3. **Open.** Call the same application factory with memory or PostgreSQL
   ports. Use `runtime.memory` with the initial value, or `runtime.open`
   with a pool name. Supply the matching addresses to that store.
4. **Connect.** Use `runtime.link` for another context, `runtime.connect`
   for a receiver written by the application, or `simulation.new` for
   an in-memory system. Start a supervised worker for durable delivery.
5. **Call.** `runtime.submit` takes the store, ID, address and command.
   On success it returns a store and outcome. In memory, keep the new
   store. On PostgreSQL, the committed data lives in the database.

## Read a result

| Result | Meaning | Caller action |
| --- | --- | --- |
| `Ok(#(store, Accepted(answer)))` | The turn accepted the command. | Use the answer. Follow-up work may still be pending. |
| `Ok(#(store, Owed))` | The turn committed an obligation. | Look up `runtime.settlement` or handle the linked reply. A repeat still returns `Owed`. |
| `Ok(#(store, Refused(reason)))` | A durable business decision. | Present the refusal. Only a new request gets a new decision. |
| `Error(Busy)` or `Error(Standby)` | Work could not proceed. | Back off and retry against the writer with the same ID and input. |
| `Error(Uncertain)` | The commit may have succeeded. | Resolve the original request by retrying the same ID and command. |
| `Error(ReusedId)` | The ID conflicts with recorded work. | Check the caller's identity and encoding before issuing anything else. |

See [all caller actions](DESIGN.md#what-a-caller-does-with-each-result)
for the other faults. On a link, the sender's recorded text determines
whether a delivery is a repeat.

## Module index

Run `scripts/docs` from a checkout to build the HTML reference at
`build/dev/docs/shire/index.html`. The API pages are local. Guide and
example links on its home page open the checked-out commit on GitHub.
The thirteen modules below form the public API. Treat `shire/internal`
as private even if a direct import compiles. The API can change before 1.0.

| Module | An application uses it to |
| --- | --- |
| [`shire/codec`](#shirecodec) | say how a value is written as text |
| [`shire/context`](#shirecontext) | declare a context and seal it |
| [`shire/workflow`](#shireworkflow) | give a workflow its address and rules |
| [`shire/port`](#shireport) | let a workflow reach its data |
| [`shire/runtime`](#shireruntime) | run a definition, and look at what it recorded |
| [`shire/error`](#shireerror) | handle what went wrong |
| [`shire/event`](#shireevent) | announce what happened, and subscribe to it |
| [`shire/link`](#shirelink) | join an outlet to an address of another context |
| [`shire/simulation`](#shiresimulation) | run schedules of one or several contexts in memory, in tests |
| [`shire/schedule`](#shireschedule) | write such a schedule, and read what it did |
| [`shire/telemetry`](#shiretelemetry) | hear how each call of a store ended, and where its time went |
| [`shire/conformance`](#shireconformance) | compare its memory ports with its PostgreSQL ports, in tests |
| [`shire/migration`](#shiremigration) | write and check migration files, from the command line |

## `shire/codec`

[Source and function documentation](src/shire/codec.gleam)

| Items | |
| --- | --- |
| `Codec(a)` | A format name with an encoder and a decoder. Opaque. |
| `text`, `integer`, `boolean`, `timestamp`, `unit` | The simple values |
| `pair`, `list`, `option` | Made of other codecs |
| `enum` | Variants without payload |
| `variants`, with `variant`, `constant`, `tag`, `case_of` and the types `Variant`, `Tagged`, `Case` | Variants with payloads |
| `map` | A type written as another codec writes its base |
| `custom` | An encoding that the others cannot express |
| `initial`, `upgrade`, `Revision` (`Previous`, `Current`) | A command, answer or refusal whose format changes later |
| `format`, `encode`, `decode` | Use a codec directly, with the checks Shire makes |

A value is written only if its text decodes to the same value and holds no NUL
at any depth.

## `shire/context`

[Source and function documentation](src/shire/context.gleam)

| Items | |
| --- | --- |
| `new`, `rooted` | Start a context without or with a root |
| `workflow`, `revision`, `rules` | Register a workflow; name the release of the tables, and the version of the rules within it |
| `build` | Seal it, or say what is wrong: `Problem` (`Duplicate`, `InvalidName`, `ForeignDeclaration`, `Empty`, `Undefined`) |
| `Builder(root, mode)`, `Definition(mode)`, `Root(k)`, `Rootless` | Types for annotations |

## `shire/workflow`

[Source and function documentation](src/shire/workflow.gleam)

| Items | |
| --- | --- |
| `at`, `under`, `apart` | Declare an address: on the root, on a part under it, or apart from any root |
| `define` | Bind an address to a port and to `decide`, `evolve` and `react` |
| `Decision` (`Accept`, `Owe`, `Settle`, `Refuse`, `Unless`) | What `decide` returns. `Unless` gives the refusal for a constraint that the save breaks |
| `deadline` | Declare a deadline of a workflow |
| `send`, `arm`, `disarm`, `publish` | What `react` returns: `Effect(by)`, `by` being the command of its workflow |
| `in_order` | An `Effect` of messages that keep their order. It takes `Message(by)`, which `send` and `publish` give, so a deadline or an event does not compile there |
| `outlet` | Declare a destination outside the context |
| `Address(c, a, r)`, `Workflow(mode)`, `Outlet(c)`, `Deadline(by, c)` | Types for annotations |

`decide` is given the state, the facts, the command and the time. `react` is
given the `Step`, as `save` is, and the time.

## `shire/port`

[Source and function documentation](src/shire/port.gleam)

| Items | |
| --- | --- |
| `memory`, `postgres` | A port from a `load` and a `save`, for one backend |
| `none` | The port of a workflow without data, for either backend |
| `constrained` | Give a memory port a constraint that the tables have |
| `recorded` | Keep what each turn loaded, for `runtime.replay` |
| `rows`, `optional`, `one` | Run a query that reads |
| `wrote`, `each` | Run one that writes: a number of rows, or one row for each item |
| `locking` | The handle for a read that locks its rows |
| `unexpected` | Report a stored row that makes no sense |
| `Port(mode, command, state, facts, change)`, `Step(command, state, change)`, `Failure`, `Memory(db)`, `Postgres`, `Db(access)`, `Reading`, `Writing`, `Query(a)` | Types for annotations |

`Db` is opaque, and only a port or `runtime.read` is given one: `Db(Reading)`
in `load` and `read`, `Db(Writing)` in `save`. `wrote` and `each` take only the
second.

`Failure` is opaque and has no function to `Fault`: `runtime.read` runs a query
outside a turn and answers with a `Fault`.

## `shire/runtime`

[Source and function documentation](src/shire/runtime.gleam)

| Items | |
| --- | --- |
| `memory`, `at`, `data` | Make a memory store, move its clock, read its value |
| `open`, `connect`, `link` | Open a PostgreSQL store; connect an outlet's receiver and say which items may go side by side, or serve it by a link |
| `unopened` | A store that is opened by its first call: the other side of a link |
| `checked` | Check every `save`, and that each rule gives the same twice, in tests |
| `within`, `places`, `observed` | The same store with another limit for each call, another number of transactions at once, or an observer |
| `submit` → `Outcome` (`Accepted`, `Owed`, `Refused`) | Run one command |
| `settlement` → `Settlement` (`Open`, `Settled`) | What became of a command that was `Owed` |
| `ready`, `deliver` → `Recorded`; `Ticket` with `due`, `workflow`, `id` | Deliver queued work by hand, in tests |
| `supervised`, `start`, `stop`, `Runner` | Deliver it in an application |
| `read` | The application's own queries in one read-only snapshot |
| `audit`, `audit_delivery` → `Audit` | What a turn recorded |
| `replay`, `replay_delivery` → `Replay` (`Reproduced`, `Diverged`, `InsufficientEvidence`, `NotRecorded`) | Decide a recorded turn again |
| `compare` → `Comparison`; `Difference` (`Tables`, `Revision`, `Formats`, `Unread`, `Turn`) | Ask a definition about a database before it serves there |
| `backlog`, `quarantined`, `resume`, `resume_all`, `send_again`, `unanswered`, `prune_traces`, `detach`, `now`; `Backlog`, `Quarantined` | Operations |
| `queues` → `Queued`; `Queue` (`Own`, `Outlet`, `Event`, `Subscriber`, `Reply`, `Unserved`) | What waits for whom, and why |
| `erase` → `Erasure`; `forget` | Remove what Shire keeps of a person; let erased IDs go |
| `Store(mode)` | Type for annotations |

Here and in the other modules a time is a `Timestamp` and a length a `Duration`,
both of `gleam_time`. What `telemetry.Spent` measures is in microseconds.

`read`, `open`, `unopened`, `connect`, `link`, `within`, `places`, `observed`, the workers and the operations except `now` take
only a PostgreSQL store or definition. `at` and `data` take only a memory store.
The rest takes both.

## `shire/error`

[Source and function documentation](src/shire/error.gleam)

`Fault` is why a call recorded nothing, or may not have:

| Variants | |
| --- | --- |
| `Busy`, `Uncertain` | Nothing was committed within the limit, or COMMIT got no answer: send the same ID again |
| `Standby` | The server takes no writes: send the same ID again |
| `Storage(sqlstate)`, `Constraint(name)` | PostgreSQL refused a statement |
| `Port(reason)` | A port broke its contract, or a rule that a checked store ran twice |
| `Corrupt(resource)` | Stored text or a stored row cannot be read: `"refusal of order"` |
| `CallbackFailed` | The application's code raised in a delivery |
| `SchemaChanged` | The database is at another release than the definition |
| `ReusedId`, `Invalid`, `Mismatch`, `Unbound` | The caller's mistake: an ID used for another command, a value that cannot be written (`"answer of order"`), another link than the outlet has had, an address or ticket of another definition or store, an outlet without a receiver |
| `Obsolete`, `TooEarly`, `TraceExpired` | The work is gone, is not due yet or follows other work, or its trace was pruned |
| `LongChain` | More than 100 turns led to the work without a wait |
| `Unlinked(subscriber)` | An event was not copied, because the database was replaced and has no row of a subscriber that this process has linked: link again |
| `Erased` | The ID was decided before, and its receipt was erased |
| `DuplicateDeadline(name)` | One turn armed or cancelled a deadline twice |
| `Unacknowledged(declined)` | An outlet's receiver, or the other context of a link, answered `Declined` |
| `Unanswered` | It gave no answer in its time, and may have done its work |
| `Internal(reason)` | Shire could not complete an attempt |

`Declined` (`RetryLater`, `Rejected`) is what a receiver answers.

For operational repairs distinguish `resume` (an item still waiting) from
`send_again` (a completed delivery offered through today's receiver).
[Check the route and order](OPERATIONS.md#recovery-checklist) before
resending. `unanswered` scans the asker. It cannot prove both queues have
drained.

## `shire/event`

[Source and function documentation](src/shire/event.gleam)

| Items | |
| --- | --- |
| `declare` → `Event(c)`; `announce` | An event of a context, with its key; the `Effect` that says it happened |
| `subscribe`, `subscribe_again` | A `Link` that gives a listener its copies. The second allows a listener that hears the event already |
| `import_past` → `Imported` | The past for one subscriber, from the application's tables |
| `overview` → `Announced`, `Subscriber` | Who gets which event, since when, and how far behind |
| `unsubscribe`, `resubscribe`, `retarget`, `discard` | Operations, with the operator's rights |

The functions that ask a database take only a PostgreSQL store: in memory the
links of a simulation are the subscriptions. An `Event` is not an `Outlet`, so the
compiler refuses to publish one or to give it a receiver by hand.

## `shire/link`

[Source and function documentation](src/shire/link.gleam)

| Items | |
| --- | --- |
| `forward` → `Link` | What an outlet publishes is a command for an address of another context |
| `request` → `Link` | The same, and what came of it, at once or when it is settled, is a command for the context that asked |

`Link` has no type parameters, so one list holds the links of any contexts. The
first one that serves an outlet is fixed in the sender's database: `runtime.link`
answers `Invalid` to one with another address, or of the other kind.

## `shire/simulation`

[Source and function documentation](src/shire/simulation.gleam)

| Items | |
| --- | --- |
| `new` → `Simulation(world)` | Contexts, links, calls, and three rules over the application's own view of all contexts: `always`, `idle`, `settled` |
| `context` → `Context(world)`; `call` → `Call`; `outside` | A memory store with what the rules see of it; a command that a schedule may submit; an outlet to a system that is not simulated |
| `run` | Run one schedule |
| `explore` | Make a schedule from a seed, and shorten it if it fails |

## `shire/schedule`

[Source and function documentation](src/shire/schedule.gleam)

| Items | |
| --- | --- |
| `Action` (`Submit`, `Deliver`, `Cut`, `Advance`, `Settle`) | One step. `Cut` stops a delivery after one of its commits. |
| `Run`, `Frame`, `Commit` | What each action committed |
| `Failure`, `Problem` (`Broken`, `Faulted`, `Raised`, `Unsettled`) | Why a run ended early, with its schedule |
| `show` | A failure for a person, with the schedule as code for a test |

A module of its own, because `shire/simulation` runs in an internal module that
needs these types, and an alias carries no constructors.

## `shire/telemetry`

[Source and function documentation](src/shire/telemetry.gleam)

| Items | |
| --- | --- |
| `observer` | The process that handles events, for your supervisor |
| `Event` (`Called`, `Quarantined`, `Unheard`, `WorkerStarted`, `PageLost`, `Dropped`) | What it is given |
| `Call` (`Submit`, `Deliver`, `Read`, `Upkeep`), `Ending`, `Conflicts`, `Spent` | Which call, how it ended, why it ran again, and where its time went |
| `Message` | The observer's name is a `Name(Message)` |

## `shire/conformance`

[Source and function documentation](src/shire/conformance.gleam)

| Items | |
| --- | --- |
| `run` | Run the same steps on both stores. What each came to, or the first difference in words |
| `side` → `Side(mode, state)` | A store, how what it holds is read back, and its steps |
| `call`, `deliver` → `Step` | Submit a command, or deliver the work that is due next |
| `only_postgres` | A step that PostgreSQL alone ends, with the fault |

Public because both consumers and `examples/src/billing.gleam` use it as it is.
Each side has steps of its own, since an address belongs to one definition; the
lists are compared before the first step. The report is text. See the
[queue limit](STORAGE.md#one-list-of-commands-both-stores) before comparing
large backlogs.

## `shire/migration`

[Source and function documentation](src/shire/migration.gleam)

`main` is the command that writes a file into `priv/migrations`, or checks
every file there. `file` gives the same name and text without writing it, and
`check` takes names and texts and gives what the command prints. `check` is a
word of the command, so it writes no files for a context of that name.

## Decisions

1. **One home for each concept.** A type that callers construct or match is
   defined in the module whose functions use it, because a Gleam alias carries
   no constructors. A type they only pass on is an alias of an internal opaque
   type. The engine imports no module that wraps it.
2. **A declaration registers itself.** `workflow.at`, `under`, `apart` and
   `outlet` return the builder with the declaration in it. `build` then refuses
   an address without a workflow, which would otherwise fail in every turn.
3. **The backend is in the type.** A definition is built with the ports of one
   backend, and a store opens only a definition of its own. A scenario for both
   takes the built definition as an argument.
4. **`Codec` is opaque.** A format can be wrong only through `custom` or `map`,
   and every value is still checked before it is written.
5. **There is no function to try the rules without a store.** `decide`, `evolve`
   and `react` are plain functions. A memory store tests the whole turn.
6. **There is no loop to deliver by hand** beside the worker. Tests use `ready`
   and `deliver`, `simulation` or `conformance`.
7. **`Fault` is a transparent type**, because callers branch on its variants.
   After 1.0 a new variant needs a major version. The text in `Port`,
   `Corrupt` and `Internal` is for people, not a contract. Contention inside
   the engine is not a `Fault`, so no text can be mistaken for it.
8. **A receiver answers `Declined`, not `Fault`.** What another system says must
   not drive this context's worker as if it were its own failure.
9. **`submit` returns the store on PostgreSQL too**, where it never changes: one
   contract for both backends lets one scenario run on both.
10. **An event is not a `Fault` and holds no payload.** It goes where more people
    read than the database. A fault is reduced to its name in one function that
    names every variant, so a new one cannot bring its text along.
11. **The limit belongs to the store value.** `within` returns another value, as
    `checked` does, so one call can have its own without an argument on every
    function.
12. **The application owns its tables.** Shire describes no table, writes none
    but its own eight, and has no way to declare a rule over several rows. The
    port, the database's constraints and triggers, and a query that audits the
    rule do that. A decision only names the constraint.
