import alarm
import crew
import folio
import folio/runtime
import folio/simulation as sim
import gleam/option.{None, Some}

fn armed(
  id: String,
  key: String,
) -> #(runtime.Store(folio.Memory), folio.Ticket) {
  let assert Ok(app) = alarm.new("alarm")
  let assert Ok(#(s, folio.Accepted(Nil))) =
    runtime.submit(runtime.memory(app.definition), id, app.set, key)
  let assert Ok([]) = runtime.ready(s, 10)
  let s = at(s, 10)
  let assert Ok([ticket]) = runtime.ready(s, 10)
  #(s, ticket)
}

fn at(s: runtime.Store(folio.Memory), now: Int) -> runtime.Store(folio.Memory) {
  let assert Ok(s) = runtime.at(s, now)
  s
}

pub fn accepted_delivery_returns_its_answer_test() -> Nil {
  let #(s, ticket) = armed("loud", "loud")
  let assert Ok(#(_, folio.Delivered("ring", folio.Accepted("1")))) =
    runtime.deliver(s, ticket)
  Nil
}

pub fn refused_delivery_returns_its_refusal_test() -> Nil {
  let #(s, ticket) = armed("quiet", "quiet")
  let assert Ok(#(s, folio.Delivered("ring", folio.Refused(reason)))) =
    runtime.deliver(s, ticket)
  let assert True = reason == alarm.muted
  let assert Ok([]) = runtime.ready(s, 10)
  Nil
}

pub fn redelivery_returns_the_original_outcome_test() -> Nil {
  let assert Ok(app) = alarm.new("alarm")
  let s = runtime.memory(app.definition)
  let assert Ok(#(s, _)) = runtime.submit(s, "first", app.set, "loud")
  let s = at(s, 10)
  let assert Ok([ticket]) = runtime.ready(s, 10)
  let assert Ok(#(s, first)) = runtime.deliver(s, ticket)
  let assert folio.Delivered("ring", folio.Accepted("1")) = first
  // A second ring of the same key would now be decided as 2.
  let assert Ok(#(s, _)) = runtime.submit(at(s, 11), "second", app.set, "loud")
  let s = at(s, 21)
  let assert Ok([later]) = runtime.ready(s, 10)
  let assert Ok(#(s, folio.Delivered("ring", folio.Accepted("2")))) =
    runtime.deliver(s, later)
  // The first ticket's receipt is returned, not a new decision.
  let assert Ok(#(s, again)) = runtime.deliver(at(s, 30), ticket)
  let assert True = again == first
  let assert Ok(Some(2)) = runtime.inspect(s, app.rings("loud"))
  Nil
}

pub fn delivery_audit_finds_the_outcome_test() -> Nil {
  let #(s, ticket) = armed("quiet", "quiet")
  let id = folio.work_id(ticket)
  let assert Ok(None) = runtime.audit_delivery(s, id)
  let assert Ok(#(s, delivered)) = runtime.deliver(s, ticket)
  let assert Ok(Some(audit)) = runtime.audit_delivery(s, id)
  let assert "ring" = audit.machine
  let assert "quiet" = audit.command
  let assert 10 = audit.time
  let assert True = audit.outcome == delivered.outcome
  let assert Ok(Some(_)) = folio.audit_delivery(s, id)
  // Submissions and deliveries are audited apart.
  let assert Ok(None) = folio.audit(s, id)
  let assert Ok(None) = runtime.audit_delivery(s, "quiet")
  let assert Ok(Some(submitted)) = folio.audit(s, "quiet")
  let assert folio.Accepted("") = submitted.outcome
  Nil
}

pub fn breached_delivery_returns_the_invariant_test() -> Nil {
  let assert Ok(app) = crew.new("crew", True)
  let assert Ok(#(s, _)) =
    runtime.submit(runtime.memory(app.definition), "open", app.open, #("a", 0))
  let assert Ok(#(s, _)) =
    runtime.submit(at(s, 1), "invite", app.invite, #("a", "ann"))
  let assert Ok([ticket]) = runtime.ready(s, 10)
  let assert Ok(#(_, folio.Delivered("join", folio.InvariantViolation(name)))) =
    runtime.deliver(s, ticket)
  let assert True = name == crew.invariant
  Nil
}

pub fn pump_reports_each_outcome_test() -> Nil {
  let #(s, ticket) = armed("quiet", "quiet")
  let assert Ok(page) = folio.pump(s, 10, None)
  let assert [folio.Handled(handled, folio.Delivered("ring", folio.Refused(_)))] =
    page.results
  let assert True = handled == ticket
  Nil
}

pub fn simulation_observes_the_outcome_test() -> Nil {
  let assert Ok(app) = alarm.new("alarm")
  let s = runtime.memory(app.definition)
  let assert Ok(run) =
    sim.run(s, [
      sim.Submit(sim.request("quiet", app.set, "quiet")),
      sim.Advance(10),
      sim.Deliver(0),
    ])
  let assert [_, _, sim.Frame(10, sim.Delivered(_, folio.Refused(reason)), [])] =
    run.trace
  let assert True = reason == alarm.muted
  Nil
}
