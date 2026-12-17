//// A scenario: one promise every backend keeps, as a named function of
//// the rig it runs on. Its name is its function's, read off the function
//// itself, so a scenario cannot be listed under a name it does not have.

import canton_conformance/rig.{type Rig}
import gleam/string

/// A scenario, named after its function and that function's module.
pub opaque type Scenario {
  Scenario(module: String, name: String, run: fn(Rig) -> Nil)
}

/// The scenario `run` is: a function of its module, named, not an
/// anonymous one (which panics: it would have no name to report).
pub fn of(run: fn(Rig) -> a) -> Scenario {
  case function_of(run) {
    Ok(#(module, name)) ->
      Scenario(module: string.replace(module, "@", "/"), name:, run: fn(rig) {
        run(rig)
        Nil
      })
    Error(Nil) ->
      panic as "a scenario is a named function of its module, not an anonymous one"
  }
}

/// The module of the scenario's function, as Gleam names it.
pub fn module(scenario: Scenario) -> String {
  scenario.module
}

/// The name of the scenario's function.
pub fn name(scenario: Scenario) -> String {
  scenario.name
}

/// A test as EUnit runs it.
pub type Test

/// The scenario on `rig`, as an EUnit test that names, as where it is,
/// the scenario's module, and the scenario and the rig: what gleeunit
/// prints for a failure.
pub fn as_test(scenario: Scenario, on rig: Rig) -> Test {
  eunit_test(scenario.module, scenario.name <> " on " <> rig.name(rig), fn() {
    scenario.run(rig)
  })
}

@external(erlang, "canton_conformance_ffi", "function_of")
fn function_of(run: fn(Rig) -> a) -> Result(#(String, String), Nil)

@external(erlang, "canton_conformance_ffi", "eunit_test")
fn eunit_test(module: String, name: String, run: fn() -> Nil) -> Test
