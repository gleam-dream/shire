//// A workflow's deadlines are its partition's timers and nothing else, on
//// each backend. A deadline that fired is spent: declared again unchanged,
//// by the firing's own turn or a later one, by a wait or a keep, it never
//// fires again, and only a new instant arms it again. Every deadline a
//// move declares is armed at its instant and fires then, unless a later
//// move drops or moves it; one moved fires only at its new instant, one
//// dropped never, an earlier instance never. A move's own effects never
//// change its timers. A run with nothing armed rests, and the move that
//// leaves it so settles what it owes, the firing of its last deadline
//// among them. A firing crashed, replayed or taken twice fires once. A run
//// stored as the library once stored it carries on.

import canton.{Applied, Owed}
import canton/backend.{type Backend}
import canton/contract.{type Codec, Codec, DecodeError}
import canton/memory
import canton/simulation
import canton/storage
import canton/system.{type Context, type System, Settled, Stale}
import canton/work.{type Work, Fire}
import canton/workflow.{
  type Answering, type Next, AnswerAtRest, AnswerNow, Keep, Rest, Wait,
}
import canton_conformance/rig.{type Rig}
import canton_conformance/scenario
import canton_conformance/support/codecs
import canton_conformance/support/listing
import canton_conformance/support/origin.{type Origin}
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_firing_that_declares_its_wait_again_fires_once),
    scenario.of(a_firing_kept_fires_once),
    scenario.of(an_instant_finer_than_a_store_keeps_fires_once),
    scenario.of(waiting_again_on_a_new_instant_arms_it),
    scenario.of(several_deadlines_fire_each_once_and_the_others_stay_armed),
    scenario.of(a_moved_deadline_fires_at_its_new_instant_and_a_dropped_never),
    scenario.of(an_earlier_instance_of_a_deadline_never_fires),
    scenario.of(a_deadline_dropped_and_declared_again_is_armed_again),
    scenario.of(own_effects_never_change_a_runs_timers),
    scenario.of(a_command_answered_at_rest_on_spent_deadlines_is_answered),
    scenario.of(answered_now_is_never_owed_and_never_settled_again),
    scenario.of(a_firing_that_declares_its_wait_again_fires_once_across_faults),
    scenario.of(a_run_stored_before_carries_on),
  ]
}

pub type Timer {
  T(name: String)
}

/// What a run does when one of its deadlines fires.
pub type OnFire {
  /// Declares the same wait again, the identical one, in the same state.
  Restate
  /// Keeps its timers as they stand, in the same state.
  KeepSame
  /// Keeps its timers as they stand, in a new state.
  KeepNew
}

