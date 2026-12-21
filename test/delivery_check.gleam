//// Delivery outcomes on PostgreSQL, run by `postgres_check`: a delivered
//// deadline returns its answer or refusal, a redelivery returns the outcome
//// recorded first, the delivery audit matches memory, and the worker's
//// `Processed` event carries the outcome it recorded.

import alarm.{type Alarm}
import folio
import folio/runtime
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/order
import gleam/otp/static_supervisor as supervisor
import pog

// Submit both alarms at time 0 and deliver their rings at 10, in key order.
fn scenario(
  s: runtime.Store(m),
  app: Alarm,
) -> #(runtime.Store(m), List(#(String, folio.Delivered))) {
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "loud", 0, app.set, "loud")
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(s, "quiet", 0, app.set, "quiet")
  let assert Ok(tickets) = runtime.ready(s, 10, 10)
  list.fold(tickets, #(s, []), fn(acc, ticket) {
    let assert Ok(#(s, delivered)) = runtime.deliver(acc.0, ticket, 10)
    // The receipt answers a redelivery, even once the facts have changed.
    let assert Ok(#(s, again)) = runtime.deliver(s, ticket, 11)
    let assert True = again == delivered
    #(s, [#(folio.work_id(ticket), delivered), ..acc.1])
  })
}

fn processed(
  events: process.Subject(runtime.Event),
  found: List(runtime.Event),
  left: Int,
) -> List(runtime.Event) {
  case left {
    0 -> found
    _ ->
      case process.receive(events, 5000) {
        Ok(runtime.Processed(..) as event) ->
          processed(events, [event, ..found], left - 1)
        Ok(_) -> processed(events, found, left)
        Error(Nil) -> panic as "the worker reported no delivery"
      }
  }
}

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  let assert Ok(app) = alarm.new("alarm")
  let assert Ok(_) = runtime.migrate(app.definition, pool)
  let assert Ok(db) = runtime.open(app.definition, pool)
  let #(_, on_pg) = scenario(db, app)
  let #(mem, in_memory) = scenario(runtime.memory(app.definition), app)
  let outcomes = list.map(on_pg, fn(pair) { { pair.1 }.outcome })
  let assert True =
    list.sort(outcomes, by) == [folio.Accepted("1"), folio.Refused(alarm.muted)]
  list.each(on_pg, fn(pair) {
    let #(id, delivered) = pair
    let assert Ok(theirs) = list.key_find(in_memory, id)
    let assert True = theirs == delivered
    let assert Ok(Some(audit)) = runtime.audit_delivery(db, id)
    let assert True = audit.outcome == delivered.outcome
    let assert True =
      runtime.audit_delivery(db, id) == runtime.audit_delivery(mem, id)
  })
  io.println(
    "postgres: delivered deadlines returned their answer and refusal, redeliveries the receipt, and delivery audits matched memory",
  )

  // The supervised worker reports each outcome it recorded.
  let assert Ok(t) = runtime.now(db)
  let assert Ok(#(_, folio.Accepted(Nil))) =
    runtime.submit(db, "loud-later", t, app.set, "loud-later")
  let assert Ok(#(_, folio.Accepted(Nil))) =
    runtime.submit(db, "quiet-later", t, app.set, "quiet-later")
  let events = process.new_subject()
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(db, 5, process.send(events, _)))
    |> supervisor.start
  let seen = processed(events, [], 2)
  process.unlink(tree.pid)
  process.kill(tree.pid)
  let assert True =
    list.sort(
      list.map(seen, fn(event) {
        let assert runtime.Processed(id, "ring", _, outcome) = event
        let assert Ok(Some(audit)) = runtime.audit_delivery(db, id)
        let assert True = audit.outcome == outcome
        outcome
      }),
      by,
    )
    == [folio.Accepted("1"), folio.Refused(alarm.muted)]
  io.println(
    "postgres: the worker's Processed events carried the accepted and refused outcomes",
  )
}

fn by(
  a: folio.Outcome(String, String),
  b: folio.Outcome(String, String),
) -> order.Order {
  case a, b {
    folio.Accepted(_), folio.Accepted(_) -> order.Eq
    folio.Accepted(_), _ -> order.Lt
    _, folio.Accepted(_) -> order.Gt
    _, _ -> order.Eq
  }
}
