//// No scenario silently never runs. A scenario is a private function of
//// its module, listed in that module's `scenarios`: one left out of the
//// list is a function never used, which the build refuses as a warning.
//// What the build cannot see is checked here: every module that holds
//// scenarios exports its list and nothing else (so no scenario hides as
//// a public function outside it), and every such list is in the run.

import canton_conformance
import canton_conformance/scenario
import gleam/list
import gleam/set
import gleam/string

/// The modules of this package that hold scenarios: all but the runner,
/// the rig, the scenario, the fixtures (`support/`) and the reference
/// flow (`flow/`).
fn scenario_modules() -> List(String) {
  modules()
  |> list.filter(fn(module) {
    string.starts_with(module, "canton_conformance/")
    && module != "canton_conformance/rig"
    && module != "canton_conformance/scenario"
    && !string.starts_with(module, "canton_conformance/support/")
    && !string.starts_with(module, "canton_conformance/flow/")
  })
}

pub fn every_module_of_scenarios_is_in_the_run_test() {
  let run =
    canton_conformance.scenarios()
    |> list.map(scenario.module)
    |> set.from_list
  assert set.from_list(scenario_modules()) == run
}

pub fn a_module_of_scenarios_exports_its_list_alone_test() {
  let others =
    scenario_modules()
    |> list.filter(fn(module) { exports(module) != [#("scenarios", 0)] })
  assert others == []
}

pub fn no_scenario_is_in_the_run_twice_test() {
  let names =
    canton_conformance.scenarios()
    |> list.map(fn(scenario) {
      scenario.module(scenario) <> "." <> scenario.name(scenario)
    })
  assert list.unique(names) == names
}

/// The modules of this package, as Gleam names them, from its sources.
@external(erlang, "registration_test_ffi", "modules")
fn modules() -> List(String)

/// The functions a module exports, by name and arity, but `module_info`.
@external(erlang, "registration_test_ffi", "exports")
fn exports(module: String) -> List(#(String, Int))
