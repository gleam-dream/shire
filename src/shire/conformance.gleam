//// Runs the same commands on a memory store and on a PostgreSQL store of the
//// same rules, and reports the first difference. A test calls it with the
//// application's own ports.

import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import shire/error.{type Fault}
import shire/internal/coding
import shire/internal/engine
import shire/internal/ledger
import shire/internal/moment
import shire/internal/protocol as p
import shire/port.{type Memory, type Postgres}
import shire/runtime.{type Store}
import shire/workflow.{type Address}

/// One turn for both stores.
pub opaque type Step {
  Step(task: Task, alone: Option(Fault))
}

type Task {
  Submit(id: String, words: String, message: Result(engine.Message, Fault))
  Deliver(within: Int)
}

/// Submit a command under its message ID.
pub fn call(id: String, address: Address(c, a, r), command: c) -> Step {
  let message = engine.message(address, command)
  Step(Submit(id, string.inspect(command), message), None)
}

/// Deliver the queued work that is due next, except work for an outlet or a
/// subscriber, and what follows such work. An event is copied for the
/// subscribers that the database has at the start. The test waits until it is
/// due, for at most `within`. Selection examines the first 1,000 queued
/// items before filtering. Earlier outlet work can hide a local delivery.
/// Keep larger backlog checks in the worker tests.
pub fn deliver(within limit: Duration) -> Step {
  Step(Deliver(moment.milliseconds(limit)), None)
}

/// State a difference: PostgreSQL ends this step with `fault`, and memory,
/// which has no columns and only the constraints of `port.constrained`, records
/// it. Both stores then go on
/// from before the step, so PostgreSQL must have kept nothing of it. A step
/// that ends in any other way is reported.
pub fn only_postgres(step: Step, fails fault: Fault) -> Step {
  Step(..step, alone: Some(fault))
}

/// One of the two stores, how all that the application keeps in it is read
/// back, and the steps.
pub opaque type Side(mode, state) {
  Side(store: Store(mode), read: fn(Store(mode)) -> state, steps: List(Step))
}

/// Make the steps with one function of the application, called once for each
/// side: an address belongs to one definition, and each store has its own.
pub fn side(
  store: Store(mode),
  read: fn(Store(mode)) -> state,
  steps: List(Step),
) -> Side(mode, state) {
  Side(store:, read:, steps:)
}

/// The store of a side, for the random run.
@internal
pub fn store(side: Side(mode, state)) -> Store(mode) {
  side.store
}

/// Give what each step came to, one line for each, such as `accepted 3`,
/// `refused "missing"` or `failed Port("…")`; or the first difference, in
/// words for a person.
///
/// Both stores must hold the same at the start, and the message IDs must be
/// new to the database. After each step these are equal, or it is reported:
///
/// - the state and the facts that the turn loaded, if its port is `recorded`;
/// - the outcome or the fault, and the rest of the receipt;
/// - what each side's `read` gives;
/// - the queued work with its due times, up to the 1000 items due first;
/// - what became of each step that was owed.
///
/// Nothing is left out for the clock. PostgreSQL runs a step first, and the
/// memory store then runs it at the time that PostgreSQL gave the turn.
pub fn run(
  postgres postgres: Side(Postgres, state),
  memory memory: Side(Memory(db), state),
) -> Result(List(String), String) {
  let start = {
    use _ <- result.try(same(
      "the steps",
      list.map(postgres.steps, told),
      list.map(memory.steps, told),
    ))
    equal(postgres, memory)
  }
  use #(postgres, memory) <- result.try(
    start |> result.map_error(report("before the first step", _, [])),
  )
  let steps = list.zip(postgres.steps, memory.steps)
  list.try_fold(steps, #(memory, [], []), fn(so_far, step) {
    let #(memory, owed, before) = so_far
    use turn <- result.try(
      take(postgres.store, memory.store, step.0.task, step.1.task)
      |> result.map_error(report("at a delivery", _, before)),
    )
    let compared = {
      use #(memory, outcome) <- result.try(settled(
        postgres,
        memory,
        step.0.alone,
        turn,
      ))
      let owed = case turn.postgres {
        Ok(#(_, p.Saved(id:, result: "owe", ..))) -> [#(id, turn.name), ..owed]
        _ -> owed
      }
      use _ <- result.map(list.try_each(owed, ended(postgres, memory, _)))
      #(memory, owed, [#(turn.name, outcome), ..before])
    }
    result.map_error(compared, report("at " <> turn.name, _, before))
  })
  |> result.map(fn(done) { list.reverse(done.2) |> list.map(fn(d) { d.1 }) })
}

