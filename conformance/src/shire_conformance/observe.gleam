//// The one telemetry hook: every direct command's turn and every piece of
//// work performed is told to it as it happens, and a hook that crashes
//// changes nothing.

import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/time/timestamp
import shire.{Applied, Refused}
import shire/contract
import shire/memory
import shire/system.{type Event, Parked, Performed, Sent, Settled}
import shire/work.{Deliver, SetAside}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/ledger
import shire_conformance/support/origin
import shire_conformance/support/picky
import shire_conformance/support/reads
import shire_conformance/support/tabs

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(each_turn_delivery_and_parking_is_observed_as_it_happens),
    scenario.of(a_hook_that_crashes_changes_nothing),
  ]
}

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

/// Tabs, the ledger they tell and a picky listener of their additions, on
/// a system told of each event by `observe`. Two additions are sent to the
/// tab `t1`, one the listener takes and one it sets aside, and the work is
/// performed until nothing is pending. What each command answered, and
/// what the listener took.
fn run(
  rig: Rig,
  observe: fn(Event) -> Nil,
) -> #(List(shire.Answer(Nil, tabs.Refusal)), List(Int)) {
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let #(plan, _) =
    system.add(plan, ledger.definition(rig.storage(rig, fn(_) { [] })))
  let #(plan, picky) =
    system.add(
      plan,
      picky.definition(
        "picky",
        tabs.added("tabs"),
        rig.storage(rig, fn(_) { picky.initial() }),
      ),
    )
  let assert Ok(started) =
    system.start_with(
      plan,
      on: rig.backend(rig, memory.clock(at: t0())),
      options: system.Options(..system.defaults(), observe:),
    )
  let assert Ok(tabs) = system.get(started, tabs)
  let assert Ok(picky) = system.get(started, picky)
  let send = fn(id, command) {
    system.send(tabs, contract.id(id), origin.a_test(), command)
  }
  let answers = [
    send("open", tabs.Open("t1")),
    send("small", tabs.Add("t1", 10)),
    send("large", tabs.Add("t1", 70)),
    send("again", tabs.Open("t1")),
  ]
  let assert Ok(_) = system.settle(started)
  let assert Ok(taken) = reads.state(picky, contract.partition("t1"))
  #(answers, taken)
}

fn drain(events: Subject(Event), seen: List(Event)) -> List(Event) {
  case process.receive(events, 0) {
    Ok(event) -> drain(events, [event, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

fn each_turn_delivery_and_parking_is_observed_as_it_happens(rig: Rig) {
  let events = process.new_subject()
  let #(answers, taken) = run(rig, fn(event) { process.send(events, event) })
  assert answers
    == [Applied(Nil), Applied(Nil), Applied(Nil), Refused(tabs.AlreadyOpen)]
  assert taken == [10]
  let seen = drain(events, [])
  // Each command sent: where its turn ran, and what it answered.
  let sent =
    list.filter_map(seen, fn(event) {
      case event {
        Sent(state_machine:, partition:, answer:, ..) ->
          Ok(#(
            contract.name_text(state_machine),
            contract.partition_text(partition),
            answer,
          ))
        _ -> Error(Nil)
      }
    })
  assert sent
    == [
      #("tabs", "t1", Applied(Nil)),
      #("tabs", "t1", Applied(Nil)),
      #("tabs", "t1", Applied(Nil)),
      #("tabs", "t1", Refused("already-open")),
    ]
  // Each delivery to the listener: one settled, one parked, set aside.
  let picky = contract.name("picky")
  let to_picky =
    list.filter_map(seen, fn(event) {
      case event {
        Performed(work: Deliver(reader:, ..), done:, ..) if reader == picky ->
          Ok(done)
        _ -> Error(Nil)
      }
    })
  let assert [Settled, Parked(SetAside(_))] = to_picky
  // And the ledger's two entries, settled.
  assert list.count(seen, fn(event) {
      case event {
        Performed(work: Deliver(reader:, ..), done: Settled, ..) ->
          reader == contract.name("ledger")
        _ -> False
      }
    })
    == 2
}

fn a_hook_that_crashes_changes_nothing(rig: Rig) {
  let quiet = run(rig, fn(_) { Nil })
  let crashing = run(rig, fn(_) { panic as "the hook crashed" })
  assert crashing == quiet
}
