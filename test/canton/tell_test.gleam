//// Delivering tells to the contexts they address; asks and calls stay
//// unrouted.

import canton.{Applied}
import canton/contract
import canton/memory
import canton/system.{Parked, Settled, Stale}
import canton/work.{Deliver, LineId, NoSuchContext, Teller}
import gleam/list
import gleam/option.{None, Some}
import gleam/time/timestamp
import support/ledger
import support/listing
import support/tabs

fn line(partition: String, seq: Int) -> work.LineId {
  LineId(contract.name("tabs"), contract.partition(partition), seq)
}

fn tells(pending: List(work.Work)) -> List(work.Work) {
  list.filter(pending, fn(work) {
    case work {
      Deliver(Teller, _) -> True
      _ -> False
    }
  })
}

/// The tabs, and the ledger they tell if `with_ledger`.
fn start(with_ledger: Bool) {
  let backend =
    memory.backend(memory.clock(at: timestamp.from_unix_seconds(1_000_000)))
  let #(plan, tabs_handle) =
    system.system()
    |> system.add(tabs.definition(
      "tabs",
      memory.storage(tabs.initial(), tabs.decider()),
    ))
  let #(plan, ledger_handle) = case with_ledger {
    False -> #(plan, None)
    True -> {
      let #(plan, handle) =
        system.add(
          plan,
          ledger.definition(memory.storage([], ledger.decider())),
        )
      #(plan, Some(handle))
    }
  }
  let assert Ok(started) = system.start(plan, on: backend)
  #(started, tabs_handle, ledger_handle)
}

pub fn a_tell_reaches_the_context_it_addresses_once_test() {
  let #(started, tabs_handle, ledger_handle) = start(True)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let assert Some(ledger_handle) = ledger_handle
  let assert Ok(ledger) = system.get(started, ledger_handle)
  assert system.send(tabs, contract.id("c1"), tabs.Open("t1")) == Applied
  assert system.send(tabs, contract.id("c2"), tabs.Add("t1", 5)) == Applied
  assert system.send(tabs, contract.id("c3"), tabs.Add("t1", 6)) == Applied
  // One partition: its tells go in order, the first one first.
  assert tells(listing.pending(started)) == [Deliver(Teller, line("t1", 1))]
  assert system.perform(started, Deliver(Teller, line("t1", 1))) == Settled
  assert system.perform(started, Deliver(Teller, line("t1", 1))) == Stale
  assert tells(listing.pending(started)) == [Deliver(Teller, line("t1", 3))]
  let _ = listing.settle(started)
  assert system.read(ledger, contract.partition("book")) == Ok(["t1", "t1"])
}

pub fn a_tell_to_a_context_not_in_the_system_parks_at_once_test() {
  let #(started, tabs_handle, _) = start(False)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  assert system.send(tabs, contract.id("c1"), tabs.Open("t1")) == Applied
  assert system.send(tabs, contract.id("c2"), tabs.Add("t1", 5)) == Applied
  assert system.send(tabs, contract.id("c3"), tabs.Open("t2")) == Applied
  assert system.send(tabs, contract.id("c4"), tabs.Add("t2", 5)) == Applied
  assert system.perform(started, Deliver(Teller, line("t1", 1)))
    == Parked(NoSuchContext(contract.name("ledger")))
  // It blocks the tells after it in its partition, and only there.
  assert tells(listing.pending(started)) == [Deliver(Teller, line("t2", 1))]
}

pub fn asks_and_calls_are_written_and_left_unrouted_test() {
  let #(started, tabs_handle, _) = start(True)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  assert system.send(tabs, contract.id("c1"), tabs.Open("t1")) == Applied
  assert system.send(tabs, contract.id("c2"), tabs.Close("t1")) == Applied
  assert listing.pending(started) == []
  assert listing.settle(started) == 0
  assert listing.unrouted(started)
    == [
      system.AskNotRouted(line("t1", 1), to: contract.name("ledger")),
      system.CallNotMade(line("t1", 2), outside: "printer"),
    ]
}
