//// A plan: its edges, its start-time checks, and getting its contexts.

import canton
import canton/backend
import canton/contract
import canton/memory
import canton/postgres
import canton/system.{
  Answers, ClaimNotPositive, Cycle, DuplicateName, Edge, Facts, HeardTwice,
  LongestPauseBelowPause, MaxAttemptsBelowOne, NotInstalled, NotOfThisSystem,
  Options, PauseNotPositive, Results, StoreUnavailable, UnknownContext,
}
import gleam/option.{None, Some}
import gleam/time/duration
import gleam/time/timestamp
import support/counter
import support/gate
import support/holds
import support/ledger
import support/notices
import support/orders
import support/origin.{type Origin}
import support/picky
import support/reads
import support/rig.{type Rig}
import support/tabs

fn backend(rig: Rig) {
  rig.backend(rig, memory.clock(at: timestamp.from_unix_seconds(0)))
}

fn tab_store(rig: Rig) {
  rig.storage(rig, tabs.initial())
}

fn counter_store(rig: Rig, _name: String) {
  rig.storage(rig, counter.initial())
}

fn name(text: String) {
  contract.name(text)
}

/// tabs -> counter, tabs -> gate, counter -> gate, tabs -> picky.
fn wired(rig: Rig) -> system.Plan(Origin) {
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", tab_store(rig)))
  let #(plan, _) =
    system.add(
      plan,
      counter.definition("counter", "tabs", counter_store(rig, "counter")),
    )
  let #(plan, _) =
    system.add(
      plan,
      gate.definition(
        "gate",
        "tabs",
        "counter",
        rig.storage(rig, gate.initial()),
      ),
    )
  let #(plan, _) =
    system.add(
      plan,
      picky.definition(
        "picky",
        tabs.added("tabs"),
        rig.storage(rig, picky.initial()),
      ),
    )
  plan
}

pub fn the_edges_are_the_union_of_the_hearings_test() {
  use rig <- rig.each()
  assert system.edges(wired(rig))
    == [
      Edge(
        owner: name("tabs"),
        kind: "added",
        listener: name("counter"),
        from: canton.FromBeginning,
      ),
      Edge(
        owner: name("tabs"),
        kind: "added",
        listener: name("gate"),
        from: canton.FromBeginning,
      ),
      Edge(
        owner: name("counter"),
        kind: "counted",
        listener: name("gate"),
        from: canton.FromBeginning,
      ),
      Edge(
        owner: name("tabs"),
        kind: "added",
        listener: name("picky"),
        from: canton.FromBeginning,
      ),
    ]
  let assert Ok(_) = system.start(wired(rig), on: backend(rig))
}

pub fn a_handle_of_another_plan_is_not_got_test() {
  use rig <- rig.each()
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", tab_store(rig)))
  // A branch of the same plan, without the context.
  let #(other, _) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", tab_store(rig)))
  let assert Ok(started) = system.start(plan, on: backend(rig))
  let assert Ok(other) = system.start(other, on: backend(rig))
  let assert Ok(_) = system.get(started, handle)
  assert system.get(other, handle) |> result_error
    == Ok(NotOfThisSystem(name("tabs")))
  // A plan grown from one keeps the handles it was given.
  let #(grown, _) =
    system.add(
      plan,
      counter.definition("counter", "tabs", counter_store(rig, "counter")),
    )
  let assert Ok(grown) = system.start(grown, on: backend(rig))
  let assert Ok(_) = system.get(grown, handle)
}

fn result_error(result: Result(a, e)) -> Result(e, Nil) {
  case result {
    Ok(_) -> Error(Nil)
    Error(error) -> Ok(error)
  }
}

pub fn a_cycle_of_fact_edges_is_refused_test() {
  use rig <- rig.each()
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.hearing("a", tab_store(rig), ["b"]))
  let #(plan, _) = system.add(plan, tabs.hearing("b", tab_store(rig), ["c"]))
  let #(plan, _) = system.add(plan, tabs.hearing("c", tab_store(rig), ["a"]))
  let #(plan, _) = system.add(plan, tabs.hearing("d", tab_store(rig), ["a"]))
  assert system.start(plan, on: backend(rig)) |> result_error
    == Ok([Cycle(through: [name("a"), name("b"), name("c")])])
}

