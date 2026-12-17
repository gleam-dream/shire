//// The reference flow as a simulation scenario: limits, seven orders that
//// race for credit and numbers, one above the policy, a limit lowered and
//// a method declined and honoured mid-way, a person who approves, retries
//// and asks again; with the flow's business invariants checked after
//// every step (those that hold mid-flight) and at the end (all of them).

import canton/backend.{type Backend}
import canton/contract
import canton/memory
import canton/simulation.{type Scenario}
import canton/system
import canton/workflow
import canton_conformance/flow/app
import canton_conformance/flow/credit
import canton_conformance/flow/invariants
import canton_conformance/flow/order
import canton_conformance/flow/payment
import canton_conformance/flow/state
import canton_conformance/rig
import canton_conformance/support/flows
import canton_conformance/support/origin.{type Origin}
import gleam/int
import gleam/list
import gleam/string
import gleam/time/duration

pub const orders = [
  #("o1", "cu1", 50),
  #("o2", "cu1", 150),
  #("o3", "cu2", 60),
  #("o4", "cu2", 60),
  #("o5", "cu1", 80),
  #("o6", "cu2", 30),
  #("o7", "cu1", 20),
]

pub const customers = ["cu1", "cu2"]

pub fn build(backend: Backend) -> Scenario(Origin) {
  let tag = "sim" <> int.to_string(state.unique())
  // Holds last three days: the scheduler moves the clock by up to two
  // days at a time, and holds of half an hour would lapse nearly every
  // order before its verdict.
  let #(plan, handles) =
    app.plan_holding(rig.memory(), tag, True, duration.hours(72))
  // The clock is the run's own; the app's is not used.
  let s =
    app.start(
      tag,
      rig.memory(),
      memory.clock(at: app.t0()),
      backend,
      plan,
      handles,
    )
  let keys = list.map(orders, fn(o) { o.0 })
  let open = fn(o: #(String, String, Int)) {
    simulation.send(
      s.orders,
      "open:" <> o.0,
      origin.a_test(),
      order.Open(o.0, "A", o.1, o.2, 24 * 60),
    )
  }
  let script =
    list.flatten([
      [
        simulation.send(
          s.credit,
          "limit:cu1",
          origin.a_test(),
          credit.SetLimit("cu1", 300),
        ),
        simulation.send(
          s.credit,
          "limit:cu2",
          origin.a_test(),
          credit.SetLimit("cu2", 100),
        ),
      ],
      list.map(list.take(orders, 4), open),
      [simulation.advance(by: duration.seconds(30))],
      list.map(list.drop(orders, 4), open),
      [
        simulation.send(
          s.credit,
          "lower:cu1",
          origin.a_test(),
          credit.SetLimit("cu1", 250),
        ),
        simulation.send(
          s.payment,
          "decline:cu2",
          origin.a_test(),
          payment.DeclineMethod("cu2"),
        ),
        simulation.advance(by: duration.minutes(1)),
        simulation.send(
          s.payment,
          "honour:cu2",
          origin.a_test(),
          payment.HonourMethod("cu2"),
        ),
      ],
      // A person comes by every five minutes, three times, and answers whatever
      // wait an order is at; a word that does not fit is refused, and
      // they take it as final. (An insisting person never comes to rest
      // here: an order waiting on a person keeps a deadline armed, so the
      // clock always has somewhere to go.)
      list.flat_map([1, 2, 3], fn(visit) {
        let at = "@" <> int.to_string(visit)
        [
          simulation.advance(by: duration.minutes(5)),
          simulation.send(
            s.orders,
            "decline:o7" <> at,
            origin.a_test(),
            order.Decline("o7", "bia", "wrong customer"),
          ),
          simulation.send(
            s.orders,
            "approve:o2" <> at,
            origin.a_test(),
            order.ApproveAnyway("o2", "ana"),
          ),
          ..list.flat_map(keys, fn(key) {
            [
              simulation.send(
                s.orders,
                "retry:" <> key <> at,
                origin.a_test(),
                order.Resolve(key, visit, case key {
                  // One order a person gives up rather than retries.
                  "o3" -> order.Abandon("ana", "given up")
                  _ -> order.Retry("ana")
                }),
              ),
              simulation.send(
                s.orders,
                "again:" <> key <> at,
                origin.a_test(),
                order.AnswerIssue(key, visit, order.AskAgain("ana")),
              ),
            ]
          })
        ]
      }),
      [simulation.retry_parked()],
    ])
  let scope = app.scope(s)
  let runs = invariants.runs(scope)
  simulation.scenario(s.system, script)
  |> simulation.always(invariants.credit_within_limit(scope))
  |> simulation.always(invariants.issued_number_is_its_hold(scope))
  |> simulation.always(invariants.confirmed_never_undone(scope))
  |> simulation.always(invariants.issued_once_outside(scope))
  |> simulation.always(workflow.awake(of: s.orders))
  |> simulation.always(flows.rests_unarmed(s.orders))
  |> simulation.between_steps(
    named: "an order done stays as it is done",
    over: runs,
    check: flows.final_once(fn(state) {
      case state {
        order.Done(_) -> True
        _ -> False
      }
    }),
  )
  |> list.fold(invariants.all(scope, settled: True), _, simulation.finally)
  |> simulation.finally(tally(runs))
  // A wait with a person renews its deadline until the person's word, so
  // its order still owes the answer to its open. Anything else still owed
  // once every deadline passed is stuck, and fails the run.
  |> simulation.expect_owed(fn(owed) {
    owed.context == contract.name("orders")
    && case system.read(s.orders, owed.partition) {
      Ok(read) -> with_a_person(read.state)
      Error(_) -> False
    }
  })
}

