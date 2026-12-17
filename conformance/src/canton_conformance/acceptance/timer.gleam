//// Timers: every deadline is a timer of its own context; one fired twice
//// applies once, one fired after its wait ended changes nothing, and one
//// whose turn cannot run goes to a person.

import canton.{Applied}
import canton/backend.{type Timer}
import canton/contract
import canton/memory
import canton/system
import canton/work
import canton_conformance/flow/app.{
  type App, Credit, Issued, OnApproval, WithAPerson, clean,
}
import canton_conformance/flow/order
import canton_conformance/flow/switch
import canton_conformance/rig.{type Rig}
import canton_conformance/scenario
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/time/duration

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_timer_fired_twice_applies_once),
    scenario.of(a_timer_fired_late_changes_nothing),
    scenario.of(a_timer_whose_turn_cannot_run_goes_to_a_person),
  ]
}

/// Every timer row of a partition of a context, with its generation:
/// `system.armed` gives the signal and due time only.
fn timers(s: App, of: contract.Name, partition: String) -> List(Timer) {
  let assert Ok(contents) =
    s.backend.contents(of, Some(contract.partition(partition)))
  list.flat_map(contents, fn(one) { one.timers })
}

/// The generation of the order's own deadline.
fn deadline(s: App, id: String) -> Int {
  let late = order.timers().encode(order.Late("person"))
  let assert Ok(timer) =
    list.find(timers(s, order.name(), id), fn(t) { t.signal == late })
  timer.generation
}

/// Fire every timer instance of these partitions again, as a firing that
/// comes once more after its mark was lost: how many were offered.
fn fire_again(s: App, of: List(#(contract.Name, String))) -> Int {
  list.flat_map(of, fn(one) {
    timers(s, one.0, one.1)
    |> list.flat_map(fn(timer) {
      int.range(
        from: 1,
        to: timer.generation + 1,
        with: [],
        run: fn(acc, generation) {
          [
            work.Fire(work.TimerId(
              of: one.0,
              partition: contract.partition(one.1),
              signal: timer.signal,
              generation:,
            )),
            ..acc
          ]
        },
      )
    })
  })
  |> list.map(fn(fire) { system.perform(s.system, fire) })
  |> list.length
}

/// A person's wait (a quarter of an hour, within the holds' half hour)
/// fires, is armed again, and that firing comes once more (its mark
/// lost): nothing runs, the wait is armed again once, the order still
/// waits on the person, and their verdict issues it once.
fn a_timer_fired_twice_applies_once(rig: Rig) {
  let s = app.new(rig)
  assert app.set_limit(s, "cu", 500) == Applied(Nil)
  assert app.open_with(s, "i1", "A", "cu", 150, 15) == canton.Owed
  app.settle(s)
  let first = deadline(s, "i1")
  memory.advance(s.clock, duration.minutes(15))
  let assert Ok(due) = system.pending(s.system, at_most: 1000)
  let assert [fire] =
    list.filter(due, fn(w) {
      case w {
        work.Fire(timer) -> timer.of == order.name()
        _ -> False
      }
    })
  assert system.perform(s.system, fire) == system.Settled
  assert deadline(s, "i1") == first + 1
  assert system.perform(s.system, fire) == system.Stale
  assert deadline(s, "i1") == first + 1
  let assert WithAPerson(OnApproval, _) = app.act(s, "i1")
  assert app.approve(s, "i1") == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.posted(s, "cu") == 150
  clean(s)
}

/// Every timer of an issued order fires again after its wait ended (the
/// holds' expiries, the order's own deadlines): nothing changes.
fn a_timer_fired_late_changes_nothing(rig: Rig) {
  let s = app.new(rig)
  assert app.set_limit(s, "cu", 100) == Applied(Nil)
  assert app.open(s, "i1", "cu", 30) == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  let fired =
    fire_again(s, [
      #(order.name(), "i1"),
      #(contract.name("credit"), "cu"),
      #(contract.name("payment"), "cu"),
    ])
  assert fired > 0
  app.wait(s, duration.hours(1))
  assert app.act(s, "i1") == Issued(1)
  assert app.credit(s, "cu") == Credit(100, 30, 70)
  assert app.charged(s, "cu") == 30
  assert app.posted(s, "cu") == 30
  assert app.next_number(s) == 2
  clean(s)
}

/// A hold whose expiry cannot run (its partition does not load) does not
/// stay held without a word: its timer goes to a person after its tries,
/// and a person's retry after the fix ends the hold.
fn a_timer_whose_turn_cannot_run_goes_to_a_person(rig: Rig) {
  let s = app.new(rig)
  assert app.set_limit(s, "cu", 500) == Applied(Nil)
  assert app.open(s, "i1", "cu", 150) == canton.Owed
  app.settle(s)
  let assert WithAPerson(OnApproval, _) = app.act(s, "i1")
  switch.set(s.tag, "credit", "cu", switch.Broken)
  app.wait(s, duration.minutes(app.hold_minutes + 1))
  app.wait(s, duration.minutes(1))
  app.wait(s, duration.minutes(1))
  app.wait(s, duration.minutes(1))
  let assert Ok(held) =
    list.find(app.parked(s, "credit"), fn(p) {
      case p.work {
        work.Fire(_) -> True
        _ -> False
      }
    })
  let assert work.NotWritten(canton.Undecodable(_)) = held.why
  // A timer parked for a person is with a person, not overdue.
  let assert Ok(report) = system.reconcile(s.system, duration.seconds(0), [])
  assert !list.any(report.violations, fn(v) {
    case v {
      system.TimerOverdue(..) -> True
      _ -> False
    }
  })
  switch.set(s.tag, "credit", "cu", switch.Up)
  list.each(app.parked(s, ""), fn(p) {
    let assert Ok(Nil) = system.retry(s.system, p.work)
  })
  app.wait(s, duration.minutes(1))
  assert app.parked(s, "") == []
  assert app.credit(s, "cu").available == 500
}
