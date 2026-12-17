import canton/contract
import canton/storage
import gleam/dynamic
import gleam/erlang/process
import gleam/option.{None}

pub fn a_turn_names_its_partition_test() {
  let turn =
    storage.open(
      partition: contract.partition("t1"),
      native: dynamic.nil(),
      document: storage.Document(
        read: fn() { Ok(None) },
        writable: False,
        write: fn(_) { Ok(Nil) },
      ),
    )
  assert storage.partition(turn) == contract.partition("t1")
}

pub fn a_storage_that_writes_loads_nothing_and_writes_each_turns_changes_test() {
  let written = process.new_subject()
  let projection =
    storage.writes(runs_on: storage.any_backend, write: fn(turn, changes) {
      process.send(written, #(storage.partition(turn), changes))
      Ok(Nil)
    })
  let turn =
    storage.open(
      partition: contract.partition("t1"),
      native: dynamic.nil(),
      document: storage.Document(
        read: fn() { Ok(None) },
        writable: True,
        write: fn(_) { Ok(Nil) },
      ),
    )
  assert projection.load(turn, storage.Whole) == Ok(Nil)
  let assert Ok(Nil) =
    projection.save(
      turn,
      storage.Changed(before: Nil, changes: [1, 2], after: Nil),
    )
  assert process.receive(written, 0) == Ok(#(contract.partition("t1"), [1, 2]))
}
