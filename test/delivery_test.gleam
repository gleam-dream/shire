import alarm
import folio/context
import folio/internal/moment
import folio/port
import folio/runtime
import folio/schedule.{Advance, Deliver, Frame, Submit}
import folio/simulation
import gleam/dict
import gleam/option.{None, Some}
import gleam/set

fn checked(
  definition: context.Definition(port.Memory(alarm.Clock)),
) -> runtime.Store(port.Memory(alarm.Clock)) {
  runtime.checked(runtime.memory(definition, alarm.silent()))
}

fn armed(
  id: String,
  key: String,
) -> #(runtime.Store(port.Memory(alarm.Clock)), runtime.Ticket) {
  let assert Ok(app) = alarm.new("alarm", alarm.memory())
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(checked(app.definition), id, app.set, key)
  let assert Ok([]) = runtime.ready(s, 10)
  let s = at(s, 10)
  let assert Ok([ticket]) = runtime.ready(s, 10)
  #(s, ticket)
}

fn at(
  s: runtime.Store(port.Memory(alarm.Clock)),
  now: Int,
) -> runtime.Store(port.Memory(alarm.Clock)) {
  let assert Ok(s) = runtime.at(s, moment.timestamp(now))
  s
}

pub fn accepted_delivery_returns_its_answer_test() -> Nil {
  let #(s, ticket) = armed("loud", "loud")
  let assert Ok(#(_, runtime.Recorded("ring", runtime.Accepted("1")))) =
    runtime.deliver(s, ticket)
  Nil
}

pub fn refused_delivery_returns_its_refusal_test() -> Nil {
  let #(s, ticket) = armed("quiet", "quiet")
  let assert Ok(#(s, runtime.Recorded("ring", runtime.Refused(reason)))) =
    runtime.deliver(s, ticket)
  let assert True = reason == alarm.muted
  let assert Ok([]) = runtime.ready(s, 10)
  Nil
}

pub fn redelivery_returns_the_original_outcome_test() -> Nil {
  let assert Ok(app) = alarm.new("alarm", alarm.memory())
  let s = checked(app.definition)
  let assert Ok(#(s, _)) = runtime.submit(s, "first", app.set, "loud")
  let s = at(s, 10)
  let assert Ok([ticket]) = runtime.ready(s, 10)
  let assert Ok(#(s, first)) = runtime.deliver(s, ticket)
  let assert runtime.Recorded("ring", runtime.Accepted("1")) = first
  // A second ring of the same key would now be decided as 2.
  let assert Ok(#(s, _)) = runtime.submit(at(s, 11), "second", app.set, "loud")
  let s = at(s, 21)
  let assert Ok([later]) = runtime.ready(s, 10)
  let assert Ok(#(s, runtime.Recorded("ring", runtime.Accepted("2")))) =
    runtime.deliver(s, later)
  // The first ticket's receipt is returned, not a new decision.
  let assert Ok(#(s, again)) = runtime.deliver(at(s, 30), ticket)
  let assert True = again == first
  let assert True =
    runtime.data(s)
    == alarm.Clock(set.from_list(["loud"]), dict.from_list([#("loud", 2)]))
  Nil
}

pub fn delivery_audit_finds_the_outcome_test() -> Nil {
  let #(s, ticket) = armed("quiet", "quiet")
  let id = runtime.id(ticket)
  let assert Ok(None) = runtime.audit_delivery(s, id)
  let assert Ok(#(s, delivered)) = runtime.deliver(s, ticket)
  let assert Ok(Some(audit)) = runtime.audit_delivery(s, id)
  let assert "ring" = audit.recorded.workflow
  let assert "quiet" = audit.command
  assert audit.time == moment.timestamp(10)
  let assert True = audit.recorded == delivered
  let assert Ok(Some(_)) = runtime.audit_delivery(s, id)
  // Submissions and deliveries are audited apart.
  let assert Ok(None) = runtime.audit(s, id)
  let assert Ok(None) = runtime.audit_delivery(s, "quiet")
  let assert Ok(Some(submitted)) = runtime.audit(s, "quiet")
  let assert runtime.Accepted("") = submitted.recorded.outcome
  Nil
}

pub fn simulation_observes_the_outcome_test() -> Nil {
  let assert Ok(app) = alarm.new("alarm", alarm.memory())
  let anything = fn(_) { Ok(Nil) }
  let assert Ok(sim) =
    simulation.new(
      world: alarm.silent(),
      contexts: [
        simulation.context(checked(app.definition), fn(_, s) { runtime.data(s) }),
      ],
      links: [],
      calls: [simulation.call("quiet", app.set, "quiet")],
      always: anything,
      idle: anything,
      settled: anything,
    )
  let assert Ok(run) =
    simulation.run(sim, [
      Submit("quiet"),
      Advance("alarm", moment.timestamp(10)),
      Deliver("quiet.0"),
    ])
  let assert [_, _, Frame(_, [ring])] = run.trace
  assert ring.time == moment.timestamp(10)
  assert ring.workflow == "ring"
  assert ring.outcome == "refused \"muted\""
}
