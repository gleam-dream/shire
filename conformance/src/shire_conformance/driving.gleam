//// Driving a system: bounded takes from `pending`, fair across readers;
//// and copies on one backend dividing the work by claims, and taking over
//// the work of a copy that stopped.

import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import gleam/time/duration
import gleam/time/timestamp
import shire.{Applied}
import shire/backend
import shire/contract
import shire/memory
import shire/system.{type System, Settled, Stale}
import shire/work.{type Work, Deliver, Fire, LineId}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/counter
import shire_conformance/support/driving.{
  add, add_amount, pending, plan, started, t0,
}
import shire_conformance/support/ledger
import shire_conformance/support/listing
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/tabs

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(pending_takes_at_most_what_it_is_asked),
    scenario.of(a_far_behind_reader_does_not_starve_the_others),
    scenario.of(two_copies_divide_the_work),
    scenario.of(the_work_of_a_copy_that_stopped_is_taken_over),
    scenario.of(a_line_that_is_not_its_readers_next_does_not_run),
    scenario.of(watch_says_who_is_behind_and_what_is_tried_again),
    scenario.of(watch_says_nothing_waited_less_than_no_time),
    scenario.of(a_line_nothing_holds_back_is_watched_as_lag_not_held_back),
    scenario.of(
      a_copy_that_lists_and_never_performs_loses_its_claims_within_a_lease,
    ),
    scenario.of(a_copy_whose_every_turn_fails_loses_its_claims_within_a_lease),
    scenario.of(a_copy_wakes_when_its_lapsed_claims_come_back_to_it),
    scenario.of(a_store_call_that_crashes_is_a_store_failure),
  ]
}

fn reader(work: Work) -> String {
  case work {
    Deliver(reader, _) -> contract.name_text(reader)
    work.Call(call) -> contract.name_text(call.of)
    Fire(timer) -> contract.name_text(timer.of)
  }
}

fn pending_takes_at_most_what_it_is_asked(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(_, one, tabs) = started(rig, backend)
  list.each(["t1", "t2", "t3", "t4", "t5", "t6"], add(tabs, _))
  // Six lines for the ledger and six facts for a.
  let first = pending(one, 4)
  assert list.length(first) == 4
  list.each(first, fn(work) {
    assert system.perform(one, work) == Settled
  })
  let assert Ok(performed) = system.settle(one)
  assert performed == 8
  assert pending(one, 100) == []
}

fn a_far_behind_reader_does_not_starve_the_others(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(_, one, tabs) = started(rig, backend)
  list.each(int.range(from: 1, to: 31, with: [], run: list.prepend), fn(i) {
    add(tabs, "t" <> int.to_string(i))
  })
  let assert Applied(Nil) =
    system.send(
      tabs,
      contract.id("copy"),
      origin.a_test(),
      tabs.Copy("t1", "book", "entry"),
    )
  // a and the ledger are thirty lines behind; the book one line. A take
  // of four offers each of them some.
  let taken = pending(one, 4)
  assert list.length(taken) == 4
  assert list.map(taken, reader) |> set.from_list
    == set.from_list(["a", "ledger", "book"])
}

fn two_copies_divide_the_work(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(plan, one, tabs) = started(rig, backend)
  let assert Ok(two) = system.start(plan, on: backend)
  list.each(["t1", "t2", "t3", "t4"], add(tabs, _))
  let mine = pending(one, 3)
  let theirs = pending(two, 100)
  assert list.length(mine) == 3
  assert list.length(theirs) == 5
  // What one copy took, the other is not offered.
  assert set.intersection(set.from_list(mine), set.from_list(theirs))
    == set.new()
  // A copy is offered again what it took and did not perform.
  assert pending(one, 3) == mine
  list.each(theirs, fn(work) {
    assert system.perform(two, work) == Settled
  })
  list.each(mine, fn(work) {
    assert system.perform(one, work) == Settled
  })
  assert pending(one, 100) == []
  assert pending(two, 100) == []
}

