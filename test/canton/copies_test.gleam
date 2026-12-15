//// Two systems started from one plan on one backend stand for two copies
//// of a service; and turns of one partition from many processes.

import canton.{Applied}
import canton/contract
import canton/memory
import canton/system.{Settled, Stale}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/set
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import support/counter
import support/ledger
import support/listing
import support/picky
import support/rig
import support/tabs

pub fn two_copies_see_the_same_work_and_each_line_applies_once_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: timestamp.from_unix_seconds(1_000_000))
  let backend = rig.backend(rig, clock)
  let #(plan, tabs_handle) =
    system.system()
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, tabs.initial(), tabs.decider()),
    ))
  let #(plan, counter_handle) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        rig.storage(rig, counter.initial(), counter.decider("counter")),
      ),
    )
  let #(plan, _) =
    system.add(
      plan,
      picky.definition(
        "picky",
        tabs.added("tabs"),
        rig.storage(rig, picky.initial(), picky.decider()),
      ),
    )
  let #(plan, ledger_handle) =
    system.add(plan, ledger.definition(rig.storage(rig, [], ledger.decider())))
  let assert Ok(one) = system.start(plan, on: backend)
  let assert Ok(two) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(one, tabs_handle)
  let send = fn(id, command) {
    assert system.send(tabs, contract.id(id), command) == Applied
  }
  send("c1", tabs.Open("t1"))
  send("c2", tabs.Open("t2"))
  send("c3", tabs.Add("t1", 5))
  send("c4", tabs.Add("t2", 6))
  send("c5", tabs.Add("t1", 7))
  // Round after round, both copies see the same pending work and both
  // perform all of it, in opposite orders: each piece settles once, on
  // whichever copy came first, and is stale on the other.
  let rounds =
    list.map(list.repeat(Nil, 6), fn(_) {
      let pending = listing.pending(one)
      assert listing.pending(two) == pending
      let firsts =
        list.map(pending, fn(work) {
          let first = system.perform(one, work)
          assert system.perform(two, work) == Stale
          first
        })
      list.each(list.reverse(pending), fn(work) {
        let _ = system.perform(two, work)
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
  assert system.read(counter, contract.partition("t1"))
    == Ok(counter.State(seen: [5, 7], summarized: 2))
  assert system.read(counter, contract.partition("t2"))
    == Ok(counter.State(seen: [6], summarized: 1))
  let assert Ok(ledger) = system.get(two, ledger_handle)
  let assert Ok(entered) = system.read(ledger, contract.partition("book"))
  assert list.sort(entered, string.compare) == ["t1", "t1", "t2"]
}

const processes = 8

const each = 25

pub fn concurrent_turns_of_one_partition_all_apply_in_some_serial_order_test() {
  use rig <- rig.each()
  let backend =
    rig.backend(rig, memory.clock(at: timestamp.from_unix_seconds(1_000_000)))
  let #(plan, handle) =
    system.system()
    |> system.add(ledger.definition(rig.storage(rig, [], ledger.decider())))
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
          system.send(ledger, contract.id(entry), entry)
        })
      process.send(finished, #(p, answers))
    })
  })
  let answers =
    list.map(list.repeat(Nil, processes), fn(_) {
      let assert Ok(#(_, answers)) = process.receive(finished, 10_000)
      answers
    })
  assert list.flatten(answers) |> list.all(fn(answer) { answer == Applied })
  let assert Ok(entered) = system.read(ledger, contract.partition("book"))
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
      context: contract.name("ledger"),
      partition: contract.partition("book"),
    )
  assert list.length(snapshot.recorded) == processes * each
}
