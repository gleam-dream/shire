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

import canton_conformance/acceptance/act as acceptance_act
import canton_conformance/acceptance/delivery as acceptance_delivery
import canton_conformance/acceptance/listener as acceptance_listener
import canton_conformance/acceptance/reconcile as acceptance_reconcile
import canton_conformance/acceptance/timer as acceptance_timer
import canton_conformance/ask
import canton_conformance/call
import canton_conformance/copies
import canton_conformance/deadline
import canton_conformance/delivery
import canton_conformance/depth
import canton_conformance/disposition
import canton_conformance/document
import canton_conformance/driver
import canton_conformance/driving
import canton_conformance/hearing
import canton_conformance/listener
import canton_conformance/listing
import canton_conformance/observe
import canton_conformance/origin
import canton_conformance/owe
import canton_conformance/owed_ask
import canton_conformance/plan
import canton_conformance/port
import canton_conformance/property
import canton_conformance/reconcile
import canton_conformance/rig.{type Rig}
import canton_conformance/scenario.{type Scenario, type Test}
import canton_conformance/simulated
import canton_conformance/snapshot
import canton_conformance/stepping_property
import canton_conformance/tell
import canton_conformance/testing
import canton_conformance/timer
import canton_conformance/turn
import canton_conformance/upgrade
import canton_conformance/workflow_answer
import canton_conformance/workflow_model
import canton_conformance/workflow_rest
import canton_conformance/workflow_system
import canton_conformance/workflow_timers
import gleam/list

/// Every scenario, module by module.
pub fn scenarios() -> List(Scenario) {
  list.flatten([
    acceptance_act.scenarios(),
    acceptance_delivery.scenarios(),
    acceptance_listener.scenarios(),
    acceptance_reconcile.scenarios(),
    acceptance_timer.scenarios(),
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
