//// The scenarios every backend of canton runs, and their run on a
//// backend's rig. A backend's test suite proves the backend with one
//// generator of EUnit tests:
////
//// ```gleam
//// import canton_conformance
////
//// pub fn my_backend_test_() {
////   canton_conformance.tests(on: my_rig())
//// }
//// ```
////
//// Each scenario is a test of its own, named after the scenario and the
//// backend. canton runs them all on memory, in this package's own tests.

import canton_conformance/rig.{type Rig}
import canton_conformance/scenario.{type Scenario, type Test}
import gleam/list

/// Every scenario, module by module.
pub fn scenarios() -> List(Scenario) {
  list.flatten([])
}

/// Every scenario on `rig`, each as an EUnit test of its own.
pub fn tests(on rig: Rig) -> List(Test) {
  list.map(scenarios(), scenario.as_test(_, on: rig))
}