fn the_work_of_a_copy_that_stopped_is_taken_over(rig: Rig) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, one, tabs) = started(rig, backend)
  let options = system.Options(..system.defaults(), claim: duration.seconds(30))
  let assert Ok(two) = system.start_with(plan, on: backend, options:)
  add(tabs, "t1")
  // One takes the work and stops before it performs any.
  let taken = pending(one, 100)
  assert list.length(taken) == 2
  assert pending(two, 100) == []
  // Its claim lapses by the backend's clock: the other copy takes it.
  memory.advance(clock, by: duration.seconds(31))
  assert set.from_list(pending(two, 100)) == set.from_list(taken)
  list.each(taken, fn(work) {
    assert system.perform(two, work) == Settled
  })
  // What the stopped copy performs late is stale.
  list.each(taken, fn(work) {
    assert system.perform(one, work) == Stale
  })
}

fn a_line_that_is_not_its_readers_next_does_not_run(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(_, one, tabs) = started(rig, backend)
  add(tabs, "t1")
  let assert Applied(Nil) =
    system.send(tabs, contract.id("again"), origin.a_test(), tabs.Add("t1", 2))
  // Lines of t1: a tell and a fact per addition. a's next is line 2; line 4
  // waits behind it.
  let later =
    Deliver(
      contract.name("a"),
      LineId(contract.name("tabs"), contract.partition("t1"), 4),
    )
  assert system.perform(one, later) == Stale
  let firsts = pending(one, 100) |> list.filter(fn(w) { reader(w) == "a" })
  assert firsts
    == [
      Deliver(
        contract.name("a"),
        LineId(contract.name("tabs"), contract.partition("t1"), 2),
      ),
    ]
}

// What to watch.

fn watch_says_who_is_behind_and_what_is_tried_again(rig: Rig) {
  let clock = memory.clock(at: t0())
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> ledger.joins(rig.storage(rig, fn(_) { [] }))
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  // The counter crashes on 13, on every try.
  let #(plan, _) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        rig.storage(rig, fn(_) { counter.initial() }),
      ),
    )
  let assert Ok(one) = system.start(plan, on: rig.backend(rig, clock))
  let assert Ok(tabs) = system.get(one, tabs)
  let lag_of = fn(watch: system.Watch, reader: String) {
    list.filter(watch.lag, fn(lag) {
      lag.reader == contract.name(reader) && lag.source == contract.name("tabs")
    })
  }
  let assert Ok(quiet) = system.watch(one)
  assert system.Watch(..quiet, sizes: [])
    == system.Watch(lag: [], retrying: 0, parked: 0, sizes: [], held_back: None)
  add_amount(tabs, "t1", 13)
  add_amount(tabs, "t2", 13)
  // Before any take: nothing noted, but lines past the counter's mark.
  let assert Ok(watch) = system.watch(one)
  let assert [system.Lag(lines: 0, oldest: Some(_), ..)] =
    lag_of(watch, "counter")
  // Noted: each tab's two lines, of which the counter reads the second.
  let _ = pending(one, 100)
  let assert Ok(watch) = system.watch(one)
  let assert [system.Lag(lines: 4, oldest: Some(_), ..)] =
    lag_of(watch, "counter")
  // Performed: the counter tries both again later.
  let _ = listing.settle(one)
  let assert Ok(watch) = system.watch(one)
  assert watch.retrying == 2
  assert watch.parked == 0
  let assert [system.Lag(lines: 4, ..)] = lag_of(watch, "counter")
}

fn watch_says_nothing_waited_less_than_no_time(rig: Rig) {
  let clock = memory.clock(at: t0())
  let #(_, one, tabs) = started(rig, rig.backend(rig, clock))
  add(tabs, "t1")
  // The clock the backend is given steps back past the lines' turns.
  memory.set(clock, to: timestamp.add(t0(), duration.minutes(-5)))
  let oldest = fn() {
    let assert Ok(watch) = system.watch(one)
    list.map(watch.lag, fn(lag) { lag.oldest })
  }
  // Before any take, and noted on the places.
  assert oldest() != []
  assert list.all(oldest(), fn(one) { one == Some(duration.seconds(0)) })
  let _ = pending(one, 100)
  assert oldest() != []
  assert list.all(oldest(), fn(one) { one == Some(duration.seconds(0)) })
}

