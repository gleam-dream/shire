//// The reference flow under the simulation, with every fault on. The
//// default run takes a few seeds; `CANTON_FLOW_SEEDS=5000 gleam test`
//// runs more, and says how fast.

import canton/simulation
import canton_conformance/flow/scenario
import gleam/int
import gleam/io
import gleam/list
import gleam/result

fn seeds() -> Int {
  getenv("CANTON_FLOW_SEEDS") |> result.try(int.parse) |> result.unwrap(8)
}

pub fn the_flow_holds_under_every_fault_test() {
  let seeds = seeds()
  let began = monotonic_us()
  let failed = scenario.run(1, seeds)
  let took = int.max(monotonic_us() - began, 1)
  case getenv("CANTON_FLOW_SEEDS") {
    Ok(_) ->
      io.println(
        "\nflow: "
        <> int.to_string(seeds)
        <> " seeds in "
        <> int.to_string(took / 1000)
        <> " ms, "
        <> int.to_string(list.length(failed))
        <> " failed",
      )
    Error(Nil) -> Nil
  }
  case failed {
    [] -> Nil
    [first, ..] -> panic as simulation.describe(first)
  }
}

/// Seeds where the copy whose writes fail was offered work, its lease
/// lapsed, and another copy was offered the work before the first listed
/// it again: the work was never held back from the others.
pub fn work_offered_to_another_copy_is_not_held_back_test() {
  let failed =
    list.flat_map([667, 1327, 1582, 1782], fn(seed) { scenario.run(seed, 1) })
  case failed {
    [] -> Nil
    [first, ..] -> panic as simulation.describe(first)
  }
}

@external(erlang, "support_ffi", "getenv")
fn getenv(name: String) -> Result(String, Nil)

@external(erlang, "support_ffi", "monotonic_microseconds")
fn monotonic_us() -> Int
