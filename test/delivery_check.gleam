//// Delivery outcomes on PostgreSQL, run by `postgres_check`: a delivered
//// deadline returns its answer or refusal, a redelivery returns the outcome
//// recorded first, the delivery audit matches memory, and the worker's
//// events say how each delivery ended.

import alarm.{type Alarm}
import folio/internal/moment
import folio/runtime
import folio/telemetry
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/order
import gleam/otp/static_supervisor as supervisor
import gleam/time/duration
import installed
import pog
import timing

// Submit both alarms, wait until their rings are due and deliver them, in
// key order. `due` waits for the two rings: memory moves its clock ten ticks,
// PostgreSQL polls until its own clock has passed the deadlines.
fn scenario(
  s: runtime.Store(m),
  app: Alarm(m),
  due: fn(runtime.Store(m)) -> #(runtime.Store(m), List(runtime.Ticket)),
) -> #(runtime.Store(m), List(#(String, runtime.Recorded))) {
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "loud", app.set, "loud")
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "quiet", app.set, "quiet")
  let #(s, tickets) = due(s)
  let assert [_, _] = tickets
  list.fold(tickets, #(s, []), fn(acc, ticket) {
    let assert Ok(#(s, delivered)) = runtime.deliver(acc.0, ticket)
    // The receipt answers a redelivery, even once the facts have changed.
    let assert Ok(#(s, again)) = runtime.deliver(s, ticket)
    let assert True = again == delivered
    #(s, [#(runtime.id(ticket), delivered), ..acc.1])
  })
}

fn processed(
  events: process.Subject(telemetry.Event),
  found: List(#(String, telemetry.Ending)),
  left: Int,
) -> List(#(String, telemetry.Ending)) {
  case left {
    0 -> found
    _ ->
      case process.receive(events, 5000) {
        Ok(telemetry.Called(
          call: telemetry.Deliver("ring", work, _),
          ending:,
          ..,
        )) -> processed(events, [#(work, ending), ..found], left - 1)
        Ok(_) -> processed(events, found, left)
        Error(Nil) -> panic as "the worker reported no delivery"
      }
  }
}

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  installed.new(pool, "alarm", 1, alarm.tables("alarm"))
  let assert Ok(app) = alarm.new("alarm", alarm.postgres("alarm"))
  let db = runtime.checked(installed.open(app.definition, pool))
  let #(_, on_pg) = scenario(db, app, fn(s) { #(s, timing.ready(s, 2, 10)) })
  let assert Ok(twin) = alarm.new("alarm", alarm.memory())
  let #(mem, in_memory) =
    scenario(runtime.memory(twin.definition, alarm.silent()), twin, fn(s) {
      let assert Ok(s) = runtime.at(s, moment.timestamp(10))
      let assert Ok(tickets) = runtime.ready(s, 10)
      #(s, tickets)
    })
  let outcomes = list.map(on_pg, fn(pair) { { pair.1 }.outcome })
  let assert True =
    list.sort(outcomes, by)
    == [runtime.Accepted("1"), runtime.Refused(alarm.muted)]
  list.each(on_pg, fn(pair) {
    let #(id, delivered) = pair
    let assert Ok(theirs) = list.key_find(in_memory, id)
    let assert True = theirs == delivered
    let assert Ok(Some(audit)) = runtime.audit_delivery(db, id)
    let assert True = audit.recorded == delivered
    // PostgreSQL stamps its own time; everything else matches memory.
    let assert True =
      timing.untimed(runtime.audit_delivery(db, id))
      == timing.untimed(runtime.audit_delivery(mem, id))
  })
  io.println(
    "postgres: delivered deadlines returned their answer and refusal, redeliveries the receipt, and delivery audits matched memory",
  )

  // The supervised worker reports how each delivery ended, and the journal
  // has its answer.
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(db, "loud-later", app.set, "loud-later")
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(db, "quiet-later", app.set, "quiet-later")
  let events = process.new_subject()
  let watched = installed.observed(db, process.send(events, _))
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(watched, duration.milliseconds(5)))
    |> supervisor.start
  let seen = processed(events, [], 2)
  process.unlink(tree.pid)
  process.kill(tree.pid)
  let assert True =
    list.sort(
      list.map(seen, fn(event) {
        let #(id, ending) = event
        let assert Ok(Some(audit)) = runtime.audit_delivery(db, id)
        let outcome = audit.recorded.outcome
        let assert True = case outcome {
          runtime.Accepted(_) -> ending == telemetry.Accepted
          runtime.Refused(_) -> ending == telemetry.Refused
          runtime.Owed -> ending == telemetry.Owed
        }
        outcome
      }),
      by,
    )
    == [runtime.Accepted("1"), runtime.Refused(alarm.muted)]
  io.println(
    "postgres: the worker's events said which delivery was accepted and which refused",
  )
}

fn by(
  a: runtime.Outcome(String, String),
  b: runtime.Outcome(String, String),
) -> order.Order {
  case a, b {
    runtime.Accepted(_), runtime.Accepted(_) -> order.Eq
    runtime.Accepted(_), _ -> order.Lt
    _, runtime.Accepted(_) -> order.Gt
    _, _ -> order.Eq
  }
}
