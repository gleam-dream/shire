//// The model check of a workflow's timers (`support/timer_model`) on
//// each backend, over a number of seeds: any backend but memory runs
//// fewer, as each step costs real round trips; the test of this package
//// runs many more on memory.

import canton/memory
import canton_conformance/rig.{type Rig}
import canton_conformance/scenario
import canton_conformance/support/random
import canton_conformance/support/timer_model
import gleam/list

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [scenario.of(the_timers_are_always_the_deadlines_less_those_fired)]
}

fn the_timers_are_always_the_deadlines_less_those_fired(rig: Rig) {
  let seeds = case rig.name(rig) == memory.kind {
    True -> 40
    False -> 6
  }
  list.each(random.numbers(1, seeds), timer_model.check(rig, _))
}
