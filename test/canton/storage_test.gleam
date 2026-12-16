import canton/contract
import canton/storage
import gleam/dynamic

pub fn a_turn_names_its_partition_test() {
  let turn =
    storage.open(partition: contract.partition("t1"), native: dynamic.nil())
  assert storage.partition(turn) == contract.partition("t1")
}
