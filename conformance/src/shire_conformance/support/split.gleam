//// Test support: tabs, the ledger they tell, and a listener that hears each
//// amount tabs add twice, in the tab's partition and in "all", crashing in
//// "all" when told to.

import gleam/list
import gleam/time/timestamp.{type Timestamp}
import shire.{Reaction}
import shire/backend.{type Backend}
import shire/contract
import shire/storage.{type Storage}
import shire/system.{type StateMachine, type System}
import shire/work.{Deliver, LineId}
import shire_conformance/rig.{type Rig}
import shire_conformance/support/ledger
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/reads
import shire_conformance/support/tabs

pub fn t0() -> Timestamp {
  timestamp.from_unix_seconds(1_000_000)
}

/// What a split listener keeps per partition: every amount it heard there,
/// in order, each with the tab it came from and the time of its turn.
pub type Heard =
  List(#(String, Int, Timestamp))

/// A listener of the tabs that hears each amount twice: in the tab's own
/// partition and in the partition "all". Its turn in "all" crashes on the
/// tries `crashing` says.
pub fn split(
  storage: Storage(Heard, shire.NoCommand, #(String, Int, Timestamp)),
  from: shire.Start,
  crashing: fn() -> Bool,
) -> shire.Defined(
  Heard,
  #(String, Int, Timestamp),
  shire.NoCommand,
  shire.NoTimer,
  Nil,
  Nil,
) {
  shire.state_machine(
    named: contract.name("split"),
    storage: storage,
    evolve: fn(heard, one) { list.append(heard, [one]) },
  )
  |> shire.hears(
    [
      shire.on_fact(tabs.added("tabs"), from:, as_heard: fn(envelope) {
        let #(tab, amount) = envelope.fact
        [
          #(contract.partition(tab), #(False, tab, amount, envelope.at)),
          #(contract.partition("all"), #(True, tab, amount, envelope.at)),
        ]
      }),
    ],
    react: fn(_, _, signal: #(Bool, String, Int, Timestamp)) {
      let #(in_all, tab, amount, at) = signal
      case in_all && crashing() {
        True -> panic as "the turn in all crashed"
        False -> Reaction([#(tab, amount, at)], [])
      }
    },
  )
}

pub type World {
  World(
    system: System(Origin),
    tabs: StateMachine(
      tabs.Tab,
      tabs.Command,
      tabs.Timer,
      Nil,
      tabs.Refusal,
      Origin,
    ),
    split: StateMachine(Heard, shire.NoCommand, shire.NoTimer, Nil, Nil, Origin),
  )
}

pub fn world(
  rig: Rig,
  backend: Backend,
  from: shire.Start,
  crashing: fn() -> Bool,
) -> World {
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let #(plan, _) =
    system.add(plan, ledger.definition(rig.storage(rig, fn(_) { [] })))
  let #(plan, split_handle) =
    system.add(plan, split(rig.storage(rig, fn(_) { [] }), from, crashing))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let assert Ok(split) = system.get(started, split_handle)
  World(system: started, tabs:, split:)
}

pub fn send(world: World, id: String, command: tabs.Command) -> Nil {
  assert system.send(world.tabs, contract.id(id), origin.a_test(), command)
    == shire.Applied(Nil)
}

pub fn heard(world: World, partition: String) -> List(#(String, Int)) {
  let assert Ok(heard) = reads.state(world.split, contract.partition(partition))
  list.map(heard, fn(one) { #(one.0, one.1) })
}

pub fn added(seq: Int) -> work.Work {
  Deliver(
    contract.name("split"),
    LineId(contract.name("tabs"), contract.partition("t1"), seq),
  )
}
