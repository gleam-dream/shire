//// Delivering tells to the state machines they address: each state machine
//// reads the lines addressed to it, in each source partition's order, from its
//// own place.

import gleam/list
import gleam/option.{None, Some}
import gleam/time/timestamp
import shire.{Applied, Crashed, NotWritten}
import shire/backend.{type Backend}
import shire/contract
import shire/memory
import shire/system.{type System, Parked, Settled, Stale}
import shire/work.{type Work, Deliver, LineId}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/ids
import shire_conformance/support/ledger
import shire_conformance/support/listing
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/reads
import shire_conformance/support/tabs

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_tell_reaches_the_state_machine_it_addresses_once),
    scenario.of(a_parked_tell_holds_back_only_its_own_reader),
    scenario.of(
      a_tell_to_a_state_machine_not_in_the_system_is_refused_in_the_senders_turn,
    ),
    scenario.of(a_tell_whose_reader_left_the_plan_is_unrouted_and_holds_nothing),
    scenario.of(a_tell_refused_is_not_recorded_and_its_retry_decides_again),
    scenario.of(a_parked_refusal_reads_as_the_receivers_own_type),
  ]
}

fn line(partition: String, seq: Int) -> work.LineId {
  LineId(contract.name("tabs"), contract.partition(partition), seq)
}

/// What `reader` is offered.
fn read_by(system: System(Origin), reader: String) -> List(Work) {
  let assert Ok(pending) = system.pending(system, at_most: 1000)
  list.filter(pending, fn(work) {
    case work {
      Deliver(name, _) -> name == contract.name(reader)
      _ -> False
    }
  })
}

fn to(reader: String, partition: String, seq: Int) -> Work {
  Deliver(contract.name(reader), line(partition, seq))
}

/// The tabs, and the ledgers named `ledgers`.
fn start(rig: Rig, ledgers: List(String)) {
  let backend =
    rig.backend(rig, memory.clock(at: timestamp.from_unix_seconds(1_000_000)))
  start_on(rig, backend, ledgers)
}

/// As `start`, on `backend`.
fn start_on(rig: Rig, backend: Backend, ledgers: List(String)) {
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let #(plan, handles) =
    list.fold(ledgers, #(plan, []), fn(acc, name) {
      let #(plan, handles) = #(acc.0, acc.1)
      let #(plan, handle) =
        system.add(plan, ledger.named(name, rig.storage(rig, fn(_) { [] })))
      #(plan, [#(name, handle), ..handles])
    })
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let entries = fn(name) {
    case list.key_find(handles, name) {
      Ok(handle) -> {
        let assert Ok(ledger) = system.get(started, handle)
        let assert Ok(entered) = reads.state(ledger, contract.partition("book"))
        Some(entered)
      }
      Error(Nil) -> None
    }
  }
  #(started, tabs, entries)
}

fn a_tell_reaches_the_state_machine_it_addresses_once(rig: Rig) {
  let #(started, tabs, entries) = start(rig, ["ledger"])
  assert system.send(tabs, contract.id("c1"), origin.a_test(), tabs.Open("t1"))
    == Applied(Nil)
  assert system.send(
      tabs,
      contract.id("c2"),
      origin.a_test(),
      tabs.Add("t1", 5),
    )
    == Applied(Nil)
  assert system.send(
      tabs,
      contract.id("c3"),
      origin.a_test(),
      tabs.Add("t1", 6),
    )
    == Applied(Nil)
  // One partition: its tells go in order, the first one first.
  assert read_by(started, "ledger") == [to("ledger", "t1", 1)]
  assert listing.perform(started, to("ledger", "t1", 1)) == Settled
  assert listing.perform(started, to("ledger", "t1", 1)) == Stale
  assert read_by(started, "ledger") == [to("ledger", "t1", 3)]
  let assert Ok(_) = system.settle(started)
  assert entries("ledger") == Some(["t1", "t1"])
}

fn a_parked_tell_holds_back_only_its_own_reader(rig: Rig) {
  let #(started, tabs, entries) = start(rig, ["x", "y"])
  let copy = fn(id, to, entry) {
    assert system.send(
        tabs,
        contract.id(id),
        origin.a_test(),
        tabs.Copy("t1", to, entry),
      )
      == Applied(Nil)
  }
  copy("c1", "x", "bad")
  copy("c2", "y", "a")
  copy("c3", "x", "c")
  copy("c4", "y", "d")
  assert read_by(started, "x") == [to("x", "t1", 1)]
  assert read_by(started, "y") == [to("y", "t1", 2)]
  // Nobody is owed the ledger's refusal: the tell to x parks at once.
  assert listing.perform(started, to("x", "t1", 1))
    == Parked(work.Refused("unwelcome"))
  let assert Ok(_) = system.settle(started)
  // y read on past x's parked line, in its own order; x waits behind it.
  assert entries("y") == Some(["a", "d"])
  assert entries("x") == Some([])
  assert read_by(started, "x") == []
}

