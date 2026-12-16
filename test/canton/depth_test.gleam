//// The depth of a chain: a message made in a turn is one deeper than the
//// turn's input, a direct command is at depth zero, and a message past
//// the system's deepest parks at once for a person, with its depth as its
//// reason. A timer that waits for the clock begins a new chain; one due at
//// once continues its chain.

import canton.{Accept, Decider, Reaction}
import canton/contract.{type Inbox}
import canton/memory
import canton/system.{type Context, type System, Options}
import canton/work.{Deliver, Fire, LineId}
import gleam/list
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import support/ledger
import support/listing
import support/origin.{type Origin}
import support/reads
import support/rig.{type Rig}
import support/tabs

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
  contract.inbox(of: contract.name(name), commands: rig.term(), key: fn(_) {
    contract.partition("court")
  })
}

/// A player that keeps every stroke it took and returns each volley to
/// `other` while strokes are left.
fn player(
  rig: Rig,
  name: String,
  other: String,
) -> canton.Definition(List(Int), Stroke, Int, Nil, Nil) {
  canton.context(
    decider: Decider(
      decide: fn(_, at, stroke) {
        case stroke {
          Volley(0) -> Accept([0], [])
          Volley(n) -> Accept([n], [canton.tell(court(other), Volley(n - 1))])
          Spin -> Accept([0], [canton.arm(at:, signal: 1)])
        }
      },
      react: fn(_, at, spun) {
        Reaction([spun], [canton.arm(at:, signal: spun + 1)])
      },
      evolve: fn(taken, stroke) { list.append(taken, [stroke]) },
    ),
    storage: rig.storage(rig, []),
    accepts: court(name),
    signals: rig.term(),
    answer: canton.no_answer,
    hears: [],
  )
}

type Players {
  Players(
    system: System(Origin),
    ping: Context(List(Int), Stroke, Int, Nil, Nil, Origin),
    pong: Context(List(Int), Stroke, Int, Nil, Nil, Origin),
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
    == canton.Applied(Nil)
}

fn taken(context: Context(List(Int), Stroke, Int, Nil, Nil, Origin)) {
  let assert Ok(taken) = reads.state(context, contract.partition("court"))
  taken
}

fn parked_why(system: System(Origin)) -> List(#(work.Work, work.Why(String))) {
  listing.parked(system)
  |> list.map(fn(one: system.ParkedWork(String)) { #(one.work, one.why) })
}

pub fn two_contexts_converse_to_the_deepest_and_no_further_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  // A serve of four is returned at depths 1 to 4: every stroke is taken.
  let players = start(rig, backend, 4)
  serve(players, "c1", Volley(4))
  let _ = listing.settle(players.system)
  assert taken(players.ping) == [4, 2, 0]
  assert taken(players.pong) == [3, 1]
  assert listing.parked(players.system) == []
}

pub fn a_chain_past_the_deepest_parks_with_its_depth_and_runs_on_when_retried_under_a_greater_one_test() {
  use rig <- rig.each()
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

pub fn a_retry_under_the_same_deepest_parks_again_test() {
  use rig <- rig.each()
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

pub fn a_timer_due_at_once_continues_its_chain_and_parks_past_the_deepest_test() {
  use rig <- rig.each()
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
          rig.term().encode(4),
          1,
        )),
        work.TooDeep(4),
      ),
    ]
}

pub fn a_context_that_hears_itself_runs_until_the_deepest_and_its_reminders_begin_new_chains_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: t0())
  // The tabs hear their own additions: each heard addition is announced
  // again, a runaway loop that only depth stops.
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(
      tabs.hearing("tabs", rig.storage(rig, tabs.initial()), [
        "tabs",
      ]),
    )
  let #(plan, _) = system.add(plan, ledger.definition(rig.storage(rig, [])))
  let options = Options(..system.defaults(), deepest: 3)
  let assert Ok(started) =
    system.start_with(plan, on: rig.backend(rig, clock), options:)
  let assert Ok(tabs_context) = system.get(started, tabs_handle)
  let send = fn(id, command) {
    assert system.send(tabs_context, contract.id(id), origin.a_test(), command)
      == canton.Applied(Nil)
  }
  send("c1", tabs.Open("t1"))
  send("c2", tabs.Add("t1", 5))
  let _ = listing.settle(started)
  // Heard at depths 1, 2 and 3; the addition made at depth 3 is announced
  // and told at depth 4, and parks for both of its readers.
  let assert Ok(tab) = reads.state(tabs_context, contract.partition("t1"))
  assert tab.total == 20
  let parked = parked_why(started)
  assert list.map(parked, fn(one) { one.1 })
    == [work.TooDeep(4), work.TooDeep(4)]
  // Each addition armed its reminder an hour on: waiting for the clock
  // begins a new chain, so every reminder fires.
  memory.advance(clock, by: duration.hours(2))
  let _ = listing.settle(started)
  assert parked_why(started) == parked
  assert reads.armed(tabs_context, contract.partition("t1")) == Ok([])
}
