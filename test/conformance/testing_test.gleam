//// The storage check: a storage conforms when, after each command, `load`
//// of the whole partition is the fold of `evolve`, and each command
//// decides on what `load` gave for it as it decides on that fold.

import canton
import canton/contract
import canton/memory
import canton/storage.{type Storage, Storage}
import canton/testing.{DecidesOtherwise, StateDiffers}
import conformance/support/tabs.{type Change, type Command, type Tab, Tab}
import gleam/list
import gleam/time/timestamp
import rig

fn commands() -> List(Command) {
  [
    tabs.Open("t1"),
    tabs.Add("t1", 5),
    tabs.Add("t1", -1),
    tabs.Close("t1"),
    tabs.Add("t1", 3),
    tabs.Open("t1"),
    tabs.Add("t1", 2),
  ]
}

pub fn conforms(
  storage: Storage(Tab, Command, Change),
  backend,
  context: String,
) {
  testing.storage_conforms(
    storage:,
    decide: tabs.decide,
    evolve: tabs.evolve,
    initial: tabs.initial(),
    commands: commands(),
    on: backend,
    context: contract.name(context),
    partition: contract.partition("t1"),
  )
}

fn clock() {
  memory.clock(at: timestamp.from_unix_seconds(0))
}

/// A storage whose save leaves out every `Closed`.
fn forgets_closing(
  inner: Storage(Tab, Command, Change),
) -> Storage(Tab, Command, Change) {
  Storage(..inner, save: fn(turn, changed: storage.Changed(Tab, Change)) {
    let changes = list.filter(changed.changes, fn(c) { c != tabs.Closed })
    inner.save(
      turn,
      storage.Changed(
        ..changed,
        changes:,
        after: list.fold(changes, changed.before, tabs.evolve),
      ),
    )
  })
}

/// A storage whose load for a command gives the initial state.
fn loads_too_little(
  inner: Storage(Tab, Command, Change),
) -> Storage(Tab, Command, Change) {
  Storage(..inner, load: fn(turn, need) {
    case need {
      storage.For(_) -> Ok(tabs.initial())
      storage.Whole -> inner.load(turn, need)
    }
  })
}

pub fn the_rigs_own_storage_conforms_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, clock())
  let storage = rig.storage(rig, fn(_) { tabs.initial() })
  assert conforms(storage, backend, "tabs") == Ok(Nil)
}

pub fn a_storage_that_forgets_a_change_is_caught_where_it_forgets_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, clock())
  let storage = forgets_closing(rig.storage(rig, fn(_) { tabs.initial() }))
  assert conforms(storage, backend, "tabs")
    == Error(StateDiffers(
      after: 4,
      loaded: Tab(open: True, total: 5),
      expected: Tab(open: False, total: 5),
    ))
}

pub fn a_storage_that_loads_too_little_for_a_command_is_caught_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, clock())
  let storage = loads_too_little(rig.storage(rig, fn(_) { tabs.initial() }))
  let assert Error(DecidesOtherwise(
    at: 2,
    command: tabs.Add("t1", 5),
    loaded: canton.Refuse(tabs.NotOpen),
    expected: canton.Accept([tabs.Added(5)], _),
  )) = conforms(storage, backend, "tabs")
}