fn a_tell_to_a_state_machine_not_in_the_system_is_refused_in_the_senders_turn(
  rig: Rig,
) {
  let #(started, tabs, entries) = start(rig, ["y"])
  let copy = fn(id, to, entry) {
    system.send(
      tabs,
      contract.id(id),
      origin.a_test(),
      tabs.Copy("t1", to, entry),
    )
  }
  // The sender's rules addressed an inbox the system does not have: a
  // defect of the sender, said in its own turn, which writes nothing.
  assert copy("c1", "nowhere", "a")
    == NotWritten(Crashed(
      "a tell or an ask addressed the inbox of nowhere, which the system does not have",
    ))
  assert copy("c2", "y", "b") == Applied(Nil)
  // The refused tell took no place in the line: y reads the first.
  assert read_by(started, "y") == [to("y", "t1", 1)]
  let assert Ok(_) = system.settle(started)
  assert entries("y") == Some(["b"])
  assert system.unrouted(started) == Ok([])
}

fn a_tell_whose_reader_left_the_plan_is_unrouted_and_holds_nothing(rig: Rig) {
  let backend =
    rig.backend(rig, memory.clock(at: timestamp.from_unix_seconds(1_000_000)))
  let #(_, tabs, _) = start_on(rig, backend, ["x", "y"])
  let copy = fn(id, to, entry) {
    assert system.send(
        tabs,
        contract.id(id),
        origin.a_test(),
        tabs.Copy("t1", to, entry),
      )
      == Applied(Nil)
  }
  copy("c1", "x", "a")
  copy("c2", "y", "b")
  // The system starts again without x: nobody reads x's line, and it holds
  // back no one.
  let #(started, _, entries) = start_on(rig, backend, ["y"])
  assert read_by(started, "y") == [to("y", "t1", 2)]
  let assert Ok(_) = system.settle(started)
  assert entries("y") == Some(["b"])
  assert system.parked(started) == Ok([])
  assert system.unrouted(started)
    == Ok([system.TellUnread(line("t1", 1), to: contract.name("x"))])
}

fn a_tell_refused_is_not_recorded_and_its_retry_decides_again(rig: Rig) {
  let backend =
    rig.backend(rig, memory.clock(at: timestamp.from_unix_seconds(1_000_000)))
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let #(plan, ledger_handle) =
    system.add(plan, ledger.named("x", rig.storage(rig, fn(_) { [] })))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let assert Ok(x) = system.get(started, ledger_handle)
  let book = contract.partition("book")
  assert system.send(
      tabs,
      contract.id("c1"),
      origin.a_test(),
      tabs.Copy("t1", "x", "bad"),
    )
    == Applied(Nil)
  // Nobody is owed the refusal: parked, and nothing recorded.
  let told = to("x", "t1", 1)
  assert listing.perform(started, told) == Parked(work.Refused("unwelcome"))
  assert backend.recorded(contract.name("x"), book, ids.of(told, into: "book"))
    == Ok(None)
  // The state changes; a person's retry decides again, against it.
  assert system.send(x, contract.id("w"), origin.a_test(), "welcome bad")
    == Applied(Nil)
  let assert Ok(Nil) = system.retry(started, told)
  assert listing.perform(started, told) == Settled
  assert reads.state(x, book) == Ok(["welcome bad", "bad"])
}

fn a_parked_refusal_reads_as_the_receivers_own_type(rig: Rig) {
  let backend =
    rig.backend(rig, memory.clock(at: timestamp.from_unix_seconds(1_000_000)))
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let #(plan, x_handle) =
    system.add(plan, ledger.named("x", rig.storage(rig, fn(_) { [] })))
  let #(plan, y_handle) =
    system.add(plan, ledger.named("y", rig.storage(rig, fn(_) { [] })))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let assert Ok(x) = system.get(started, x_handle)
  let assert Ok(y) = system.get(started, y_handle)
  assert system.send(
      tabs,
      contract.id("c1"),
      origin.a_test(),
      tabs.Copy("t1", "x", "bad"),
    )
    == Applied(Nil)
  let assert Parked(_) = listing.perform(started, to("x", "t1", 1))
  // A screen reads the refusal as the ledger's own type.
  let assert Ok([parked]) = system.parked_in(x)
  assert parked.work == to("x", "t1", 1)
  assert parked.why == work.Refused(ledger.Unwelcome)
  assert parked.tries == 1
  // Only the work of the state machine given: y has none.
  assert system.parked_in(y) == Ok([])
}