pub type State {
  /// `declared`: the deadlines its last wait named, each a timer and its
  /// instant; what the rules keep of them, not the library.
  State(label: String, declared: List(#(String, Timestamp)), on_fire: OnFire)
}

pub type Command {
  /// Wait on `deadlines`, in a state labelled `label`; rest if there are
  /// none.
  Declare(
    run: String,
    label: String,
    deadlines: List(#(String, Timestamp)),
    on_fire: OnFire,
    now: Bool,
  )
  /// Declare again the wait the state names, the identical one.
  Restated(run: String, now: Bool)
  /// Keep the timers as they stand, in a state labelled `label`.
  Hold(run: String, label: String, now: Bool)
  /// Rest.
  Stop(run: String, now: Bool)
  /// A move whose own effects arm and disarm the run's timers.
  Meddle(run: String, how: Meddling)
}

pub type Meddling {
  /// Waits on the same deadlines, disarming the first itself.
  WaitDisarming
  /// Waits on the same deadlines, arming the first itself elsewhere.
  WaitArming
  /// Keeps, disarming the first deadline itself.
  KeepDisarming
  /// Rests, arming the first deadline itself.
  RestArming
}

fn t0() -> Timestamp {
  timestamp.from_unix_seconds(1_000_000)
}

fn at(minutes: Int) -> Timestamp {
  timestamp.add(t0(), duration.minutes(minutes))
}

fn timers() -> Codec(Timer) {
  Codec(encode: fn(timer: Timer) { "t:" <> timer.name }, decode: fn(text) {
    case text {
      "t:" <> name -> Ok(T(name))
      _ -> Error(DecodeError("not a timer: " <> text))
    }
  })
}

fn until(deadlines: List(#(String, Timestamp))) -> workflow.Deadlines(Timer) {
  let assert [#(first, first_at), ..rest] = deadlines
  list.fold(
    rest,
    workflow.deadline(at: first_at, fires: T(first)),
    fn(set, one) { workflow.also(set, at: one.1, fires: T(one.0)) },
  )
}

fn waiting(state: State, effects) -> Next(State, Timer) {
  case state.declared {
    [] -> Rest(state, effects)
    declared -> Wait(state, until: until(declared), effects:)
  }
}

fn answering(now: Bool, next: Next(State, Timer)) -> Answering(State, Timer) {
  case now {
    True -> AnswerNow(next)
    False -> AnswerAtRest(next)
  }
}

fn decide(
  state: State,
  _at: Timestamp,
  command: Command,
) -> Result(Answering(State, Timer), Nil) {
  Ok(case command {
    Declare(label:, deadlines:, on_fire:, now:, ..) ->
      answering(now, waiting(State(label, deadlines, on_fire), []))
    Restated(now:, ..) -> answering(now, waiting(state, []))
    Hold(label:, now:, ..) -> answering(now, Keep(State(..state, label:), []))
    Stop(now:, ..) -> answering(now, Rest(state, []))
    Meddle(how:, ..) -> {
      let assert [#(first, first_at), ..] = state.declared
      AnswerNow(case how {
        WaitDisarming -> waiting(state, [canton.disarm(T(first))])
        WaitArming ->
          waiting(state, [
            canton.arm(
              at: timestamp.add(first_at, duration.hours(1)),
              timer: T(first),
            ),
          ])
        KeepDisarming -> Keep(state, [canton.disarm(T(first))])
        RestArming -> Rest(state, [canton.arm(at: first_at, timer: T(first))])
      })
    }
  })
}

fn fire(
  state: State,
  _at: Timestamp,
  _timer: Timer,
) -> Result(Next(State, Timer), String) {
  Ok(case state.on_fire {
    Restate -> waiting(state, [])
    KeepSame -> Keep(state, [])
    KeepNew -> Keep(State(..state, label: state.label <> "+"), [])
  })
}

type World {
  World(
    system: System(Origin),
    clock: memory.Clock,
    faulty: simulation.Faulty,
    watch: Context(State, Command, Timer, String, Nil, Origin),
  )
}

fn definition(storage) -> workflow.Defined(State, Command, Timer, String, Nil) {
  canton.context(
    named: contract.name("watch"),
    storage:,
    evolve: workflow.evolve,
  )
  |> canton.accepts_answering(
    contract.inbox(
      of: contract.name("watch"),
      commands: codecs.term(),
      key: fn(command: Command) { contract.partition(command.run) },
    )
      |> contract.answering(with: codecs.term()),
    decide: workflow.deciding(decide),
    answer: fn(_command, state: State, _changes) { state.label },
  )
  |> canton.timers(codec: timers(), fire: workflow.reacting(fire))
}

fn world(rig: Rig) -> World {
  let clock = memory.clock(at: t0())
  let #(backend, faulty) = simulation.faulty(rig.backend(rig, clock))
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(
      definition(
        rig.storage(rig, fn(_) { State("new", [], on_fire: KeepSame) }),
      ),
    )
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(watch) = system.get(started, handle)
  World(started, clock, faulty, watch)
}

fn send(world: World, id: String, command: Command) {
  system.send(world.watch, contract.id(id), origin.a_test(), command)
}

fn read(world: World) -> system.Snapshot(State, Timer) {
  let assert Ok(read) = system.read(world.watch, contract.partition("w"))
  read
}

/// What the run waits on: its timers armed, each with its instant.
fn armed(world: World) -> List(#(String, Timestamp)) {
  list.map(read(world).armed, fn(one) { #({ one.timer }.name, one.due) })
  |> list.sort(fn(a, b) { timestamp.compare(a.1, b.1) })
}

fn set(world: World, to: Timestamp) -> Nil {
  memory.set(world.clock, to:)
}

fn is_fire(work: Work) -> Bool {
  case work {
    Fire(_) -> True
    _ -> False
  }
}

/// Perform every piece of work pending, again and again until none is
/// left, at most a hundred times: how many firings committed, which a
/// deadline that loops would never stop adding to.
fn drain(world: World) -> Int {
  drain_from(world, 0, 100)
}

fn drain_from(world: World, fired: Int, left: Int) -> Int {
  case listing.pending(world.system), left {
    [], _ -> fired
    _, 0 -> fired
    [work, ..], _ -> {
      let done = listing.perform(world.system, work)
      let fired = case is_fire(work), done {
        True, Settled -> fired + 1
        _, _ -> fired
      }
      drain_from(world, fired, left - 1)
    }
  }
}

/// The turns committed in the run.
fn turns(world: World) -> Int {
  read(world).turns
}

fn owed(world: World) -> List(contract.Id) {
  list.map(read(world).owed, fn(one) { one.id })
}

fn declare(
  world: World,
  id: String,
  deadlines: List(#(String, Timestamp)),
  on_fire: OnFire,
) {
  send(world, id, Declare("w", "open", deadlines, on_fire, now: False))
}

// No loop.

fn a_firing_that_declares_its_wait_again_fires_once(rig: Rig) {
  let world = world(rig)
  assert declare(world, "d", [#("a", at(10))], Restate) == Owed
  assert armed(world) == [#("a", at(10))]
  let before = turns(world)
  set(world, at(10))
  // It fires, and its turn declares the identical wait again, in the same
  // state: the deadline is spent, so nothing is armed.
  assert drain(world) == 1
  assert turns(world) == before + 1
  assert armed(world) == []
  // Long after, nothing fires again.
  set(world, at(10_000))
  assert drain(world) == 0
  assert turns(world) == before + 1
  // A later turn declares the identical wait again, by a wait and by a
  // keep, answered now or at rest: the deadline stays spent.
  assert send(world, "r1", Restated("w", now: True)) == Applied("open")
  assert send(world, "r2", Restated("w", now: False)) == Applied("open")
  assert send(world, "h1", Hold("w", "open", now: True)) == Applied("open")
  assert send(world, "h2", Hold("w", "held", now: False)) == Applied("held")
  assert armed(world) == []
  assert drain(world) == 0
  // With nothing armed it rested when it fired, and answered what it owed.
  assert declare(world, "d", [#("a", at(10))], Restate) == Applied("open")
  assert owed(world) == []
}

fn a_firing_kept_fires_once(rig: Rig) {
  let world = world(rig)
  assert declare(world, "d", [#("a", at(10)), #("b", at(10))], KeepNew) == Owed
  set(world, at(10))
  // Both fire, each once, each keeping its timers as they stand.
  assert drain(world) == 2
  assert read(world).state.label == "open++"
  assert armed(world) == []
  set(world, at(10_000))
  assert drain(world) == 0
  assert owed(world) == []
}

fn an_instant_finer_than_a_store_keeps_fires_once(rig: Rig) {
  let world = world(rig)
  // An instant with nanoseconds, as a clock may give: a deadline is kept
  // to the microsecond, as a store reads it back.
  let fine = timestamp.add(at(10), duration.nanoseconds(123_456_789))
  let kept = timestamp.add(at(10), duration.nanoseconds(123_456_000))
  assert declare(world, "d", [#("a", fine)], Restate) == Owed
  assert armed(world) == [#("a", kept)]
  set(world, at(11))
  assert drain(world) == 1
  assert armed(world) == []
  set(world, at(10_000))
  assert drain(world) == 0
  assert send(world, "r", Restated("w", now: True)) == Applied("open")
  assert drain(world) == 0
}

fn waiting_again_on_a_new_instant_arms_it(rig: Rig) {
  let world = world(rig)
  assert declare(world, "d1", [#("a", at(10))], Restate) == Owed
  set(world, at(10))
  assert drain(world) == 1
  // The same timer at a new instant: armed, and it fires then, once.
  assert declare(world, "d2", [#("a", at(20))], Restate) == Owed
  assert armed(world) == [#("a", at(20))]
  set(world, timestamp.add(at(20), duration.seconds(-1)))
  assert drain(world) == 0
  set(world, at(20))
  assert drain(world) == 1
  set(world, at(10_000))
  assert drain(world) == 0
  // And at an instant already past: armed, and it fires at once, once.
  assert declare(world, "d3", [#("a", at(30))], Restate) == Owed
  assert armed(world) == [#("a", at(30))]
  assert drain(world) == 1
  assert drain(world) == 0
}

// No skip.

fn several_deadlines_fire_each_once_and_the_others_stay_armed(rig: Rig) {
  let world = world(rig)
  let three = [#("a", at(10)), #("b", at(20)), #("c", at(30))]
  assert declare(world, "d", three, Restate) == Owed
  set(world, at(10))
  assert drain(world) == 1
  assert armed(world) == [#("b", at(20)), #("c", at(30))]
  // Kept, and the identical wait declared again: the others stay armed,
  // and the spent one spent.
  assert send(world, "h", Hold("w", "held", now: True)) == Applied("held")
  assert armed(world) == [#("b", at(20)), #("c", at(30))]
  assert send(world, "r", Restated("w", now: False)) == Owed
  assert armed(world) == [#("b", at(20)), #("c", at(30))]
  // Each fires at its instant, not before, once.
  set(world, timestamp.add(at(20), duration.seconds(-1)))
  assert drain(world) == 0
  set(world, at(20))
  assert drain(world) == 1
  assert armed(world) == [#("c", at(30))]
  assert owed(world) == [contract.id("d"), contract.id("r")]
  set(world, at(30))
  assert drain(world) == 1
  assert armed(world) == []
  assert owed(world) == []
  set(world, at(10_000))
  assert drain(world) == 0
}

fn a_moved_deadline_fires_at_its_new_instant_and_a_dropped_never(rig: Rig) {
  let world = world(rig)
  assert declare(world, "d1", [#("a", at(10)), #("b", at(20))], KeepSame)
    == Owed
  set(world, at(5))
  // `a` moved later, `b` dropped.
  assert declare(world, "d2", [#("a", at(15))], KeepSame) == Owed
  assert armed(world) == [#("a", at(15))]
  set(world, at(10))
  assert drain(world) == 0
  set(world, at(15))
  assert drain(world) == 1
  set(world, at(10_000))
  assert drain(world) == 0
}

fn an_earlier_instance_of_a_deadline_never_fires(rig: Rig) {
  let world = world(rig)
  assert declare(world, "d1", [#("a", at(10))], KeepSame) == Owed
  set(world, at(10))
  let assert [Fire(_) as late] = listing.pending(world.system)
  // Moved before its firing is performed: the earlier instance is stale.
  assert declare(world, "d2", [#("a", at(50))], KeepSame) == Owed
  assert listing.perform(world.system, late) == Stale
  assert armed(world) == [#("a", at(50))]
  set(world, at(50))
  assert drain(world) == 1
  assert drain(world) == 0
}

fn a_deadline_dropped_and_declared_again_is_armed_again(rig: Rig) {
  let world = world(rig)
  assert declare(world, "d1", [#("a", at(10))], Restate) == Owed
  set(world, at(10))
  assert drain(world) == 1
  // Dropped: its spent instant is forgotten.
  assert declare(world, "d2", [#("b", at(20))], Restate) == Owed
  assert armed(world) == [#("b", at(20))]
  // Declared again at the instant it fired at, now past: a new deadline,
  // armed, and it fires once.
  set(world, at(12))
  assert declare(world, "d3", [#("a", at(10)), #("b", at(20))], Restate) == Owed
  assert armed(world) == [#("a", at(10)), #("b", at(20))]
  assert drain(world) == 1
  assert armed(world) == [#("b", at(20))]
  assert drain(world) == 0
}

// The move's own effects.

fn own_effects_never_change_a_runs_timers(rig: Rig) {
  let world = world(rig)
  let two = [#("a", at(10)), #("b", at(20))]
  assert declare(world, "d", two, KeepSame) == Owed
  let meddle = fn(id, how) {
    assert send(world, id, Meddle("w", how)) == Applied("open")
    assert armed(world) == two
  }
  meddle("m1", WaitDisarming)
  meddle("m2", WaitArming)
  meddle("m3", KeepDisarming)
  // Each fires at its instant still.
  set(world, at(20))
  assert drain(world) == 2
  // Resting, though its own effects arm a deadline: nothing armed, and
  // what it owed answered.
  let later = [#("a", at(30)), #("b", at(40))]
  assert declare(world, "d2", later, KeepSame) == Owed
  assert armed(world) == later
  assert send(world, "m4", Meddle("w", RestArming)) == Applied("open")
  assert armed(world) == []
  assert owed(world) == []
  set(world, at(10_000))
  assert drain(world) == 0
}

// Owed answers.

fn a_command_answered_at_rest_on_spent_deadlines_is_answered(rig: Rig) {
  let world = world(rig)
  assert declare(world, "d", [#("a", at(10))], KeepSame) == Owed
  set(world, at(10))
  assert drain(world) == 1
  assert owed(world) == []
  // The identical wait declared again, answered at rest: every deadline
  // is spent, so the run rests, and the command is answered in its turn.
  assert send(world, "r", Restated("w", now: False)) == Applied("open")
  assert owed(world) == []
}

fn answered_now_is_never_owed_and_never_settled_again(rig: Rig) {
  let world = world(rig)
  assert declare(world, "d", [#("a", at(10))], KeepSame) == Owed
  assert send(world, "n", Hold("w", "noted", now: True)) == Applied("noted")
  assert owed(world) == [contract.id("d")]
  // The rest settles what was owed, answered from the state it leaves.
  assert send(world, "s", Stop("w", now: False)) == Applied("noted")
  assert declare(world, "d", [#("a", at(10))], KeepSame) == Applied("noted")
  assert owed(world) == []
  // The one answered now keeps its own answer, given once.
  assert send(world, "n", Hold("w", "noted", now: True)) == Applied("noted")
}

// Crashes and retries.

fn a_firing_that_declares_its_wait_again_fires_once_across_faults(rig: Rig) {
  let world = world(rig)
  assert declare(world, "d", [#("a", at(10))], Restate) == Owed
  set(world, at(10))
  let before = turns(world)
  // Its commit lost on its way: nothing written, and it fires later.
  let assert [Fire(_) as firing] = listing.pending(world.system)
  simulation.inject(world.faulty, [simulation.LoseCommit])
  let _ = listing.perform(world.system, firing)
  assert turns(world) == before
  assert armed(world) == [#("a", at(10))]
  // Its reply lost after it committed: written, and spent.
  set(world, at(11))
  let assert [Fire(_) as firing] = listing.pending(world.system)
  simulation.inject(world.faulty, [simulation.LoseReply])
  let _ = listing.perform(world.system, firing)
  assert turns(world) == before + 1
  assert armed(world) == []
  // Taken again, twice: nothing runs.
  assert listing.perform(world.system, firing) == Stale
  assert listing.perform(world.system, firing) == Stale
  set(world, at(10_000))
  assert drain(world) == 0
  assert turns(world) == before + 1
  assert owed(world) == []
}

// Runs stored before.

/// A run's state as a document, in the format `reading` is given.
fn labels() -> Codec(String) {
  Codec(encode: fn(label) { "label:" <> label }, decode: fn(text) {
    case text {
      "label:" <> label -> Ok(label)
      _ -> Error(DecodeError("not a label: " <> text))
    }
  })
}

/// The text the library once stored a run as, its state beside where it
/// stood, as its codec of runs wrote it.
fn stored_before(
  state: String,
  deadlines: List(#(Timestamp, String)),
) -> String {
  let field = fn(text) {
    int.to_string(bit_array.byte_size(bit_array.from_string(text)))
    <> ":"
    <> text
  }
  case deadlines {
    [] -> "resting|" <> field(state)
    _ ->
      "waiting|"
      <> int.to_string(list.length(deadlines))
      <> "|"
      <> field(state)
      <> string.concat(
        list.map(deadlines, fn(one) {
          let #(seconds, nanoseconds) =
            timestamp.to_unix_seconds_and_nanoseconds(one.0)
          int.to_string(seconds)
          <> "|"
          <> int.to_string(nanoseconds)
          <> "|"
          <> field(one.1)
        }),
      )
  }
}

/// The context as the library once ran it, writing what it wrote: the
/// run's text, its deadline's timer armed, and the command owed.
fn before(backend: Backend) {
  let definition =
    canton.context(
      named: contract.name("watch"),
      storage: storage.document(
        codec: Codec(fn(text) { text }, Ok),
        initial: fn(_) { stored_before("label:new", []) },
      ),
      evolve: fn(_, text) { text },
    )
    |> canton.accepts_answering(
      contract.inbox(
        of: contract.name("watch"),
        commands: codecs.term(),
        key: fn(command: #(String, Bool)) { contract.partition(command.0) },
      )
        |> contract.answering(with: codecs.term()),
      decide: fn(_, _, command: #(String, Bool)) {
        case command.1 {
          True ->
            canton.Owe(
              [
                stored_before("label:open", [
                  #(at(10), timers().encode(T("a"))),
                ]),
              ],
              [canton.arm(at: at(10), timer: T("a"))],
            )
          False -> canton.Accept([stored_before("label:closed", [])], [])
        }
      },
      answer: fn(_, _, _) { "" },
    )
    |> canton.timers(codec: timers(), fire: fn(_, _, _) {
      canton.Reaction([], [])
    })
  let #(plan, handle) =
    system.plan(origins: origin.codec()) |> system.add(definition)
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(ctx) = system.get(started, handle)
  ctx
}

/// The same context as a workflow, whose state is a label, read with
/// `reading`; firing, it declares its wait again.
fn after(backend: Backend) {
  let definition =
    canton.context(
      named: contract.name("watch"),
      storage: storage.document(
        codec: workflow.reading(state: labels()),
        initial: fn(_) { "new" },
      ),
      evolve: workflow.evolve,
    )
    |> canton.accepts_answering(
      contract.inbox(
        of: contract.name("watch"),
        commands: codecs.term(),
        key: fn(command: #(String, Bool)) { contract.partition(command.0) },
      )
        |> contract.answering(with: codecs.term()),
      decide: workflow.deciding(fn(state, _, _command: #(String, Bool)) {
        Ok(AnswerNow(Keep(state <> " seen", [])))
      }),
      answer: fn(_, state, _) { state },
    )
    |> canton.timers(
      codec: timers(),
      fire: workflow.reacting(fn(state, _, _) {
        Ok(
          Wait(
            state,
            until: workflow.deadline(at: at(10), fires: T("a")),
            effects: [],
          ),
        )
      }),
    )
  let #(plan, handle) =
    system.plan(origins: origin.codec()) |> system.add(definition)
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(ctx) = system.get(started, handle)
  #(started, ctx)
}

fn a_run_stored_before_carries_on(rig: Rig) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let old = before(backend)
  let send = fn(ctx, id, command) {
    system.send(ctx, contract.id(id), origin.a_test(), command)
  }
  // Stored as the library once stored them: one run waiting on a
  // deadline, its command owed, and one resting.
  assert send(old, "w", #("w", True)) == Owed
  assert send(old, "r", #("r", False)) == Applied("")
  let #(new, ctx) = after(backend)
  let assert Ok(waiting) = system.read(ctx, contract.partition("w"))
  assert waiting.state == "open"
  assert waiting.armed == [system.Armed(T("a"), at(10))]
  let assert Ok(resting) = system.read(ctx, contract.partition("r"))
  assert resting.state == "closed"
  assert resting.armed == []
  // A move keeps the wait as it stands, and writes the state alone.
  assert send(ctx, "k", #("w", True)) == Applied("open seen")
  let assert Ok(kept) = system.read(ctx, contract.partition("w"))
  assert kept.armed == [system.Armed(T("a"), at(10))]
  // It fires at its instant, once, and declares its wait again: spent, it
  // rests, and answers what was owed before.
  memory.set(clock, to: at(10))
  assert listing.settle(new) == 1
  memory.set(clock, to: at(10_000))
  assert listing.settle(new) == 0
  let assert Ok(rested) = system.read(ctx, contract.partition("w"))
  assert rested.armed == []
  assert rested.owed == []
  assert send(ctx, "w", #("w", True)) == Applied("open seen")
  assert send(ctx, "k2", #("r", False)) == Applied("closed seen")
}
