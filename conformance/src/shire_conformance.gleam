//// The scenarios every backend of shire runs, and their run on a
//// backend's rig. A backend's test suite proves the backend with one
//// generator of EUnit tests:
////
//// ```gleam
//// import shire_conformance
////
//// pub fn my_backend_test_() {
////   shire_conformance.tests(on: my_rig())
//// }
//// ```
////
//// Each scenario is a test of its own, named after the scenario and the
//// backend. shire runs them all on memory, in this package's own tests.

import gleam/list
import shire_conformance/acceptance/act as acceptance_act
import shire_conformance/acceptance/delivery as acceptance_delivery
import shire_conformance/acceptance/listener as acceptance_listener
import shire_conformance/acceptance/reconcile as acceptance_reconcile
import shire_conformance/acceptance/timer as acceptance_timer
import shire_conformance/adopting
import shire_conformance/aside
import shire_conformance/ask
import shire_conformance/call
import shire_conformance/copies
import shire_conformance/deadline
import shire_conformance/delivery
import shire_conformance/depth
import shire_conformance/disposition
import shire_conformance/document
import shire_conformance/driver
import shire_conformance/driving
import shire_conformance/hearing
import shire_conformance/kept
import shire_conformance/listener
import shire_conformance/listing
import shire_conformance/observe
import shire_conformance/origin
import shire_conformance/owe
import shire_conformance/owed_ask
import shire_conformance/plan
import shire_conformance/port
import shire_conformance/property
import shire_conformance/reconcile
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario.{type Scenario, type Test}
import shire_conformance/simulated
import shire_conformance/snapshot
import shire_conformance/stepping_property
import shire_conformance/tell
import shire_conformance/testing
import shire_conformance/timer
import shire_conformance/turn
import shire_conformance/upgrade
import shire_conformance/workflow_answer
import shire_conformance/workflow_model
import shire_conformance/workflow_rest
import shire_conformance/workflow_system
import shire_conformance/workflow_timers

/// Every scenario, module by module.
pub fn scenarios() -> List(Scenario) {
  list.flatten([
    acceptance_act.scenarios(),
    acceptance_delivery.scenarios(),
    acceptance_listener.scenarios(),
    acceptance_reconcile.scenarios(),
    acceptance_timer.scenarios(),
    adopting.scenarios(),
    aside.scenarios(),
    ask.scenarios(),
    call.scenarios(),
    copies.scenarios(),
    deadline.scenarios(),
    delivery.scenarios(),
    depth.scenarios(),
    disposition.scenarios(),
    document.scenarios(),
    driver.scenarios(),
    driving.scenarios(),
    hearing.scenarios(),
    kept.scenarios(),
    listener.scenarios(),
    listing.scenarios(),
    observe.scenarios(),
    origin.scenarios(),
    owe.scenarios(),
    owed_ask.scenarios(),
    plan.scenarios(),
    port.scenarios(),
    property.scenarios(),
    reconcile.scenarios(),
    simulated.scenarios(),
    snapshot.scenarios(),
    stepping_property.scenarios(),
    tell.scenarios(),
    testing.scenarios(),
    timer.scenarios(),
    turn.scenarios(),
    upgrade.scenarios(),
    workflow_answer.scenarios(),
    workflow_model.scenarios(),
    workflow_rest.scenarios(),
    workflow_system.scenarios(),
    workflow_timers.scenarios(),
  ])
}

/// Every scenario on `rig`, each as an EUnit test of its own.
pub fn tests(on rig: Rig) -> List(Test) {
  list.map(scenarios(), scenario.as_test(_, on: rig))
}