/// A line committed while nothing holds it back waits for its readers
/// as lag, before any take and after, and never as held back; once
/// delivered, it is neither.
fn a_line_nothing_holds_back_is_watched_as_lag_not_held_back(rig: Rig) {
  let #(_, one, tabs) = started(rig, rig.backend(rig, memory.clock(at: t0())))
  add(tabs, "t1")
  let assert Ok(watch) = system.watch(one)
  assert watch.held_back == None
  assert watch.lag != []
  let _ = pending(one, 100)
  let assert Ok(watch) = system.watch(one)
  assert watch.held_back == None
  assert watch.lag != []
  let assert Ok(_) = system.settle(one)
  let assert Ok(watch) = system.watch(one)
  assert watch.held_back == None
  assert watch.lag == []
}

// Work a copy cannot finish.

/// Steps of five seconds, up to `steps`: at each, `stuck` acts first, then
/// `healthy` lists what it is offered. Whether `healthy` was offered every
/// piece of `work` by then.
fn offered_within(
  clock: memory.Clock,
  stuck: fn() -> Nil,
  healthy: System(Origin),
  work: List(Work),
  steps: Int,
) -> Bool {
  case steps {
    0 -> False
    _ -> {
      memory.advance(clock, duration.seconds(5))
      stuck()
      let theirs = pending(healthy, 100)
      case list.all(work, list.contains(theirs, _)) {
        True -> True
        False -> offered_within(clock, stuck, healthy, work, steps - 1)
      }
    }
  }
}

fn a_copy_that_lists_and_never_performs_loses_its_claims_within_a_lease(
  rig: Rig,
) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, one, tabs) = started(rig, backend)
  let assert Ok(two) = system.start(plan, on: backend)
  list.each(["t1", "t2"], add(tabs, _))
  let mine = pending(one, 100)
  assert mine != []
  assert pending(two, 100) == []
  // One keeps listing, as an observer polling `pending` would, and never
  // performs: the other is offered its work once the claim's lease (30 s)
  // has run, however often one lists.
  let listing = fn() {
    let _ = pending(one, 100)
    Nil
  }
  assert offered_within(clock, listing, two, mine, 7)
  list.each(mine, fn(work) {
    assert system.perform(two, work) == Settled
  })
}

fn a_copy_whose_every_turn_fails_loses_its_claims_within_a_lease(rig: Rig) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, two, tabs) = started(rig, backend)
  // A copy that reads, and whose every write fails: its turns, and the
  // tracks that would let its claims go.
  let down = fn() { backend.StoreDown("this copy cannot write") }
  let failing =
    backend.Backend(
      ..backend,
      turn: fn(_, _, _, _) { Error(backend.Unanswered(down().reason)) },
      keep_track: fn(_, _) { Error(down()) },
      advance: fn(_, _) { Error(down()) },
    )
  let assert Ok(one) = system.start(plan, on: failing)
  list.each(["t1", "t2"], add(tabs, _))
  let mine = pending(one, 100)
  assert mine != []
  let trying = fn() {
    list.each(pending(one, 100), fn(work) {
      let _ = system.perform(one, work)
      Nil
    })
  }
  assert offered_within(clock, trying, two, mine, 7)
  list.each(mine, fn(work) {
    assert system.perform(two, work) == Settled
  })
}

fn a_copy_wakes_when_its_lapsed_claims_come_back_to_it(rig: Rig) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(_, one, tabs) = started(rig, backend)
  list.each(["t1", "t2"], add(tabs, _))
  // Claimed at t0 for the default 30 s, and let lapse.
  assert pending(one, 100) != []
  memory.advance(clock, by: duration.seconds(31))
  assert pending(one, 100) == []
  assert system.next_wake(one)
    == Ok(Some(timestamp.add(t0(), duration.seconds(60))))
}

// A store whose client crashes.

fn a_store_call_that_crashes_is_a_store_failure(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  // As a store client does on an error it has no clause for.
  let crashing =
    backend.Backend(
      ..backend,
      survey: fn(_, _, _, _) { panic as "no clause for einval" },
      next_wake: fn(_, _) { panic as "no clause for einval" },
    )
  let #(plan, _) = plan(rig)
  let assert Ok(one) = system.start(plan, on: crashing)
  let assert Error(system.StoreError(_)) = system.pending(one, at_most: 10)
  let assert Error(system.StoreError(_)) = system.next_wake(one)
  // Starting checks every state machine's tables: a crash there is a
  // state machine whose store does not answer.
  let assert Error(_) =
    system.start(
      plan,
      on: backend.Backend(..backend, installation: fn(_) {
        panic as "no clause for einval"
      }),
    )
}
// Round trips.
