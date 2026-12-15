//// The storage check: a storage conforms when, after each command, `load`
//// of the whole partition is the fold of `evolve`, and each command
//// decides on what `load` gave for it as it decides on that fold.

import canton
import canton/contract
import canton/memory
import canton/postgres
import canton/storage.{type Storage, Storage}
import canton/testing.{DecidesOtherwise, StateDiffers}
import gleam/list
import gleam/time/timestamp
import support/rig
import support/split_tab
import support/tabs.{type Change, type Command, type Tab, Tab}

fn commands() -> List(Command) {
  [
    tabs.Open("t1"),
    tabs.Add("t1", 5),
    tabs.Add("t1", -1),
    tabs.Close("t1"),
    tabs.Add("t1", 3),
    tabs.Open("t1"),
    tabs.Add("t1", 2),
    tabs.Remind("t1"),
  ]
}

fn conforms(storage: Storage(Tab, Command, Change), backend, context: String) {
  testing.storage_conforms(
    storage:,
    decider: tabs.decider(),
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
  let storage = rig.storage(rig, tabs.initial())
  assert conforms(storage, backend, "tabs") == Ok(Nil)
}

pub fn a_storage_that_forgets_a_change_is_caught_where_it_forgets_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, clock())
  let storage = forgets_closing(rig.storage(rig, tabs.initial()))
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
  let storage = loads_too_little(rig.storage(rig, tabs.initial()))
  let assert Error(DecidesOtherwise(
    at: 2,
    command: tabs.Add("t1", 5),
    loaded: canton.Defer(_),
    expected: canton.Accept([tabs.Added(5)], _),
  )) = conforms(storage, backend, "tabs")
}

pub fn an_authors_two_table_storage_conforms_and_its_flaw_is_caught_test() {
  use pool <- rig.on_postgres()
  let schema = rig.fresh_schema("tabs")
  let assert Ok(Nil) = postgres.install(pool, schema)
  split_tab.install(pool, schema)
  let assert Ok(backend) =
    postgres.backend(
      [postgres.store(contract.name("tabs"), pool, schema)],
      fn() { timestamp.from_unix_seconds(0) },
    )
  assert conforms(
      split_tab.storage(schema, forgets_closing: False),
      backend,
      "tabs",
    )
    == Ok(Nil)
  // Again, on another partition's worth of tables, with the flaw.
  let schema = rig.fresh_schema("tabs")
  let assert Ok(Nil) = postgres.install(pool, schema)
  split_tab.install(pool, schema)
  let assert Ok(backend) =
    postgres.backend(
      [postgres.store(contract.name("tabs"), pool, schema)],
      fn() { timestamp.from_unix_seconds(0) },
    )
  assert conforms(
      split_tab.storage(schema, forgets_closing: True),
      backend,
      "tabs",
    )
    == Error(StateDiffers(
      after: 4,
      loaded: Tab(open: True, total: 5),
      expected: Tab(open: False, total: 5),
    ))
}
