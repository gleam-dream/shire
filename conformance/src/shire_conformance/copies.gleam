//// Two systems started from one plan on one backend stand for two copies
//// of a service; and turns of one partition from many processes.
////
//// Copies divide the work by claims (see `driving`); a claim only
//// divides it. Two copies that perform one piece at once (a claim lapsed
//// under a slow copy) apply it once, by the id its turn runs under and
//// the place its commit moves; the cost is an outside call performed
//// twice, and a try that is not counted. The racing tests below pin it.

import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import shire.{Applied}
import shire/backend.{type Backend, Backend}
import shire/contract
import shire/memory
import shire/system.{type System, Retrying, Settled, Stale}
import shire/work.{type Work, Deliver, LineId, Track}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/counter
import shire_conformance/support/ledger
import shire_conformance/support/listing
import shire_conformance/support/notices
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/picky
import shire_conformance/support/reads
import shire_conformance/support/tabs

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(two_copies_see_the_same_work_and_each_line_applies_once),
    scenario.of(
      concurrent_turns_of_one_partition_all_apply_in_some_serial_order,
    ),
    scenario.of(two_copies_delivering_one_line_at_once_apply_it_once),
    scenario.of(two_copies_performing_one_call_at_once_perform_it_once),
    scenario.of(two_copies_trying_one_line_at_once_count_one_try),
  ]
}

fn two_copies_see_the_same_work_and_each_line_applies_once(rig: Rig) {
  let clock = memory.clock(at: timestamp.from_unix_seconds(1_000_000))
  let backend = rig.backend(rig, clock)
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let #(plan, counter_handle) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        rig.storage(rig, fn(_) { counter.initial() }),
      ),
    )
  let #(plan, _) =
    system.add(
      plan,
      picky.definition(
        "picky",
        tabs.added("tabs"),
        rig.storage(rig, fn(_) { picky.initial() }),
      ),
    )
  let #(plan, ledger_handle) =
    system.add(plan, ledger.definition(rig.storage(rig, fn(_) { [] })))
  let assert Ok(one) = system.start(plan, on: backend)
  let assert Ok(two) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(one, tabs_handle)
  let send = fn(id, command) {
    assert system.send(tabs, contract.id(id), origin.a_test(), command)
      == Applied(Nil)
  }
  send("c1", tabs.Open("t1"))
  send("c2", tabs.Open("t2"))
  send("c3", tabs.Add("t1", 5))
  send("c4", tabs.Add("t2", 6))
  send("c5", tabs.Add("t1", 7))
  // Round after round, the copies take disjoint work; each performs its
  // own, then the other's: each piece settles once, on whichever copy came
  // first, and is stale on the other.
  let rounds =
    list.map(list.repeat(Nil, 6), fn(_) {
      let mine = listing.pending(one)
      let theirs = listing.pending(two)
      assert set.intersection(set.from_list(mine), set.from_list(theirs))
        == set.new()
      let firsts =
        list.map(mine, fn(work) {
          let first = system.perform(one, work)
          assert system.perform(two, work) == Stale
          first
        })
      list.each(list.reverse(theirs), fn(work) {
        let _ = system.perform(two, work)
        let _ = system.perform(one, work)
        Nil
      })
      // Then timers come due.
      memory.advance(clock, by: duration.hours(1))
      firsts
    })
  // A piece listed in a round can be made stale by one performed before
  // it in that round (a delivery that re-arms a timer listed as due), on
  // both copies alike; nothing fails.
  assert list.all(list.flatten(rounds), fn(done) {
    done == Settled || done == Stale
  })
  assert listing.parked(one) == []
  assert listing.pending(one) == []
  let assert Ok(counter) = system.get(two, counter_handle)
  assert reads.state(counter, contract.partition("t1"))
    == Ok(counter.State(seen: [5, 7], summarized: 2))
  assert reads.state(counter, contract.partition("t2"))
    == Ok(counter.State(seen: [6], summarized: 1))
  let assert Ok(ledger) = system.get(two, ledger_handle)
  let assert Ok(entered) = reads.state(ledger, contract.partition("book"))
  assert list.sort(entered, string.compare) == ["t1", "t1", "t2"]
}

const processes = 8

const each = 25