/// The two sides, equal and at one time. The memory store stands for the same
/// deployment, with the subscriptions that the database has now. The library's
/// own random run calls it again after an operator changed one.
@internal
pub fn begin(
  postgres: Side(Postgres, state),
  memory: Side(Memory(db), state),
) -> Result(#(Side(Postgres, state), Side(Memory(db), state)), String) {
  equal(postgres, memory) |> result.map_error(report("at rest", _, []))
}

/// One turn on both sides, given as what each store does, compared as a step of
/// `run` is. Gives the memory side to go on with, and what the turn came to.
@internal
pub fn turn(
  postgres: Side(Postgres, state),
  memory: Side(Memory(db), state),
  name: String,
  ours: Does(Postgres),
  theirs: Does(Memory(db)),
) -> Result(#(Side(Memory(db), state), String), String) {
  {
    use turn <- result.try(both(
      postgres.store,
      memory.store,
      name,
      ours,
      theirs,
    ))
    settled(postgres, memory, None, turn)
  }
  |> result.map_error(report("at " <> name, _, []))
}

fn equal(
  postgres: Side(Postgres, state),
  memory: Side(Memory(db), state),
) -> Result(#(Side(Postgres, state), Side(Memory(db), state)), Problem) {
  use store <- result.try(
    engine.alike(memory.store, postgres.store) |> result.map_error(unread),
  )
  let memory = Side(..memory, store:)
  use store <- result.try(
    engine.with_copies(postgres.store) |> result.map_error(unread),
  )
  let postgres = Side(..postgres, store:)
  use _ <- result.try(at_rest(postgres, memory))
  use now <- result.try(engine.now(postgres.store) |> result.map_error(unread))
  use store <- result.map(at(memory.store, now))
  #(postgres, Side(..memory, store:))
}

/// The turn judged, and both sides after it.
fn settled(
  postgres: Side(Postgres, state),
  memory: Side(Memory(db), state),
  alone: Option(Fault),
  turn: Turn(db),
) -> Result(#(Side(Memory(db), state), String), Problem) {
  use #(store, outcome) <- result.try(judge(alone, turn))
  let memory = Side(..memory, store:)
  use _ <- result.map(at_rest(postgres, memory))
  #(memory, outcome)
}

/// A step without the address, which differs from side to side.
fn told(step: Step) -> #(String, Option(Fault)) {
  let task = case step.task {
    Submit(id, words, _) -> id <> ": " <> words
    Deliver(within) -> "a delivery within " <> int.to_string(within)
  }
  #(task, step.alone)
}

fn at_rest(
  postgres: Side(Postgres, state),
  memory: Side(Memory(db), state),
) -> Result(Nil, Problem) {
  use _ <- result.try(same(
    "what they hold",
    postgres.read(postgres.store),
    memory.read(memory.store),
  ))
  queues(postgres.store, memory.store)
}

/// An obligation, by its receipt and the name of the step that owed.
fn ended(
  postgres: Side(Postgres, state),
  memory: Side(Memory(db), state),
  owed: #(String, String),
) -> Result(Nil, Problem) {
  let ours = engine.owing(postgres.store, owed.0)
  use ours <- result.try(result.map_error(ours, unread))
  let theirs = engine.owing(memory.store, owed.0)
  use theirs <- result.try(result.map_error(theirs, unread))
  same("what became of " <> owed.1, ours, theirs)
}

// --- one step --------------------------------------------------------------

type Problem {
  Differ(what: String, postgres: String, memory: String)
  Stopped(why: String)
}

