//// Test support: reading views of several state machines side by side, by
//// partition. A view lists only the partitions a turn wrote, so two
//// views need not list the same ones.

import gleam/list
import gleam/result
import gleam/string
import shire/contract.{type Partition}

/// What `read` holds at the partition `key`, or `default` where no turn
/// wrote it.
pub fn at(read: List(#(Partition, a)), key: String, default: a) -> a {
  list.key_find(read, contract.partition(key)) |> result.unwrap(default)
}

/// The partition keys of a view's read.
pub fn keys(read: List(#(Partition, a))) -> List(String) {
  list.map(read, fn(one) { contract.partition_text(one.0) })
}

/// Every key of the lists given, once each, in order.
pub fn union(keys: List(List(String))) -> List(String) {
  list.flatten(keys) |> list.unique |> list.sort(string.compare)
}
