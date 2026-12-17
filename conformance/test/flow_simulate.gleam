//// The reference flow's simulation scenario over many seeds, every fault
//// on (`NOFAULTS=1`: none), with how the orders ended across the runs.
//// Not a test:
////
////     FIRST=1 SEEDS=1000 gleam run -m flow_simulate
////
//// Batches with different FIRST run side by side in separate shells.

import canton/simulation
import canton_conformance/flow/scenario
import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/string

pub fn main() {
  let first = getenv("FIRST") |> result.try(int.parse) |> result.unwrap(1)
  let n = getenv("SEEDS") |> result.try(int.parse) |> result.unwrap(40)
  let failed = case getenv("NOFAULTS") {
    Ok(_) -> scenario.run_with(first, n, simulation.no_faults())
    Error(_) -> scenario.run(first, n)
  }
  io.println(
    "seeds "
    <> int.to_string(first)
    <> ".."
    <> int.to_string(first + n - 1)
    <> " failed "
    <> int.to_string(list.length(failed)),
  )
  io.println(string.inspect(scenario.outcomes()))
  list.each(failed, fn(f) {
    io.println(simulation.describe(f))
    io.println(string.inspect(f.problems))
  })
}

@external(erlang, "support_ffi", "getenv")
fn getenv(name: String) -> Result(String, Nil)
