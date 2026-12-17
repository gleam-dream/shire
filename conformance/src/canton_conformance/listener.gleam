//// A context that only listens: no inbox, no `decide`, no answer. It hears
//// what it hears, and nothing can be sent to it: `send` needs a command
//// and its command type has no value, `tell` and `ask` need an inbox and
//// it has none, and a tell of an inbox built with its name is a tell of an
//// inbox the system does not have.

import canton.{Applied, Crashed, NotWritten, Reaction}
import canton/contract
import canton/memory
import canton/storage.{type Storage}
import canton/system.{Edge}
import canton_conformance/rig.{type Rig}
import canton_conformance/scenario
import canton_conformance/support/ledger
import canton_conformance/support/origin
import canton_conformance/support/reads
import canton_conformance/support/tabs
import gleam/time/timestamp

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_listener_hears_and_is_read),
    scenario.of(a_tell_of_an_inbox_with_a_listeners_name_is_of_no_inbox),
  ]
}

/// A listener that sums what the tabs added, per tab.
fn summing(
  storage: Storage(Int, canton.NoCommand, Int),
) -> canton.Defined(Int, Int, canton.NoCommand, canton.NoTimer, Nil, Nil) {
  canton.context(
    named: contract.name("sums"),
    storage:,
    evolve: fn(sum, amount) { sum + amount },
  )
  |> canton.hears(
    [
      canton.on_fact(
        tabs.added("tabs"),
        from: canton.FromBeginning,
        as_heard: fn(heard) {
          let heard = heard.fact
          let #(tab, amount) = heard
          [#(contract.partition(tab), #(tab, amount))]
        },
      ),
    ],
    react: fn(_sum, _at, heard: #(String, Int)) { Reaction([heard.1], []) },
  )
}

fn a_listener_hears_and_is_read(rig: Rig) {
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let #(plan, _) =
    system.add(plan, ledger.definition(rig.storage(rig, fn(_) { [] })))
  let #(plan, sums) = system.add(plan, summing(rig.storage(rig, fn(_) { 0 })))
  assert system.edges(plan)
    == [
      Edge(
        owner: contract.name("tabs"),
        kind: "added",
        listener: contract.name("sums"),
        from: canton.FromBeginning,
      ),
    ]
  let assert Ok(started) =
    system.start(
      plan,
      on: rig.backend(rig, memory.clock(at: timestamp.from_unix_seconds(0))),
    )
  let assert Ok(tabs) = system.get(started, tabs_handle)
  let assert Ok(sums) = system.get(started, sums)
  let send = fn(id, command) {
    system.send(tabs, contract.id(id), origin.a_test(), command)
  }
  assert send("o", tabs.Open("t1")) == Applied(Nil)
  assert send("a", tabs.Add("t1", 3)) == Applied(Nil)
  assert send("b", tabs.Add("t1", 4)) == Applied(Nil)
  let assert Ok(_) = system.settle(started)
  assert reads.state(sums, contract.partition("t1")) == Ok(7)
}

fn a_tell_of_an_inbox_with_a_listeners_name_is_of_no_inbox(rig: Rig) {
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let #(plan, _) = system.add(plan, summing(rig.storage(rig, fn(_) { 0 })))
  let assert Ok(started) =
    system.start(
      plan,
      on: rig.backend(rig, memory.clock(at: timestamp.from_unix_seconds(0))),
    )
  let assert Ok(tabs) = system.get(started, tabs_handle)
  assert system.send(
      tabs,
      contract.id("c"),
      origin.a_test(),
      tabs.Copy("t1", "sums", "entry"),
    )
    == NotWritten(Crashed(
      "a tell or an ask addressed the inbox of sums, which the system does not have",
    ))
}
