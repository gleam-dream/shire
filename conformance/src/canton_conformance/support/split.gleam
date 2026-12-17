//// Test support: tabs, the ledger they tell, and a listener that hears each
//// amount tabs add twice, in the tab's partition and in "all", crashing in
//// "all" when told to.

import canton.{Reaction}
import canton/backend.{type Backend}
import canton/contract
import canton/storage.{type Storage}
import canton/system.{type Context, type System}
import canton/work.{Deliver, LineId}
import canton_conformance/rig.{type Rig}
import canton_conformance/support/ledger
import canton_conformance/support/origin.{type Origin}
import canton_conformance/support/reads
import canton_conformance/support/tabs
import gleam/list
import gleam/time/timestamp.{type Timestamp}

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
  storage: Storage(Heard, canton.NoCommand, #(String, Int, Timestamp)),
  from: canton.Start,
  crashing: fn() -> Bool,
) -> canton.Defined(
  Heard,
  #(String, Int, Timestamp),
  canton.NoCommand,
  canton.NoTimer,
  Nil,
  Nil,
) {
  canton.context(
    named: contract.name("split"),
    storage: storage,
    evolve: fn(heard, one) { list.append(heard, [one]) },
  )
  |> canton.hears(
    [
      canton.on_fact(tabs.added("tabs"), from:, as_heard: fn(envelope) {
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
    tabs: Context(tabs.Tab, tabs.Command, tabs.Timer, Nil, tabs.Refusal, Origin),
    split: Context(Heard, canton.NoCommand, canton.NoTimer, Nil, Nil, Origin),
  )
}

pub fn world(
  rig: Rig,
  backend: Backend,
  from: canton.Start,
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
    == canton.Applied(Nil)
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