pub fn a_context_that_hears_itself_is_a_cycle_test() {
  use rig <- rig.each()
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.hearing("a", tab_store(rig), ["a"]))
  assert system.start(plan, on: backend(rig)) |> result_error
    == Ok([Cycle(through: [name("a")])])
}

pub fn a_topic_whose_owner_is_not_in_the_plan_is_refused_test() {
  use rig <- rig.each()
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(counter.definition(
      "counter",
      "nowhere",
      counter_store(rig, "counter"),
    ))
  assert system.start(plan, on: backend(rig)) |> result_error
    == Ok([
      UnknownContext(
        owner: name("nowhere"),
        listener: name("counter"),
        kind: "added",
      ),
    ])
}

pub fn two_contexts_with_one_name_are_refused_test() {
  use rig <- rig.each()
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", tab_store(rig)))
  let #(plan, _) = system.add(plan, tabs.definition("tabs", tab_store(rig)))
  assert system.start(plan, on: backend(rig)) |> result_error
    == Ok([DuplicateName(name("tabs"))])
}

pub fn a_topic_heard_twice_is_refused_test() {
  use rig <- rig.each()
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", tab_store(rig)))
  let #(plan, _) =
    system.add(plan, tabs.hearing("again", tab_store(rig), ["tabs", "tabs"]))
  assert system.start(plan, on: backend(rig)) |> result_error
    == Ok([
      HeardTwice(
        listener: name("again"),
        heard: Facts(owner: name("tabs"), kind: "added"),
      ),
    ])
}

pub fn an_inbox_whose_answers_are_heard_twice_is_refused_test() {
  use rig <- rig.each()
  let answered = fn(_partition, _asked, came) { orders.Answered(came) }
  let twice =
    canton.context(
      decider: orders.decider(),
      storage: rig.storage(rig, orders.initial()),
      accepts: orders.inbox(),
      signals: orders.signals(),
      answer: canton.no_answer,
      hears: [
        canton.on_answer(holds.inbox(), answered),
        canton.on_answer(holds.inbox(), answered),
      ],
    )
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(holds.definition(rig.storage(rig, holds.initial())))
  let #(plan, _) = system.add(plan, twice)
  assert system.start(plan, on: backend(rig)) |> result_error
    == Ok([
      HeardTwice(listener: name("orders"), heard: Answers(to: name("holds"))),
    ])
}

pub fn an_outside_whose_results_are_heard_twice_is_refused_test() {
  use rig <- rig.each()
  let resulted = fn(_partition, _input, came) { notices.Delivered(came) }
  let twice =
    canton.context(
      decider: notices.decider(),
      storage: rig.storage(rig, notices.initial()),
      accepts: notices.inbox(),
      signals: notices.signals(),
      answer: canton.no_answer,
      hears: [
        canton.on_result(notices.mailer(), resulted),
        canton.on_result(notices.mailer(), resulted),
      ],
    )
  let #(plan, _) = system.plan(origins: origin.codec()) |> system.add(twice)
  let plan =
    system.performs(plan, notices.mailer(), with: fn(_id, text) { Ok(text) })
  assert system.start(plan, on: backend(rig)) |> result_error
    == Ok([
      HeardTwice(listener: name("notices"), heard: Results(outside: "mailer")),
    ])
}

pub fn options_out_of_range_are_refused_test() {
  use rig <- rig.each()
  let options =
    Options(
      ..system.defaults(),
      max_attempts: 0,
      pause: duration.seconds(0),
      longest_pause: duration.seconds(-1),
      claim: duration.seconds(0),
    )
  assert system.start_with(
      system.plan(origins: origin.codec()),
      on: backend(rig),
      options:,
    )
    |> result_error
    == Ok([
      MaxAttemptsBelowOne(0),
      PauseNotPositive(duration.seconds(0)),
      LongestPauseBelowPause(
        pause: duration.seconds(0),
        longest: duration.seconds(-1),
      ),
      ClaimNotPositive(duration.seconds(0)),
    ])
  assert system.defaults().max_attempts >= 1
}

