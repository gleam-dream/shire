//// The depth of a chain: a message made in a turn is one deeper than the
//// turn's input, a direct command is at depth zero, and a message past
//// the system's deepest parks at once for a person, with its depth as its
//// reason. A timer that waits for the clock begins a new chain; one due at
//// once continues its chain. An outside call's result begins a new chain,
//// however it came; an ask's answer is one deeper than the ask.

import gleam/erlang/process
import gleam/list
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import shire.{Accept, Reaction}
import shire/contract.{type Inbox}
import shire/memory
import shire/system.{type StateMachine, type System, Options}
import shire/work.{Deliver, Fire, LineId}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/codecs
import shire_conformance/support/ledger
import shire_conformance/support/listing
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/reads
import shire_conformance/support/tabs

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(two_state_machines_converse_to_the_deepest_and_no_further),
    scenario.of(
      a_chain_past_the_deepest_parks_with_its_depth_and_runs_on_when_retried_under_a_greater_one,
    ),
    scenario.of(a_retry_under_the_same_deepest_parks_again),
    scenario.of(
      a_timer_due_at_once_continues_its_chain_and_parks_past_the_deepest,
    ),
    scenario.of(
      a_state_machine_that_hears_itself_runs_until_the_deepest_and_its_reminders_begin_new_chains,
    ),
    scenario.of(
      a_call_s_result_begins_a_new_chain_so_sequential_calls_run_past_the_deepest,
    ),
    scenario.of(a_call_completed_later_begins_a_new_chain),
    scenario.of(
      a_call_whose_patience_lapses_begins_a_new_chain_with_its_uncertain_result,
    ),
    scenario.of(
      two_state_machines_that_ask_each_other_for_ever_park_past_the_deepest,
    ),
  ]
}

fn t0() -> Timestamp {
  timestamp.from_unix_seconds(1_000_000)
}

/// What a player is sent: a rally of `n` more strokes, to return to the
/// other player; or a spin, which arms a timer due at once that arms the
/// next, for ever.
type Stroke {
  Volley(n: Int)
  Spin
}

fn court(name: String) -> Inbox(Stroke, Nil, Nil) {
  contract.inbox(of: contract.name(name), commands: codecs.term(), key: fn(_) {
    contract.partition("court")
  })
}

/// A player that keeps every stroke it took and returns each volley to
/// `other` while strokes are left.
fn player(
  rig: Rig,
  name: String,
  other: String,
) -> shire.Defined(List(Int), Int, Stroke, Int, Nil, Nil) {
  shire.state_machine(
    named: contract.name(name),
    storage: rig.storage(rig, fn(_) { [] }),
    evolve: fn(taken, stroke) { list.append(taken, [stroke]) },
  )
  |> shire.accepts(court(name), decide: fn(_, at, stroke) {
    case stroke {
      Volley(0) -> Accept([0], [])
      Volley(n) -> Accept([n], [shire.tell(court(other), Volley(n - 1))])
      Spin -> Accept([0], [shire.arm(at:, timer: 1)])
    }
  })
  |> shire.timers(codec: codecs.term(), fire: fn(_, at, spun) {
    Reaction([spun], [shire.arm(at:, timer: spun + 1)])
  })
}

type Players {
  Players(
    system: System(Origin),
    ping: StateMachine(List(Int), Stroke, Int, Nil, Nil, Origin),
    pong: StateMachine(List(Int), Stroke, Int, Nil, Nil, Origin),
  )
}

fn start(rig: Rig, backend, deepest: Int) -> Players {
  let #(plan, ping) =
    system.plan(origins: origin.codec())
    |> system.add(player(rig, "ping", "pong"))
  let #(plan, pong) = system.add(plan, player(rig, "pong", "ping"))
  let options = Options(..system.defaults(), deepest:)
  let assert Ok(started) = system.start_with(plan, on: backend, options:)
  let assert Ok(ping) = system.get(started, ping)
  let assert Ok(pong) = system.get(started, pong)
  Players(system: started, ping:, pong:)
}

fn serve(players: Players, id: String, stroke: Stroke) -> Nil {
  assert system.send(players.ping, contract.id(id), origin.a_test(), stroke)
    == shire.Applied(Nil)
}

