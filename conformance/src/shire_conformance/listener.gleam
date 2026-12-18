//// A state machine that only listens: no inbox, no `decide`, no answer. It
//// hears what it hears, and nothing can be sent to it: `send` needs a command
//// and its command type has no value, `tell` and `ask` need an inbox and it
//// has none, and a tell of an inbox built with its name is a tell of an inbox
//// the system does not have. A line that reaches it as a command anyway, or
//// its own settling of an inbox built with its name, is a turn that cannot
//// run: `Crashed`, and nothing is written.

import gleam/list
import gleam/time/timestamp
import shire.{Applied, Crashed, NotWritten, Reaction}
import shire/contract
import shire/memory
import shire/storage.{type Storage}
import shire/system.{Edge, Retrying}
import shire/work.{Deliver}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/codecs
import shire_conformance/support/ledger
import shire_conformance/support/listing
import shire_conformance/support/origin
import shire_conformance/support/reads
import shire_conformance/support/tabs

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_listener_hears_and_is_read),
    scenario.of(a_tell_of_an_inbox_with_a_listeners_name_is_of_no_inbox),
    scenario.of(a_listener_that_settles_an_inbox_with_its_name_crashes),
    scenario.of(a_tell_written_before_its_reader_became_a_listener_crashes),
  ]
}

/// A listener that sums what the tabs added, per tab.
fn summing(
  storage: Storage(Int, shire.NoCommand, Int),
) -> shire.Defined(Int, Int, shire.NoCommand, shire.NoTimer, Nil, Nil) {
  shire.state_machine(
    named: contract.name("sums"),
    storage:,
    evolve: fn(sum, amount) { sum + amount },
  )
  |> shire.hears(
    [
      shire.on_fact(
        tabs.added("tabs"),
        from: shire.FromBeginning,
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
        from: shire.FromBeginning,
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

/// The one piece of pending work `reader` reads.
fn delivery_to(
  system: system.System(origin.Origin),
  reader: String,
) -> work.Work {
  let assert [work] =
    listing.pending(system)
    |> list.filter(fn(work) {
      case work {
        Deliver(of, _) -> of == contract.name(reader)
        _ -> False
      }
    })
  work
}

fn a_listener_that_settles_an_inbox_with_its_name_crashes(rig: Rig) {
  // An inbox built with the listener's name, keyed to the partition it
  // hears in.
  let own =
    contract.inbox(
      of: contract.name("sums"),
      commands: codecs.text(),
      key: contract.partition,
    )
  let settling =
    shire.state_machine(
      named: contract.name("sums"),
      storage: rig.storage(rig, fn(_) { 0 }),
      evolve: fn(sum, amount) { sum + amount },
    )
    |> shire.hears(
      [
        shire.on_fact(
          tabs.added("tabs"),
          from: shire.FromBeginning,
          as_heard: fn(heard) {
            let #(tab, amount) = heard.fact
            [#(contract.partition(tab), amount)]
          },
        ),
      ],
      react: fn(_sum, _at, amount: Int) {
        Reaction([amount], [shire.settle(own, "t1")])
      },
    )
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let #(plan, _) =
    system.add(plan, ledger.definition(rig.storage(rig, fn(_) { [] })))
  let #(plan, sums) = system.add(plan, settling)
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
  let assert Retrying(why, _) =
    listing.perform(started, delivery_to(started, "sums"))
  assert why == work.NotWritten(Crashed("the state machine accepts no command"))
  assert reads.state(sums, contract.partition("t1")) == Ok(0)
}

fn a_tell_written_before_its_reader_became_a_listener_crashes(rig: Rig) {
  let backend =
    rig.backend(rig, memory.clock(at: timestamp.from_unix_seconds(0)))
  let tabs_definition = fn() {
    tabs.definition("tabs", rig.storage(rig, fn(_) { tabs.initial() }))
  }
  // Before: sums has an inbox, and a tab tells it.
  let #(plan, tabs_handle) =
    system.plan(origins: origin.codec()) |> system.add(tabs_definition())
  let #(plan, _) =
    system.add(plan, ledger.named("sums", rig.storage(rig, fn(_) { [] })))
  let assert Ok(before) = system.start(plan, on: backend)
  let assert Ok(tabs) = system.get(before, tabs_handle)
  assert system.send(
      tabs,
      contract.id("c"),
      origin.a_test(),
      tabs.Copy("t1", "sums", "entry"),
    )
    == Applied(Nil)
  // After: sums only listens, and the tell is still there.
  let #(plan, _) =
    system.plan(origins: origin.codec()) |> system.add(tabs_definition())
  let #(plan, sums) = system.add(plan, summing(rig.storage(rig, fn(_) { 0 })))
  let assert Ok(after) = system.start(plan, on: backend)
  let assert Ok(sums) = system.get(after, sums)
  let assert Retrying(why, _) =
    listing.perform(after, delivery_to(after, "sums"))
  assert why == work.NotWritten(Crashed("the state machine accepts no command"))
  assert reads.state(sums, contract.partition("t1")) == Ok(0)
}
