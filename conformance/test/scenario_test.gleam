//// A scenario as a backend's test suite runs it: named after its
//// function, and as an EUnit test named after the scenario and the
//// backend, so a failure says which promise broke on which backend.

import canton_conformance/rig.{type Rig}
import canton_conformance/scenario
import gleam/string

fn fails(_rig: Rig) -> Nil {
  panic as "the promise is broken"
}

fn runs_on_memory(rig: Rig) -> Int {
  assert rig.name(rig) == "memory"
  1
}

pub fn a_scenario_is_named_after_its_function_test() {
  let fails = scenario.of(fails)
  assert scenario.name(fails) == "fails"
  assert scenario.module(fails) == "scenario_test"
}

pub fn an_anonymous_function_is_no_scenario_test() {
  let assert Error(reason) = rescue(fn() { scenario.of(fn(_rig) { Nil }) })
  assert string.contains(reason, "a scenario is a named function")
}

pub fn a_test_is_named_after_its_scenario_and_backend_test() {
  let test_ = scenario.as_test(scenario.of(fails), on: rig.memory())
  assert location(test_) == #("scenario_test", "fails on memory", 1)
}

pub fn a_test_runs_its_scenario_on_the_rig_test() {
  let passes = scenario.as_test(scenario.of(runs_on_memory), on: rig.memory())
  assert run(passes) == Ok(Nil)
  let fails = scenario.as_test(scenario.of(fails), on: rig.memory())
  let assert Error(reason) = run(fails)
  assert string.contains(reason, "the promise is broken")
}

@external(erlang, "scenario_test_ffi", "location")
fn location(test_: scenario.Test) -> #(String, String, Int)

@external(erlang, "scenario_test_ffi", "run")
fn run(test_: scenario.Test) -> Result(Nil, String)

@external(erlang, "scenario_test_ffi", "rescue")
fn rescue(body: fn() -> a) -> Result(a, String)
