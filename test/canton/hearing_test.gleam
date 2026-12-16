//// Hearing facts: a fact in its envelope makes a list of signals, each
//// applied once in its own partition, whatever crashes and deliveries
//// happen between them; an edge starts where it declares, from the
//// topic's first fact or from its first start; and a topic is read by
//// position, page by page, as the relay reads it.

import canton.{Reaction}
import canton/backend.{type Backend}
import canton/contract.{type Envelope}
import canton/memory
import canton/simulation.{LoseReply}
import canton/storage.{type Storage}
import canton/system.{
  type Context, type System, FactUndecodable, OwnerNotInSystem, Page, Retrying,
  Settled, Stale,
}
import canton/work.{Deliver, LineId}
import gleam/int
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

type Count

@external(erlang, "canton_test_ffi", "count_new")
fn count_new() -> Count

@external(erlang, "canton_test_ffi", "count_up")
fn count_up(count: Count) -> Int

/// What a split listener keeps per partition: every amount it heard there,
/// in order, each with the tab it came from and the time of its turn.
type Heard =
  List(#(String, Int, Timestamp))

/// A listener of the tabs that hears each amount twice: in the tab's own
/// partition and in the partition "all". Its turn in "all" crashes on the
/// tries `crashing` says.
fn split(
  storage: Storage(Heard, canton.NoCommand, #(String, Int, Timestamp)),
  from: canton.Start,
  crashing: fn() -> Bool,
) -> canton.Definition(
  Heard,
  canton.NoCommand,
  #(Bool, String, Int, Timestamp),
  Nil,
  Nil,
) {
  canton.listener(
    named: contract.name("split"),
    react: fn(_, _, signal: #(Bool, String, Int, Timestamp)) {
      let #(in_all, tab, amount, at) = signal
      case in_all && crashing() {
        True -> panic as "the turn in all crashed"
        False -> Reaction([#(tab, amount, at)], [])
      }
    },
    evolve: fn(heard, one) { list.append(heard, [one]) },
    storage:,
    signals: rig.term(),
    hears: [
      canton.on_fact(tabs.added("tabs"), from:, as_signals: fn(envelope) {
        let #(tab, amount) = envelope.fact
        [
          #(contract.partition(tab), #(False, tab, amount, envelope.at)),
          #(contract.partition("all"), #(True, tab, amount, envelope.at)),
        ]
      }),
    ],
  )
}

type World {
  World(
    system: System(Origin),
    tabs: Context(
      tabs.Tab,
      tabs.Command,
      tabs.Signal,
      Nil,
      tabs.Refusal,
      Origin,
    ),
    split: Context(
      Heard,
      canton.NoCommand,
      #(Bool, String, Int, Timestamp),
      Nil,
      Nil,
      Origin,
    ),
  )
}

fn world(
  rig: Rig,
  backend: Backend,
  from: canton.Start,
  crashing: fn() -> Bool,
) -> World {
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", rig.storage(rig, tabs.initial())))
  let #(plan, _) = system.add(plan, ledger.definition(rig.storage(rig, [])))
  let #(plan, split_handle) =
    system.add(plan, split(rig.storage(rig, []), from, crashing))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let assert Ok(split) = system.get(started, split_handle)
  World(system: started, tabs:, split:)
}

fn send(world: World, id: String, command: tabs.Command) -> Nil {
  assert system.send(world.tabs, contract.id(id), origin.a_test(), command)
    == canton.Applied(Nil)
}

fn heard(world: World, partition: String) -> List(#(String, Int)) {
  let assert Ok(heard) = reads.state(world.split, contract.partition(partition))
  list.map(heard, fn(one) { #(one.0, one.1) })
}

fn added(seq: Int) -> work.Work {
  Deliver(
    contract.name("split"),
    LineId(contract.name("tabs"), contract.partition("t1"), seq),
  )
}

pub fn a_fact_heard_as_several_signals_applies_each_once_across_a_crash_test() {
  use rig <- rig.each()
  let tries = count_new()
  let clock = memory.clock(at: t0())
  // The turn in "all" crashes on its first try only.
  let world =
    world(rig, rig.backend(rig, clock), canton.FromBeginning, fn() {
      count_up(tries) == 1
    })
  send(world, "o", tabs.Open("t1"))
  send(world, "a", tabs.Add("t1", 5))
  // The turn in "t1" commits, the turn in "all" crashes: the line stays
  // where it was, to be delivered again.
  let assert Retrying(_, _) = listing.perform(world.system, added(2))
  assert heard(world, "t1") == [#("t1", 5)]
  assert heard(world, "all") == []
  // Delivered again, once its pause is over: the turn in "t1" is found
  // recorded and runs nothing; the turn in "all" runs, and its commit
  // passes the line.
  memory.advance(clock, by: duration.hours(1))
  assert listing.perform(world.system, added(2)) == Settled
  assert heard(world, "t1") == [#("t1", 5)]
  assert heard(world, "all") == [#("t1", 5)]
  // Delivered once more, by any copy: nothing runs.
  assert system.perform(world.system, added(2)) == Stale
  let _ = listing.settle(world.system)
  assert heard(world, "t1") == [#("t1", 5)]
  assert heard(world, "all") == [#("t1", 5)]
  // Each signal is recorded under its own id: the line, the listener and
  // its partition.
  assert system.reconcile(world.system, duration.hours(1), [])
    |> result_violations
    == []
}

fn result_violations(
  report: Result(system.Report, system.StoreError),
) -> List(system.Violation) {
  let assert Ok(report) = report
  report.violations
}

pub fn a_fact_whose_first_signal_committed_with_its_reply_lost_is_delivered_again_test() {
  let clock = memory.clock(at: t0())
  let #(backend, faulty) = simulation.faulty(memory.backend(clock))
  let world = world(rig.Memory, backend, canton.FromBeginning, fn() { False })
  send(world, "o", tabs.Open("t1"))
  send(world, "a", tabs.Add("t1", 5))
  // The first turn commits and its reply is lost: whether it committed is
  // not known, and the line is delivered again.
  simulation.inject(faulty, [LoseReply])
  let assert Retrying(_, _) = listing.perform(world.system, added(2))
  assert simulation.injected(faulty) == [LoseReply]
  memory.advance(clock, by: duration.hours(1))
  assert listing.perform(world.system, added(2)) == Settled
  assert heard(world, "t1") == [#("t1", 5)]
  assert heard(world, "all") == [#("t1", 5)]
}

pub fn a_hearing_that_names_one_partition_twice_is_a_defect_that_writes_nothing_test() {
  use rig <- rig.each()
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", rig.storage(rig, tabs.initial())))
  let #(plan, _) = system.add(plan, ledger.definition(rig.storage(rig, [])))
  let #(plan, twice_handle) =
    system.add(
      plan,
      canton.listener(
        named: contract.name("twice"),
        react: fn(_, _, amount: Int) { Reaction([amount], []) },
        evolve: fn(sum, amount) { sum + amount },
        storage: rig.storage(rig, 0),
        signals: rig.term(),
        hears: [
          canton.on_fact(
            tabs.added("tabs"),
            from: canton.FromBeginning,
            as_signals: fn(envelope) {
              let partition = contract.partition(envelope.fact.0)
              [#(partition, 1), #(partition, 2)]
            },
          ),
        ],
      ),
    )
  let assert Ok(started) =
    system.start(plan, on: rig.backend(rig, memory.clock(at: t0())))
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let assert Ok(twice) = system.get(started, twice_handle)
  let assert canton.Applied(Nil) =
    system.send(tabs, contract.id("o"), origin.a_test(), tabs.Open("t1"))
  let assert canton.Applied(Nil) =
    system.send(tabs, contract.id("a"), origin.a_test(), tabs.Add("t1", 5))
  let work =
    Deliver(
      contract.name("twice"),
      LineId(contract.name("tabs"), contract.partition("t1"), 2),
    )
  let assert Retrying(work.NotWritten(canton.Crashed(reason)), _) =
    listing.perform(started, work)
  assert reason == "the hearing made two signals for the partition t1"
  assert reads.state(twice, contract.partition("t1")) == Ok(0)
}

pub fn an_edge_from_now_skips_history_and_one_from_the_beginning_replays_it_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  // History, written before either listener was started.
  let before =
    world(rig, backend, canton.FromBeginning, fn() { False })
    |> fn(world) {
      send(world, "o", tabs.Open("t1"))
      send(world, "a", tabs.Add("t1", 5))
      world
    }
  let now = edge_world(rig, backend, "now", canton.FromNow)
  let beginning = edge_world(rig, backend, "beginning", canton.FromBeginning)
  let _ = listing.settle(now.0)
  let _ = listing.settle(beginning.0)
  assert reads.state(now.1, contract.partition("t1")) == Ok([])
  assert reads.state(beginning.1, contract.partition("t1")) == Ok([5])
  // A fact after the start: both hear it.
  send(before, "b", tabs.Add("t1", 7))
  let _ = listing.settle(now.0)
  let _ = listing.settle(beginning.0)
  assert reads.state(now.1, contract.partition("t1")) == Ok([7])
  assert reads.state(beginning.1, contract.partition("t1")) == Ok([5, 7])
  // A fact while the listener is stopped, then a start again: the edge
  // from now keeps where it first started, so it hears what it missed.
  send(before, "c", tabs.Add("t1", 9))
  let again = edge_world(rig, backend, "now", canton.FromNow)
  let _ = listing.settle(again.0)
  assert reads.state(again.1, contract.partition("t1")) == Ok([7, 9])
}

/// A system of the tabs and one listener of them named `name`, keeping
/// every amount it heard, starting where `from` says.
fn edge_world(
  rig: Rig,
  backend: Backend,
  name: String,
  from: canton.Start,
) -> #(
  System(Origin),
  Context(List(Int), canton.NoCommand, Int, Nil, Nil, Origin),
) {
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", rig.storage(rig, tabs.initial())))
  let #(plan, _) = system.add(plan, ledger.definition(rig.storage(rig, [])))
  let #(plan, handle) =
    system.add(
      plan,
      canton.listener(
        named: contract.name(name),
        react: fn(_, _, amount: Int) { Reaction([amount], []) },
        evolve: fn(kept, amount) { list.append(kept, [amount]) },
        storage: rig.storage(rig, []),
        signals: rig.term(),
        hears: [
          canton.on_fact(tabs.added("tabs"), from:, as_signals: fn(envelope) {
            [#(contract.partition(envelope.fact.0), envelope.fact.1)]
          }),
        ],
      ),
    )
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(ctx) = system.get(started, handle)
  #(started, ctx)
}

pub fn a_topic_is_read_by_position_page_by_page_in_envelopes_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: t0())
  let world =
    world(rig, rig.backend(rig, clock), canton.FromBeginning, fn() { False })
  send(world, "o1", tabs.Open("t1"))
  send(world, "o2", tabs.Open("t2"))
  // Five facts, in two partitions, each at its own time; lines of other
  // kinds between them.
  list.each(
    [#("t1", 1), #("t2", 2), #("t1", 3), #("t2", 4), #("t1", 5)],
    fn(one) {
      memory.advance(clock, by: duration.minutes(1))
      send(world, "a" <> int.to_string(one.1), tabs.Add(one.0, one.1))
    },
  )
  // Read two at a time, from the beginning, each page resuming where the
  // one before ended.
  let pages = read_all(world.system, contract.beginning(), [])
  assert list.map(pages, fn(page) { list.length(page) }) == [2, 2, 1, 0]
  let read = list.flatten(pages)
  assert list.map(read, fn(one) { one.fact })
    == [#("t1", 1), #("t2", 2), #("t1", 3), #("t2", 4), #("t1", 5)]
  // Each in its envelope: the partition that announced it, the time of
  // that turn, and a position that orders them as committed.
  assert list.map(read, fn(one) { contract.partition_text(one.from) })
    == ["t1", "t2", "t1", "t2", "t1"]
  assert list.map(read, fn(one) { one.at })
    == list.map([1, 2, 3, 4, 5], fn(n) {
      timestamp.add(t0(), duration.minutes(n))
    })
  // What a listener heard carries the same time.
  let _ = listing.settle(world.system)
  let assert Ok(all) = reads.state(world.split, contract.partition("all"))
  assert list.map(all, fn(one) { one.2 })
    == list.map(read, fn(one: Envelope(#(String, Int))) { one.at })
  // A position kept as text resumes the read where it was.
  let assert [_, second, ..] = read
  let assert Ok(kept) =
    contract.position_from_text(contract.position_text(second.position))
  let assert Ok(Page(facts: rest, ..)) =
    system.facts(world.system, tabs.added("tabs"), after: kept, at_most: 10)
  assert list.map(rest, fn(one) { one.fact.1 }) == [3, 4, 5]
}

/// Every page of two of the tabs' facts after `after`, the last empty.
fn read_all(
  system: System(Origin),
  after: contract.Position,
  pages: List(List(Envelope(#(String, Int)))),
) -> List(List(Envelope(#(String, Int)))) {
  let assert Ok(Page(facts:, next:)) =
    system.facts(system, tabs.added("tabs"), after:, at_most: 2)
  let pages = [facts, ..pages]
  case facts {
    [] -> list.reverse(pages)
    _ -> read_all(system, next, pages)
  }
}

pub fn a_read_of_a_topic_names_an_owner_not_there_and_a_fact_that_does_not_decode_test() {
  use rig <- rig.each()
  let world =
    world(
      rig,
      rig.backend(rig, memory.clock(at: t0())),
      canton.FromBeginning,
      fn() { False },
    )
  assert system.facts(
      world.system,
      tabs.added("elsewhere"),
      after: contract.beginning(),
      at_most: 10,
    )
    == Error(OwnerNotInSystem(contract.name("elsewhere")))
  send(world, "o", tabs.Open("t1"))
  send(world, "a", tabs.Add("t1", 5))
  let unreadable =
    contract.topic(
      of: contract.name("tabs"),
      kind: "added",
      codec: contract.Codec(encode: fn(_) { "" }, decode: fn(_) {
        Error(contract.DecodeError("not read"))
      }),
    )
  let assert Error(FactUndecodable(position, "not read")) =
    system.facts(
      world.system,
      unreadable,
      after: contract.beginning(),
      at_most: 10,
    )
  let assert Ok(Page(facts: [first], ..)) =
    system.facts(
      world.system,
      tabs.added("tabs"),
      after: contract.beginning(),
      at_most: 10,
    )
  assert first.position == position
}

pub fn a_position_reads_back_from_its_text_and_no_other_text_test() {
  let position = contract.beginning()
  assert contract.position_from_text(contract.position_text(position))
    == Ok(position)
  assert contract.position_from_text("") == Error(Nil)
  assert contract.position_from_text("1:x:a") == Error(Nil)
  assert contract.position_from_text("-1:0:a") == Error(Nil)
}
