//// The origin of a direct command, and the root of everything that comes
//// of it: every record, line and timer answers which direct command, sent
//// by whom and why, it came of.

import canton.{Applied}
import canton/contract
import canton/memory
import canton/system.{OfLine, OfRecord, OfTimer, Rooted}
import canton/work.{Deliver, Fire, LineId, Root, TimerId}
import canton_conformance/rig.{type Rig}
import canton_conformance/scenario
import canton_conformance/support/ids
import canton_conformance/support/ledger
import canton_conformance/support/origin.{Origin}
import canton_conformance/support/tabs
import gleam/time/duration
import gleam/time/timestamp

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(
      every_record_line_and_timer_names_the_direct_command_at_its_root,
    ),
    scenario.of(a_repeated_id_answers_from_its_record_whatever_its_origin),
  ]
}

fn tabs_name() {
  contract.name("tabs")
}

fn t1() {
  contract.partition("t1")
}

fn every_record_line_and_timer_names_the_direct_command_at_its_root(rig: Rig) {
  let clock = memory.clock(at: timestamp.from_unix_seconds(1_000_000))
  let backend = rig.backend(rig, clock)
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let #(plan, _) =
    system.add(plan, ledger.named("ledger", rig.storage(rig, fn(_) { [] })))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let ana = Origin(by: "ana", because: "a customer sat down")
  let bob = Origin(by: "bob", because: "the customer ordered")
  assert system.send(tabs, contract.id("c1"), ana, tabs.Open("t1"))
    == Applied(Nil)
  assert system.send(tabs, contract.id("c2"), bob, tabs.Add("t1", 5))
    == Applied(Nil)
  let opened = Root(tabs_name(), t1(), contract.id("c1"))
  let added = Root(tabs_name(), t1(), contract.id("c2"))
  // A direct command is its own root.
  assert system.root(
      started,
      of: OfRecord(tabs_name(), t1(), contract.id("c1")),
    )
    == Ok(Rooted(root: opened, origin: ana))
  // Its lines and its armings name it.
  let tell = LineId(tabs_name(), t1(), 1)
  assert system.root(started, of: OfLine(tell)) == Ok(Rooted(added, bob))
  assert system.root(started, of: OfLine(LineId(tabs_name(), t1(), 2)))
    == Ok(Rooted(added, bob))
  let remind = TimerId(tabs_name(), t1(), "remind|t1", 1)
  assert system.root(started, of: OfTimer(remind)) == Ok(Rooted(added, bob))
  // The delivery and the firing that came of it are recorded under it.
  let assert Ok(_) = system.settle(started)
  memory.advance(clock, by: duration.hours(1))
  let assert Ok(_) = system.settle(started)
  let delivered = ids.of(Deliver(contract.name("ledger"), tell), into: "book")
  assert system.root(
      started,
      of: OfRecord(
        contract.name("ledger"),
        contract.partition("book"),
        delivered,
      ),
    )
    == Ok(Rooted(added, bob))
  let fired = ids.of(Fire(remind), into: "t1")
  assert system.root(started, of: OfRecord(tabs_name(), t1(), fired))
    == Ok(Rooted(added, bob))
  // Nothing there has no root.
  assert system.root(
      started,
      of: OfRecord(tabs_name(), t1(), contract.id("c9")),
    )
    == Error(system.NothingThere)
  assert system.root(started, of: OfLine(LineId(tabs_name(), t1(), 9)))
    == Error(system.NothingThere)
}

fn a_repeated_id_answers_from_its_record_whatever_its_origin(rig: Rig) {
  let backend =
    rig.backend(rig, memory.clock(at: timestamp.from_unix_seconds(1_000_000)))
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let ana = Origin(by: "ana", because: "a customer sat down")
  let carol = Origin(by: "carol", because: "she pressed again")
  assert system.send(tabs, contract.id("c1"), ana, tabs.Open("t1"))
    == Applied(Nil)
  // The same id and command again, from someone else: the record answers,
  // and the origin stays the one recorded.
  assert system.send(tabs, contract.id("c1"), carol, tabs.Open("t1"))
    == Applied(Nil)
  assert system.root(
      started,
      of: OfRecord(tabs_name(), t1(), contract.id("c1")),
    )
    == Ok(Rooted(Root(tabs_name(), t1(), contract.id("c1")), ana))
}
