//// That a simulated run is fixed by its seed: the same seed gives the
//// same run, step for step and fault for fault, and a failed run replays
//// exactly, from its trace alone.

import canton/backend.{type Backend}
import canton/memory
import canton/simulation.{type Scenario}
import canton/simulation_test
import canton/system
import canton/workflow.{Resting}
import canton_conformance/support/checkout
import canton_conformance/support/origin.{type Origin}
import canton_conformance/support/reads
import gleam/erlang/process
import gleam/list
import gleam/string

fn run(build: fn(Backend) -> Scenario(Origin), seed: Int) {
  simulation.run(build, seed:, faults: simulation.every_fault(), budget: 4000)
}

pub fn the_same_seed_gives_the_same_run_test() {
  list.each(
    [
      simulation_test.projection_build,
      simulation_test.checkout_build,
      simulation_test.approval_build,
      simulation_test.chain_build,
      simulation_test.hot_build,
    ],
    fn(build) {
      list.each([1, 7, 42], fn(seed) {
        let assert Ok(first) = run(build, seed)
        let assert Ok(second) = run(build, seed)
        assert string.inspect(first) == string.inspect(second)
        assert first.trace != []
      })
    },
  )
}

pub fn different_seeds_give_different_runs_test() {
  let assert Ok(one) = run(simulation_test.checkout_build, 1)
  let assert Ok(other) = run(simulation_test.checkout_build, 2)
  assert one.trace != other.trace
}

pub fn every_fault_is_injected_and_none_without_faults_test() {
  let injected =
    list.map(seeds(1, 20), fn(seed) {
      let assert Ok(passed) = run(simulation_test.hot_build, seed)
      passed.injected
    })
  assert list.fold(injected, 0, fn(sum, one) { sum + one }) > 20
  list.each(seeds(1, 5), fn(seed) {
    let assert Ok(passed) =
      simulation.run(
        simulation_test.hot_build,
        seed:,
        faults: simulation.no_faults(),
        budget: 4000,
      )
    assert passed.injected == 0
    assert list.all(passed.trace, fn(step) { step.injected == [] })
  })
}

/// The checkout, with an invariant that does not hold: no order is ever
/// paid. Most seeds find a payment soon.
fn never_paid(backend: Backend) -> Scenario(Origin) {
  let #(scenario, out) = simulation_test.checkout_scenario(backend)
  simulation.always(
    scenario,
    system.invariant(
      named: "no order is ever paid",
      over: system.view(of: out, by: reads.state),
      check: fn(runs) {
        list.filter_map(runs, fn(one) {
          case one.1 {
            workflow.Run(checkout.Paid(_), Resting) -> Ok("paid")
            _ -> Error(Nil)
          }
        })
      },
    ),
  )
}

pub fn a_failed_run_replays_exactly_test() {
  let assert Error(failed) =
    simulation.check(
      never_paid,
      seeds: seeds(1, 50),
      faults: simulation.every_fault(),
      budget: 4000,
    )
  assert failed.problems != []
  assert string.contains(simulation.describe(failed), "seed: ")
  // Run again by its seed, and replayed from its trace, it fails the same.
  assert run(never_paid, failed.seed) == Error(failed)
  assert simulation.replay(never_paid, failed) == Error(failed)
  // Shrunk, it still fails, and replays as it is.
  let smaller = simulation.shrink(never_paid, failed)
  assert list.length(smaller.trace) <= list.length(failed.trace)
  assert simulation.replay(never_paid, smaller) == Error(smaller)
}

/// A run on another backend than memory fails, replays and shrinks on the
/// backend it ran on: the failure carries it.
pub fn a_failed_run_replays_on_the_backend_it_ran_on_test() {
  let made = process.new_subject()
  let make = fn(clock) {
    process.send(made, Nil)
    memory.backend(clock)
  }
  let assert Ok(failed) =
    list.find_map(seeds(1, 50), fn(seed) {
      case
        simulation.run_on(
          never_paid,
          on: make,
          seed:,
          faults: simulation.every_fault(),
          budget: 4000,
        )
      {
        Error(failed) -> Ok(failed)
        Ok(_) -> Error(Nil)
      }
    })
  let made_since = fn() { drained(made, 0) }
  let _ = made_since()
  assert simulation.replay(never_paid, failed) == Error(failed)
  assert made_since() == 1
  let _ = simulation.shrink(never_paid, failed)
  assert made_since() > 0
}

/// How many messages `subject` holds, taken.
fn drained(subject: process.Subject(Nil), count: Int) -> Int {
  case process.receive(subject, 0) {
    Ok(Nil) -> drained(subject, count + 1)
    Error(Nil) -> count
  }
}

/// The seeds from `from` to `to`, both included.
fn seeds(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..seeds(from + 1, to)]
  }
}