pub fn every_problem_is_reported_together_test() {
  use rig <- rig.each()
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.hearing("a", tab_store(rig), ["a", "a"]))
  let #(plan, _) = system.add(plan, tabs.definition("a", tab_store(rig)))
  let #(plan, _) =
    system.add(
      plan,
      counter.definition("counter", "tabs", counter_store(rig, "counter")),
    )
  let #(plan, _) =
    system.add(
      plan,
      counter.definition("lost", "nowhere", counter_store(rig, "lost")),
    )
  let options = Options(..system.defaults(), max_attempts: 0)
  let assert Error(problems) =
    system.start_with(plan, on: backend(rig), options:)
  assert problems
    == [
      DuplicateName(name("a")),
      HeardTwice(
        listener: name("a"),
        heard: Facts(owner: name("a"), kind: "added"),
      ),
      UnknownContext(
        owner: name("tabs"),
        listener: name("counter"),
        kind: "added",
      ),
      UnknownContext(
        owner: name("nowhere"),
        listener: name("lost"),
        kind: "added",
      ),
      Cycle(through: [name("a")]),
      MaxAttemptsBelowOne(0),
    ]
}

pub fn a_context_whose_tables_are_not_installed_does_not_start_test() {
  use rig <- rig.each()
  let inner = backend(rig)
  let uninstalled =
    backend.Backend(..inner, installation: fn(context) {
      case contract.name_text(context) {
        "counter" -> Ok(backend.NotInstalled(expected: 1, found: None))
        "gate" -> Ok(backend.NotInstalled(expected: 1, found: Some(2)))
        "picky" -> Error(backend.StoreDown("refused"))
        _ -> Ok(backend.Installed)
      }
    })
  assert system.start(wired(rig), on: uninstalled)
    == Error([
      NotInstalled(name("counter"), expected: 1, found: None),
      NotInstalled(name("gate"), expected: 1, found: Some(2)),
      StoreUnavailable(name("picky"), "refused"),
    ])
  let assert Ok(_) = system.start(wired(rig), on: inner)
}

pub fn a_storage_of_another_backend_does_not_start_test() {
  use rig <- rig.each()
  // On each backend, a storage built for the other one.
  let #(storage, runs_on, started_on) = case rig {
    rig.Memory -> #(
      postgres.document(codec: rig.term(), initial: tabs.initial()),
      postgres.kind,
      memory.kind,
    )
    rig.Postgres -> #(
      memory.storage(tabs.initial()),
      memory.kind,
      postgres.kind,
    )
  }
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", storage))
  let assert Error(problems) = system.start(plan, on: backend(rig))
  assert problems
    == [
      system.StorageOfAnotherBackend(
        context: contract.name("tabs"),
        runs_on:,
        started_on:,
      ),
    ]
}

/// A plan built again, with a storage made anew, for a context of the same
/// name on the same backend, reads the state that context left there: the
/// state of a context lives with the backend, not with one storage value.
pub fn a_plan_built_again_reads_what_its_context_left_on_the_backend_test() {
  use rig <- rig.each()
  let on = backend(rig)
  let build = fn() {
    let #(plan, tabs) =
      system.plan(origins: origin.codec())
      |> system.add(tabs.definition("tabs", tab_store(rig)))
    let plan = ledger.joins(plan, rig.storage(rig, []))
    let assert Ok(started) = system.start(plan, on:)
    let assert Ok(tabs) = system.get(started, tabs)
    tabs
  }
  let first = build()
  assert system.send(first, contract.id("o"), origin.a_test(), tabs.Open("t1"))
    == canton.Applied(Nil)
  assert system.send(
      first,
      contract.id("a"),
      origin.a_test(),
      tabs.Add("t1", 7),
    )
    == canton.Applied(Nil)
  let again = build()
  assert reads.state(again, contract.partition("t1"))
    == Ok(tabs.Tab(open: True, total: 7))
}
