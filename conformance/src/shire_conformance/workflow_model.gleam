//// The model check of a workflow's timers (`support/timer_model`) on
//// each backend, over a number of seeds, each run on a system that never
//// parks work and again on one that parks it after two crashes: any backend but memory runs
//// fewer, as each step costs real round trips; the test of this package
//// runs many more on memory.

import gleam/list
import shire/memory
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/random
import shire_conformance/support/timer_model

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [scenario.of(the_timers_are_always_the_deadlines_less_those_fired)]
}

fn the_timers_are_always_the_deadlines_less_those_fired(rig: Rig) {
  let seeds = case rig.name(rig) == memory.kind {
    True -> 40
    False -> 6
  }
  list.each(random.numbers(1, seeds), fn(seed) {
    timer_model.check(rig, seed)
    timer_model.check_parking(rig, seed)
  })
}
