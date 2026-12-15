//// The reference flow under the simulation, with every fault on. The
//// default run takes a few seeds; `CANTON_FLOW_SEEDS=5000 gleam test`
//// runs more, and says how fast.

import canton/simulation
import flow/scenario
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

@external(erlang, "canton_test_ffi", "getenv")
fn getenv(name: String) -> Result(String, Nil)

@external(erlang, "flow_ffi", "monotonic_us")
fn monotonic_us() -> Int