fn taken(
  state_machine: StateMachine(List(Int), Stroke, Int, Nil, Nil, Origin),
) {
  let assert Ok(taken) = reads.state(state_machine, contract.partition("court"))
  taken
}

fn parked_why(system: System(Origin)) -> List(#(work.Work, work.Why(String))) {
  listing.parked(system)
  |> list.map(fn(one: system.ParkedWork(String)) { #(one.work, one.why) })
}

fn two_state_machines_converse_to_the_deepest_and_no_further(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  // A serve of four is returned at depths 1 to 4: every stroke is taken.
  let players = start(rig, backend, 4)
  serve(players, "c1", Volley(4))
  let _ = listing.settle(players.system)
  assert taken(players.ping) == [4, 2, 0]
  assert taken(players.pong) == [3, 1]
  assert listing.parked(players.system) == []
}

fn a_chain_past_the_deepest_parks_with_its_depth_and_runs_on_when_retried_under_a_greater_one(
  rig: Rig,
) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let players = start(rig, backend, 4)
  serve(players, "c1", Volley(5))
  let _ = listing.settle(players.system)
  // The fifth return would run at depth 5: it parks at once, unrun.
  assert taken(players.ping) == [5, 3, 1]
  assert taken(players.pong) == [4, 2]
  let fifth =
    Deliver(
      contract.name("pong"),
      LineId(contract.name("ping"), contract.partition("court"), 3),
    )
  assert parked_why(players.system) == [#(fifth, work.TooDeep(5))]
  // A person retries it under a system that declares a greater depth: it
  // runs, and the chain ends where the rally does.
  let deeper = start(rig, backend, 5)
  assert system.retry(deeper.system, fifth) == Ok(Nil)
  let _ = listing.settle(deeper.system)
  assert taken(deeper.pong) == [4, 2, 0]
  assert listing.parked(deeper.system) == []
}

fn a_retry_under_the_same_deepest_parks_again(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let players = start(rig, backend, 2)
  serve(players, "c1", Volley(5))
  let _ = listing.settle(players.system)
  let assert [#(parked, work.TooDeep(3))] = parked_why(players.system)
  assert system.retry(players.system, parked) == Ok(Nil)
  let _ = listing.settle(players.system)
  assert parked_why(players.system) == [#(parked, work.TooDeep(3))]
  assert taken(players.pong) == [4]
}

fn a_timer_due_at_once_continues_its_chain_and_parks_past_the_deepest(
  rig: Rig,
) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let players = start(rig, backend, 3)
  serve(players, "c1", Spin)
  let _ = listing.settle(players.system)
  // Each firing arms the next, due at once: the firings run at depths 1
  // to 3, and the one armed at depth 4 parks unfired.
  assert taken(players.ping) == [0, 1, 2, 3]
  assert parked_why(players.system)
    == [
      #(
        Fire(work.TimerId(
          contract.name("ping"),
          contract.partition("court"),
          codecs.term().encode(4),
          1,
        )),
        work.TooDeep(4),
      ),
    ]
}

fn a_state_machine_that_hears_itself_runs_until_the_deepest_and_its_reminders_begin_new_chains(
  rig: Rig,
) {
  let clock = memory.clock(at: t0())
  // The tabs hear their own additions: each heard addition is announced
  // again, a runaway loop that only depth stops.
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(
      tabs.hearing("tabs", rig.storage(rig, fn(_) { tabs.initial() }), [
        "tabs",
      ]),
    )
  let #(plan, _) =
    system.add(plan, ledger.definition(rig.storage(rig, fn(_) { [] })))
  let options = Options(..system.defaults(), deepest: 3)
  let assert Ok(started) =
    system.start_with(plan, on: rig.backend(rig, clock), options:)
  let assert Ok(tabs_state_machine) = system.get(started, tabs_handle)
  let send = fn(id, command) {
    assert system.send(
        tabs_state_machine,
        contract.id(id),
        origin.a_test(),
        command,
      )
      == shire.Applied(Nil)
  }
  send("c1", tabs.Open("t1"))
  send("c2", tabs.Add("t1", 5))
  let _ = listing.settle(started)
  // Heard at depths 1, 2 and 3; the addition made at depth 3 is announced
  // and told at depth 4, and parks for both of its readers.
  let assert Ok(tab) = reads.state(tabs_state_machine, contract.partition("t1"))
  assert tab.total == 20
  let parked = parked_why(started)
  assert list.map(parked, fn(one) { one.1 })
    == [work.TooDeep(4), work.TooDeep(4)]
  // Each addition armed its reminder an hour on: waiting for the clock
  // begins a new chain, so every reminder fires.
  memory.advance(clock, by: duration.hours(2))
  let _ = listing.settle(started)
  assert parked_why(started) == parked
  assert reads.armed(tabs_state_machine, contract.partition("t1")) == Ok([])
}

// A courier makes outside calls in sequence, each after asking an oracle.

/// What a courier is sent: make `n` rounds, each an ask of the oracle and
/// then a call of the stamp, counting down; or ask the oracle for ever.
type Errand {
  Rounds(n: Int)
  Endless
}

/// What a courier hears: the oracle's answer, or the stamp's result.
type Heard {
  Told(n: Int)
  Stamped(n: Int)
}

/// The oracle answers the number it is asked.
fn oracle_inbox() -> Inbox(Int, Int, Nil) {
  contract.inbox(
    of: contract.name("oracle"),
    commands: codecs.term(),
    key: fn(_) { contract.partition("o") },
  )
  |> contract.answering(codecs.term())
}

fn oracle(
  rig: Rig,
) -> shire.Defined(List(Int), Int, Int, shire.NoTimer, Int, Nil) {
  shire.state_machine(
    named: contract.name("oracle"),
    storage: rig.storage(rig, fn(_) { [] }),
    evolve: fn(asked, n) { list.append(asked, [n]) },
  )
  |> shire.accepts_answering(
    oracle_inbox(),
    decide: fn(_, _, n) { Accept([n], []) },
    answer: fn(n, _, _) { n },
  )
}

fn stamp() -> contract.Outside(Int, Int, Nil) {
  contract.outside(
    called: "stamp",
    input: codecs.term(),
    output: codecs.term(),
    patience: duration.minutes(5),
  )
}

fn courier_inbox() -> Inbox(Errand, Nil, Nil) {
  contract.inbox(
    of: contract.name("courier"),
    commands: codecs.term(),
    key: fn(_) { contract.partition("k") },
  )
}

/// A courier keeps the rounds stamped, and the negative numbers the oracle
/// told it while it asks for ever.
fn courier(
  rig: Rig,
) -> shire.Defined(List(Int), Int, Errand, shire.NoTimer, Nil, Nil) {
  shire.state_machine(
    named: contract.name("courier"),
    storage: rig.storage(rig, fn(_) { [] }),
    evolve: fn(kept, n) { list.append(kept, [n]) },
  )
  |> shire.accepts(courier_inbox(), decide: fn(_, _, errand) {
    case errand {
      Rounds(n) -> Accept([], [shire.ask(oracle_inbox(), n)])
      Endless -> Accept([], [shire.ask(oracle_inbox(), -1)])
    }
  })
  |> shire.hears(
    [
      shire.on_answer(oracle_inbox(), fn(asked, came) {
        case came {
          contract.Answered(n) -> Told(n)
          _ -> Told(asked)
        }
      }),
      shire.on_result(stamp(), fn(n, _) { Stamped(n) }),
    ],
    react: fn(_, _, heard) {
      case heard {
        Told(n) if n < 0 -> Reaction([n], [shire.ask(oracle_inbox(), n - 1)])
        Told(n) -> Reaction([], [shire.call(stamp(), n)])
        Stamped(n) if n > 1 -> Reaction([n], [shire.ask(oracle_inbox(), n - 1)])
        Stamped(n) -> Reaction([n], [])
      }
    },
  )
}

type Couriers {
  Couriers(
    system: System(Origin),
    courier: StateMachine(List(Int), Errand, shire.NoTimer, Nil, Nil, Origin),
  )
}

fn couriers(
  rig: Rig,
  backend,
  deepest: Int,
  perform: fn(contract.Id, Int) -> system.Performed(Int, Nil),
) -> Couriers {
  let #(plan, courier) =
    system.plan(origins: origin.codec())
    |> system.add(courier(rig))
  let #(plan, _) = system.add(plan, oracle(rig))
  let plan = system.performs(plan, stamp(), with: perform)
  let options = Options(..system.defaults(), deepest:)
  let assert Ok(started) = system.start_with(plan, on: backend, options:)
  let assert Ok(courier) = system.get(started, courier)
  Couriers(system: started, courier:)
}

fn dispatch(couriers: Couriers, errand: Errand) -> Nil {
  assert system.send(
      couriers.courier,
      contract.id("e1"),
      origin.a_test(),
      errand,
    )
    == shire.Applied(Nil)
  Nil
}

fn kept(couriers: Couriers) -> List(Int) {
  let assert Ok(kept) = reads.state(couriers.courier, contract.partition("k"))
  kept
}

/// Ten rounds, newest last.
fn ten_rounds() -> List(Int) {
  [10, 9, 8, 7, 6, 5, 4, 3, 2, 1]
}

fn a_call_s_result_begins_a_new_chain_so_sequential_calls_run_past_the_deepest(
  rig: Rig,
) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  // Each round is four turns: ask, answer, call, result. Ten rounds run
  // forty turns down from the errand, under a deepest of six.
  let couriers = couriers(rig, backend, 6, fn(_, n) { system.Finished(Ok(n)) })
  dispatch(couriers, Rounds(10))
  let _ = listing.settle(couriers.system)
  assert kept(couriers) == ten_rounds()
  assert listing.parked(couriers.system) == []
}

fn a_call_completed_later_begins_a_new_chain(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let taken = process.new_subject()
  let couriers =
    couriers(rig, backend, 6, fn(id, n) {
      process.send(taken, #(id, n))
      system.Taken
    })
  dispatch(couriers, Rounds(10))
  assert complete_each(couriers, taken) == 10
  assert kept(couriers) == ten_rounds()
  assert listing.parked(couriers.system) == []
}

/// Settle, then complete the call taken, until none is: how many were.
fn complete_each(
  couriers: Couriers,
  taken: process.Subject(#(contract.Id, Int)),
) -> Int {
  let _ = listing.settle(couriers.system)
  case process.receive(taken, 0) {
    Error(Nil) -> 0
    Ok(#(id, n)) -> {
      assert system.complete(couriers.system, stamp(), call: id, came: Ok(n))
        == system.Completed
      1 + complete_each(couriers, taken)
    }
  }
}

fn a_call_whose_patience_lapses_begins_a_new_chain_with_its_uncertain_result(
  rig: Rig,
) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let taken = process.new_subject()
  let couriers =
    couriers(rig, backend, 6, fn(id, n) {
      process.send(taken, #(id, n))
      system.Taken
    })
  dispatch(couriers, Rounds(10))
  assert lapse_each(couriers, clock, taken) == 10
  assert kept(couriers) == ten_rounds()
  assert listing.parked(couriers.system) == []
}

/// Settle, then let the patience of the call taken lapse, until none is:
/// how many lapsed.
fn lapse_each(
  couriers: Couriers,
  clock: memory.Clock,
  taken: process.Subject(#(contract.Id, Int)),
) -> Int {
  let _ = listing.settle(couriers.system)
  case process.receive(taken, 0) {
    Error(Nil) -> 0
    Ok(_) -> {
      memory.advance(clock, by: duration.minutes(6))
      1 + lapse_each(couriers, clock, taken)
    }
  }
}

fn two_state_machines_that_ask_each_other_for_ever_park_past_the_deepest(
  rig: Rig,
) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let couriers = couriers(rig, backend, 6, fn(_, n) { system.Finished(Ok(n)) })
  dispatch(couriers, Endless)
  let _ = listing.settle(couriers.system)
  // An answer is one deeper than its ask: the answers are heard at depths
  // 2, 4 and 6, and the ask made at depth 6 parks at depth 7.
  assert kept(couriers) == [-1, -2, -3]
  assert parked_why(couriers.system)
    == [
      #(
        Deliver(
          contract.name("oracle"),
          LineId(contract.name("courier"), contract.partition("k"), 4),
        ),
        work.TooDeep(7),
      ),
    ]
}
