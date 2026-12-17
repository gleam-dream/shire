//// The simulation's chain, on any backend: a tells b, b announces, c
//// hears and tells a back, a bounded number of times. Its run on a rig
//// makes the very choices its run on the memory backend makes.

import canton/simulation
import canton_conformance/rig.{type Rig}
import canton_conformance/scenario
import canton_conformance/support/simulated.{budget, chain_on}

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_scenario_runs_the_same_on_every_backend),
  ]
}

/// The scenarios are the backend's to keep: the chain, run on the rig on
/// the run's manual clock, makes the very choices it makes on the memory
/// backend and ends as it does, in order and out of it.
fn a_scenario_runs_the_same_on_every_backend(rig: Rig) {
  let on_memory =
    simulation.run(
      chain_on(rig.memory()),
      seed: 7,
      faults: simulation.no_faults(),
      budget:,
    )
  let on_rig =
    simulation.run_on(
      chain_on(rig),
      on: fn(clock) { rig.backend(rig, clock) },
      seed: 7,
      faults: simulation.no_faults(),
      budget:,
    )
  let assert Ok(on_memory) = on_memory
  let assert Ok(on_rig) = on_rig
  assert on_rig.trace == on_memory.trace
  assert on_rig.steps == on_memory.steps
}