/// A step on both stores. `before` is the memory store at the turn's time.
type Turn(db) {
  Turn(
    name: String,
    before: Store(Memory(db)),
    postgres: Result(#(Store(Postgres), p.Saved), Fault),
    memory: Result(#(Store(Memory(db)), p.Saved), Fault),
  )
}

/// What one store does for a step.
type Does(mode) =
  fn(Store(mode)) -> Result(#(Store(mode), p.Saved), Fault)

fn take(
  postgres: Store(Postgres),
  memory: Store(Memory(db)),
  ours: Task,
  theirs: Task,
) -> Result(Turn(db), Problem) {
  case ours, theirs {
    Submit(id, words, message), Submit(message: other, ..) ->
      both(
        postgres,
        memory,
        id <> ": " <> words,
        submit(_, id, message),
        submit(_, id, other),
      )
    Deliver(within), _ | _, Deliver(within) -> {
      use ticket <- result.try(next(postgres, within))
      let work = engine.work(ticket)
      // Both queues were equal after the step before.
      let assert Ok(same) =
        list.find(engine.pending(memory), fn(t) { engine.work(t) == work })
      let name = "a delivery to " <> words(postgres, work.message)
      both(postgres, memory, name, engine.deliver(_, ticket), engine.deliver(
        _,
        same,
      ))
    }
  }
}

fn both(
  postgres: Store(Postgres),
  memory: Store(Memory(db)),
  name: String,
  ours: Does(Postgres),
  theirs: Does(Memory(db)),
) -> Result(Turn(db), Problem) {
  let ours = ours(postgres)
  use memory <- result.map(follow(memory, postgres, ours))
  Turn(name, memory, ours, theirs(memory))
}

fn submit(
  store: Store(mode),
  id: String,
  message: Result(engine.Message, Fault),
) -> Result(#(Store(mode), p.Saved), Fault) {
  use message <- result.try(message)
  engine.accept(store, id, message, p.Asked(0, None))
}

/// The memory store at the time of PostgreSQL's turn. A fault records no time,
/// so it is the time just after it, unless that may be too late for the fault.
fn follow(
  memory: Store(Memory(db)),
  postgres: Store(Postgres),
  turn: Result(#(Store(Postgres), p.Saved), Fault),
) -> Result(Store(Memory(db)), Problem) {
  use time <- result.try(case turn {
    Ok(#(_, saved)) -> Ok(saved.time)
    Error(error.TooEarly) -> Ok(0)
    Error(_) -> engine.now(postgres) |> result.map_error(unread)
  })
  at(memory, time)
}

/// Memory's clock never goes back. So an ID that the database had before the
/// comparison, whose receipt is older, gives another time in memory.
fn at(
  memory: Store(Memory(db)),
  time: Int,
) -> Result(Store(Memory(db)), Problem) {
  use now <- result.try(engine.now(memory) |> result.map_error(unread))
  engine.set_time(memory, int.max(now, time)) |> result.map_error(unread)
}

fn next(
  postgres: Store(Postgres),
  within: Int,
) -> Result(engine.Ticket, Problem) {
  let outlets = engine.unlinked(postgres, [])
  use queued <- result.try(
    engine.upcoming(postgres, most) |> result.map_error(unread),
  )
  let own =
    list.filter(queued, fn(t) {
      case p.target(engine.destination(t)) {
        p.Declared(name) -> !list.contains(outlets, name)
        p.Copies(..) | p.Replies -> False
      }
    })
  let first =
    list.find(own, fn(t) {
      let work = engine.work(t)
      !list.any(queued, fn(other) { p.waits_for(work, engine.work(other)) })
    })
  case first {
    Error(Nil) if own != [] ->
      Error(Stopped("the queued work follows a message to an outlet"))
    Error(Nil) -> Error(Stopped("no work is queued"))
    Ok(ticket) -> wait(postgres, ticket, within)
  }
}

fn wait(
  postgres: Store(Postgres),
  ticket: engine.Ticket,
  within: Int,
) -> Result(engine.Ticket, Problem) {
  use now <- result.try(engine.now(postgres) |> result.map_error(unread))
  let left = engine.due(ticket) - now
  case left <= 0, left <= within {
    True, _ -> Ok(ticket)
    _, True -> {
      process.sleep(left)
      wait(postgres, ticket, within)
    }
    _, False ->
      Error(Stopped(
        "the next work is due in "
        <> int.to_string(left)
        <> " ms, and the step waits "
        <> int.to_string(within),
      ))
  }
}

fn unread(fault: Fault) -> Problem {
  Stopped("a store could not be read: " <> string.inspect(fault))
}

// --- comparing -------------------------------------------------------------

/// The memory store to go on with, and what the step came to.
fn judge(
  alone: Option(Fault),
  turn: Turn(db),
) -> Result(#(Store(Memory(db)), String), Problem) {
  let differ = Differ(_, outcome(turn.postgres), outcome(turn.memory))
  case alone, turn.postgres, turn.memory {
    None, Ok(#(_, a)), Ok(#(memory, b)) -> {
      use _ <- result.try(loaded(a, b))
      let said = outcome(turn.postgres)
      use _ <- result.try(case said == outcome(turn.memory) {
        True -> Ok(Nil)
        False -> Error(differ("the outcome"))
      })
      use _ <- result.map(same("the receipt", a, b))
      #(memory, said)
    }
    None, Error(a), Error(b) if a == b ->
      Ok(#(turn.before, outcome(turn.postgres)))
    None, _, _ -> Error(differ("the outcome"))
    Some(fault), Error(a), Ok(_) if a == fault ->
      Ok(#(turn.before, outcome(turn.postgres) <> " on PostgreSQL alone"))
    Some(fault), _, _ ->
      Error(differ(
        "the outcome, which was to be "
        <> string.inspect(fault)
        <> " on PostgreSQL alone",
      ))
  }
}

/// What recorded ports loaded comes first: it explains another outcome.
fn loaded(a: p.Saved, b: p.Saved) -> Result(Nil, Problem) {
  use _ <- result.try(same("the time of the turn", a.time, b.time))
  case ledger.kept(a.trace), ledger.kept(b.trace) {
    Ok(Some(a)), Ok(Some(b)) -> {
      let read = fn(what, a, b) {
        case a == b {
          True -> Ok(Nil)
          False -> Error(Differ(what, opened(a), opened(b)))
        }
      }
      use _ <- result.try(read("the state it loaded", a.state, b.state))
      read("the facts it loaded", a.facts, b.facts)
    }
    _, _ -> Ok(Nil)
  }
}

fn same(what: String, a: a, b: a) -> Result(Nil, Problem) {
  case a == b {
    True -> Ok(Nil)
    False -> Error(Differ(what, string.inspect(a), string.inspect(b)))
  }
}

const most = 1000

fn queued(store: Store(mode)) -> Result(List(p.Work), Problem) {
  engine.upcoming(store, most)
  |> result.map(list.map(_, engine.work))
  |> result.map_error(unread)
}

fn queues(
  postgres: Store(Postgres),
  memory: Store(Memory(db)),
) -> Result(Nil, Problem) {
  use a <- result.try(queued(postgres))
  use b <- result.try(queued(memory))
  // Memory has no quarantine, and `upcoming` leaves out what is in it.
  use paused <- result.try(
    runtime.quarantined(postgres, most) |> result.map_error(unread),
  )
  let b =
    list.filter(b, fn(w) { !list.any(paused, fn(item) { item.id == w.id }) })
  let only = fn(these, others) {
    list.filter(these, fn(w) { !list.contains(others, w) })
    |> list.map(fn(w: p.Work) {
      words(postgres, w.message)
      <> " due at "
      <> int.to_string(w.due)
      <> " as "
      <> w.id
      <> case w.slot {
        Some(slot) -> " as deadline " <> opened(slot)
        None -> ""
      }
    })
    |> string.join("; ")
  }
  case a == b {
    True -> Ok(Nil)
    False ->
      Error(Differ("the work that only one has queued", only(a, b), only(b, a)))
  }
}

// --- words -----------------------------------------------------------------

fn outcome(turn: Result(#(Store(mode), p.Saved), Fault)) -> String {
  case turn {
    Ok(#(store, saved)) -> engine.described(store, saved).1
    Error(fault) -> "failed " <> string.inspect(fault)
  }
}

fn words(store: Store(mode), message: p.Envelope) -> String {
  let unsaid = p.receipt("", "", message, 0, p.Later, "")
  message.target <> " " <> engine.described(store, unsaid).0
}

/// A stored text with its parts readable: `some.Nw.OA` is `(some, 7, 8)`. Only
/// the port knows the codec, so this goes by the text: what does not decode as
/// a part is a tag.
fn opened(text: String) -> String {
  case parts(text) {
    [_] -> text
    parts -> {
      let parts = {
        use part <- list.map(parts)
        coding.parse(part) |> result.map(opened) |> result.unwrap(part)
      }
      "(" <> string.join(parts, ", ") <> ")"
    }
  }
}

fn parts(text: String) -> List(String) {
  case coding.split_once(text) {
    Ok(#(part, rest)) -> [part, ..parts(rest)]
    Error(Nil) -> [text]
  }
}

fn report(
  place: String,
  problem: Problem,
  before: List(#(String, String)),
) -> String {
  let found = case problem {
    Stopped(why) -> "stopped " <> place <> ": " <> why
    Differ(what, postgres, memory) ->
      "the stores differ "
      <> place
      <> "\n"
      <> what
      <> "\n  PostgreSQL: "
      <> postgres
      <> "\n  memory:     "
      <> memory
  }
  let steps =
    list.reverse(before)
    |> list.map(fn(step) { "\n  " <> step.0 <> " -> " <> step.1 })
  case steps {
    [] -> found
    _ -> found <> "\nthe steps before it" <> string.concat(steps)
  }
}