fn concurrent_turns_of_one_partition_all_apply_in_some_serial_order(rig: Rig) {
  let backend =
    rig.backend(rig, memory.clock(at: timestamp.from_unix_seconds(1_000_000)))
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(ledger.definition(rig.storage(rig, fn(_) { [] })))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(ledger) = system.get(started, handle)
  let finished = process.new_subject()
  let entries = fn(p) {
    list.map(list.repeat(Nil, each) |> list.index_map(fn(_, i) { i }), fn(i) {
      "p" <> int.to_string(p) <> "-" <> int.to_string(i)
    })
  }
  list.repeat(Nil, processes)
  |> list.index_map(fn(_, p) { p })
  |> list.each(fn(p) {
    process.spawn(fn() {
      let answers =
        list.map(entries(p), fn(entry) {
          system.send(ledger, contract.id(entry), origin.a_test(), entry)
        })
      process.send(finished, #(p, answers))
    })
  })
  let answers =
    list.map(list.repeat(Nil, processes), fn(_) {
      let assert Ok(#(_, answers)) = process.receive(finished, 10_000)
      answers
    })
  assert list.flatten(answers)
    |> list.all(fn(answer) { answer == Applied(Nil) })
  let assert Ok(entered) = reads.state(ledger, contract.partition("book"))
  // Nothing lost, nothing twice.
  assert list.length(entered) == processes * each
  let all =
    list.repeat(Nil, processes)
    |> list.index_map(fn(_, p) { entries(p) })
    |> list.flatten
  assert set.from_list(entered) == set.from_list(all)
  // A serial order: each process's entries in the order it sent them.
  list.repeat(Nil, processes)
  |> list.index_map(fn(_, p) { p })
  |> list.each(fn(p) {
    let prefix = "p" <> int.to_string(p) <> "-"
    assert list.filter(entered, string.starts_with(_, prefix)) == entries(p)
  })
  let assert Ok(snapshot) =
    rig.snapshot(
      rig,
      of: backend,
      state_machine: contract.name("ledger"),
      partition: contract.partition("book"),
    )
  assert list.length(snapshot.recorded) == processes * each
}

// Two copies racing on one piece of work.

type Count

@external(erlang, "shire_conformance_ffi", "count_new")
fn count_new() -> Count

@external(erlang, "shire_conformance_ffi", "count_up")
fn count_up(count: Count) -> Int

@external(erlang, "shire_conformance_ffi", "count_of")
fn count_of(count: Count) -> Int

/// One way to hold a copy still in the middle of a piece of work: the
/// first time it is reached, it sends on `reached` the subject it waits on
/// to go on.
type Hold {
  Hold(times: Count, reached: process.Subject(process.Subject(Nil)))
}

fn hold() -> Hold {
  Hold(count_new(), process.new_subject())
}

/// Run `then`, first holding still if this is the first time.
fn held(hold: Hold, then: fn() -> a) -> a {
  case count_up(hold.times) {
    1 -> {
      let go = process.new_subject()
      process.send(hold.reached, go)
      let assert Ok(Nil) = process.receive(go, 10_000)
      then()
    }
    _ -> then()
  }
}

/// Run `then`, held first by `hold` if there is one.
fn maybe_held(hold: Option(Hold), then: fn() -> a) -> a {
  case hold {
    Some(hold) -> held(hold, then)
    None -> then()
  }
}

/// `inner`, with every turn of `state_machine` counted, and the first read of
/// a line and the first `keep_track` held.
fn racing(
  inner: Backend,
  state_machine: String,
  turns: Count,
  line: Option(Hold),
  keep_track: Option(Hold),
) -> Backend {
  Backend(
    ..inner,
    turn: fn(name, partition, entry, work) {
      case name == contract.name(state_machine) {
        True -> count_up(turns)
        False -> 0
      }
      inner.turn(name, partition, entry, work)
    },
    line: fn(id) { maybe_held(line, fn() { inner.line(id) }) },
    keep_track: fn(work, track) {
      maybe_held(keep_track, fn() { inner.keep_track(work, track) })
    },
  )
}

/// Copy one performs `work` in a process of its own and is held at
/// `hold`; then copy two performs it to the end; then copy one goes on.
/// What each copy's performance did, one's first.
fn race(
  one: System(Origin),
  two: System(Origin),
  work: Work,
  hold: Hold,
) -> #(system.Done, system.Done) {
  let done = process.new_subject()
  process.spawn(fn() { process.send(done, system.perform(one, work)) })
  let assert Ok(go) = process.receive(hold.reached, 10_000)
  let second = system.perform(two, work)
  process.send(go, Nil)
  let assert Ok(first) = process.receive(done, 10_000)
  #(first, second)
}

fn two_copies_delivering_one_line_at_once_apply_it_once(rig: Rig) {
  let clock = memory.clock(at: timestamp.from_unix_seconds(1_000_000))
  let turns = count_new()
  let reading = hold()
  let backend =
    racing(rig.backend(rig, clock), "counter", turns, Some(reading), None)
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
  let #(plan, counter_handle) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        rig.storage(rig, fn(_) { counter.initial() }),
      ),
    )
  let assert Ok(one) = system.start(plan, on: backend)
  let assert Ok(two) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(one, tabs_handle)
  assert system.send(tabs, contract.id("c1"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  assert system.send(
      tabs,
      contract.id("c2"),
      origin.a_test(),
      tabs.Add("t1", 5),
    )
    == Applied(Nil)
  let work =
    Deliver(
      contract.name("counter"),
      LineId(contract.name("tabs"), contract.partition("t1"), 2),
    )
  assert list.contains(listing.pending(one), work)
  // Copy one is held as it reads the line; copy two delivers it to the
  // end; then copy one finds it no longer its reader's head, under the
  // lock its turn takes, and runs nothing.
  assert race(one, two, work, reading) == #(Stale, Settled)
  // The counter saw 5 once.
  assert count_of(turns) == 2
  let assert Ok(counter) = system.get(two, counter_handle)
  assert reads.state(counter, contract.partition("t1"))
    == Ok(counter.State(seen: [5], summarized: 0))
  assert !list.contains(listing.pending(one), work)
  assert backend.track(work) == Ok(None)
}

fn two_copies_performing_one_call_at_once_perform_it_once(rig: Rig) {
  let clock = memory.clock(at: timestamp.from_unix_seconds(1_000_000))
  let backend = rig.backend(rig, clock)
  let calls = count_new()
  let performing = hold()
  let #(plan, notices_handle) =
    system.plan(origins: origin.codec())
    |> system.add(
      notices.definition(rig.storage(rig, fn(_) { notices.initial() })),
    )
  let plan =
    system.performs(plan, notices.mailer(), with: fn(_, text) {
      let call = count_up(calls)
      held(performing, fn() {
        system.Finished(Ok("receipt-" <> int.to_string(call) <> ":" <> text))
      })
    })
  let assert Ok(one) = system.start(plan, on: backend)
  let assert Ok(two) = system.start(plan, on: backend)
  let assert Ok(notices) = system.get(one, notices_handle)
  assert system.send(
      notices,
      contract.id("n1"),
      origin.a_test(),
      notices.Send("n1", "hi"),
    )
    == Applied(Nil)
  let work =
    work.Call(LineId(contract.name("notices"), contract.partition("n1"), 1))
  assert listing.pending(one) == [work]
  // Copy one is held inside the mailer, the call begun; copy two finds it
  // begun and performs nothing; copy one's result is stored.
  assert race(one, two, work, performing) == #(Settled, Stale)
  // The mailer was called once, and its result applies once.
  assert count_of(calls) == 1
  assert listing.settle(one) == 1
  assert reads.state(notices, contract.partition("n1"))
    == Ok(notices.Sent("receipt-1:hi"))
  assert listing.pending(one) == []
}

fn two_copies_trying_one_line_at_once_count_one_try(rig: Rig) {
  let clock = memory.clock(at: timestamp.from_unix_seconds(1_000_000))
  let keep_track = hold()
  let backend =
    racing(
      rig.backend(rig, clock),
      "counter",
      count_new(),
      None,
      Some(keep_track),
    )
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
  // The counter's rules crash on 13, on every try.
  let #(plan, _) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        rig.storage(rig, fn(_) { counter.initial() }),
      ),
    )
  let assert Ok(one) = system.start(plan, on: backend)
  let assert Ok(two) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(one, tabs_handle)
  assert system.send(tabs, contract.id("c1"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  assert system.send(
      tabs,
      contract.id("c2"),
      origin.a_test(),
      tabs.Add("t1", 13),
    )
    == Applied(Nil)
  let work =
    Deliver(
      contract.name("counter"),
      LineId(contract.name("tabs"), contract.partition("t1"), 2),
    )
  assert list.contains(listing.pending(one), work)
  // Both copies try it, crash, and record their try from the same track
  // they read: one try is counted, though two ran.
  let assert #(Retrying(..), Retrying(..)) = race(one, two, work, keep_track)
  let assert Ok(Some(Track(
    tries: 1,
    counted: 1,
    retry_at: Some(_),
    last: Some(work.NotWritten(shire.Crashed(_))),
    status: work.Open,
  ))) = backend.track(work)
  // A try not counted only delays parking: it never parks early, and the
  // line is still offered once its pause is over.
  memory.advance(clock, by: duration.minutes(1))
  assert list.contains(listing.pending(one), work)
  assert listing.parked(one) == []
}