/// Whether a run waits on a person's word.
fn with_a_person(run: workflow.Run(order.State, order.Timer)) -> Bool {
  case run.standing, run.state {
    workflow.Waiting(_), order.Approving(..)
    | workflow.Waiting(_), order.Resolving(..)
    | workflow.Waiting(_), order.Unsure(..)
    | workflow.Waiting(_), order.IssueRefusedWait(..)
    -> True
    _, _ -> False
  }
}

/// Not a check: counts how the orders ended across runs (`outcomes`), to
/// show which paths the seeds took.
fn tally(runs) {
  system.invariant(named: "tally", over: runs, check: fn(runs) {
    list.each(
      runs,
      fn(one: #(contract.Partition, workflow.Run(order.State, order.Timer))) {
        let outcome = case { one.1 }.state {
          order.Done(order.Issued(_)) -> "issued"
          order.Done(order.RefusedBy(part, _)) -> "refused by " <> part
          order.Done(order.Lapsed(why, _)) -> "lapsed: " <> why
          order.Done(order.Declined(..)) -> "declined"
          order.Done(order.Abandoned(..)) -> "abandoned"
          order.Approving(..) -> "with a person: approval"
          order.Resolving(..) -> "with a person: refused confirm"
          order.Unsure(..) -> "with a person: uncertain issue"
          order.IssueRefusedWait(..) -> "with a person: refused issue"
          other -> "in flight: " <> string.inspect(other)
        }
        state.update(#("tally", outcome), 0, fn(n) { n + 1 })
        state.update(#("tally", "*"), [], fn(seen) {
          case list.contains(seen, outcome) {
            True -> seen
            False -> [outcome, ..seen]
          }
        })
      },
    )
    []
  })
}

/// How the orders ended across every run so far, by outcome.
pub fn outcomes() -> List(#(String, Int)) {
  state.get(#("tally", "*"), [])
  |> list.sort(string.compare)
  |> list.map(fn(outcome) { #(outcome, state.get(#("tally", outcome), 0)) })
}

/// Run `seeds` seeds from `first`, with every fault on: the failures.
pub fn run(first: Int, seeds: Int) -> List(simulation.Failed) {
  run_with(first, seeds, simulation.every_fault())
}

pub fn run_with(
  first: Int,
  seeds: Int,
  faults: simulation.Faults,
) -> List(simulation.Failed) {
  int.range(from: first, to: first + seeds, with: [], run: fn(failed, seed) {
    case simulation.run(build, seed:, faults:, budget: 20_000) {
      Ok(_) -> failed
      Error(failure) -> [failure, ..failed]
    }
  })
  |> list.reverse
}
