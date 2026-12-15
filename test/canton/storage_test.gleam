import canton/contract
import canton/storage
import gleam/dynamic

pub fn a_turn_names_its_partition_test() {
  let turn =
    storage.open(
      context: contract.name("tabs"),
      partition: contract.partition("t1"),
      native: dynamic.nil(),
      writable: True,
    )
  assert storage.partition(turn) == contract.partition("t1")
  assert storage.context(turn) == contract.name("tabs")
  assert storage.writable(turn)
}
