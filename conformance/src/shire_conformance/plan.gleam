//// A plan: its edges, its start-time checks, and getting its state machines.

import gleam/option.{None, Some}
import gleam/time/duration
import gleam/time/timestamp
import shire
import shire/backend
import shire/contract
import shire/memory
import shire/storage
import shire/system.{
  Answers, ClaimNotPositive, DeepestBelowOne, DuplicateName, Edge, Facts,
  HeardTwice, InboxOfAnotherName, LongestPauseBelowPause, MaxAttemptsBelowOne,
  NotInstalled, NotOfThisSystem, Options, PauseNotPositive, Results,
  StoreUnavailable, UnknownStateMachine,
}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/counter
import shire_conformance/support/gate
import shire_conformance/support/holds
import shire_conformance/support/ledger
import shire_conformance/support/notices
import shire_conformance/support/orders
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/picky
import shire_conformance/support/reads
import shire_conformance/support/tabs

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(the_edges_are_the_union_of_the_hearings),
    scenario.of(a_handle_of_another_plan_is_not_got),
    scenario.of(state_machines_whose_fact_edges_run_in_a_circle_start),
    scenario.of(a_topic_whose_owner_is_not_in_the_plan_is_refused),
    scenario.of(two_state_machines_with_one_name_are_refused),
    scenario.of(a_state_machine_named_otherwise_than_its_inbox_is_refused),
    scenario.of(a_topic_heard_twice_is_refused),
    scenario.of(an_inbox_whose_answers_are_heard_twice_is_refused),
    scenario.of(an_inbox_heard_in_two_groups_of_hearings_is_refused),
    scenario.of(an_outside_whose_results_are_heard_twice_is_refused),
    scenario.of(options_out_of_range_are_refused),
    scenario.of(every_problem_is_reported_together),
    scenario.of(a_state_machine_whose_tables_are_not_installed_does_not_start),
    scenario.of(a_storage_of_another_backend_does_not_start),
    scenario.of(
      a_plan_built_again_reads_what_its_state_machine_left_on_the_backend,
    ),
  ]
}

fn backend(rig: Rig) {
  rig.backend(rig, memory.clock(at: timestamp.from_unix_seconds(0)))
}

fn tab_store(rig: Rig) {
  rig.storage(rig, fn(_) { tabs.initial() })
}

fn counter_store(rig: Rig, _name: String) {
  rig.storage(rig, fn(_) { counter.initial() })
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
        rig.storage(rig, fn(_) { gate.initial() }),
      ),
    )
  let #(plan, _) =
    system.add(
      plan,
      picky.definition(
        "picky",
        tabs.added("tabs"),
        rig.storage(rig, fn(_) { picky.initial() }),
      ),
    )
  plan
}

fn the_edges_are_the_union_of_the_hearings(rig: Rig) {
  assert system.edges(wired(rig))
    == [
      Edge(
        owner: name("tabs"),
        kind: "added",
        listener: name("counter"),
        from: shire.FromBeginning,
      ),
      Edge(
        owner: name("tabs"),
        kind: "added",
        listener: name("gate"),
        from: shire.FromBeginning,
      ),
      Edge(
        owner: name("counter"),
        kind: "counted",
        listener: name("gate"),
        from: shire.FromBeginning,
      ),
      Edge(
        owner: name("tabs"),
        kind: "added",
        listener: name("picky"),
        from: shire.FromBeginning,
      ),
    ]
  let assert Ok(_) = system.start(wired(rig), on: backend(rig))
}

fn a_handle_of_another_plan_is_not_got(rig: Rig) {
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", tab_store(rig)))
  // A branch of the same plan, without the state machine.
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

fn state_machines_whose_fact_edges_run_in_a_circle_start(rig: Rig) {
  // What bounds a chain is its depth, carried by each message, not the
  // shape of the edges: a circle, and a state machine that hears itself, start.
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.hearing("a", tab_store(rig), ["b", "a"]))
  let #(plan, _) = system.add(plan, tabs.hearing("b", tab_store(rig), ["c"]))
  let #(plan, _) = system.add(plan, tabs.hearing("c", tab_store(rig), ["a"]))
  let assert Ok(_) = system.start(plan, on: backend(rig))
  Nil
}

fn a_topic_whose_owner_is_not_in_the_plan_is_refused(rig: Rig) {
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(counter.definition(
      "counter",
      "nowhere",
      counter_store(rig, "counter"),
    ))
  assert system.start(plan, on: backend(rig)) |> result_error
    == Ok([
      UnknownStateMachine(
        owner: name("nowhere"),
        listener: name("counter"),
        kind: "added",
      ),
    ])
}

fn two_state_machines_with_one_name_are_refused(rig: Rig) {
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", tab_store(rig)))
  let #(plan, _) = system.add(plan, tabs.definition("tabs", tab_store(rig)))
  assert system.start(plan, on: backend(rig)) |> result_error
    == Ok([DuplicateName(name("tabs"))])
}

fn a_state_machine_named_otherwise_than_its_inbox_is_refused(rig: Rig) {
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(
      shire.state_machine(
        named: name("till"),
        storage: tab_store(rig),
        evolve: tabs.evolve,
      )
      |> shire.accepts(tabs.inbox("tabs"), decide: tabs.decide)
      |> shire.timers(codec: tabs.timers(), fire: fn(_, _, _) {
        shire.Reaction([], [])
      }),
    )
  assert system.start(plan, on: backend(rig)) |> result_error
    == Ok([InboxOfAnotherName(state_machine: name("till"), inbox: name("tabs"))])
}

fn a_topic_heard_twice_is_refused(rig: Rig) {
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

fn an_inbox_whose_answers_are_heard_twice_is_refused(rig: Rig) {
  let answered = fn(_asked, came) { orders.Answered(came) }
  let twice =
    shire.state_machine(
      named: name("orders"),
      storage: rig.storage(rig, fn(_) { orders.initial() }),
      evolve: orders.evolve,
    )
    |> shire.accepts(orders.inbox(), decide: orders.decide)
    |> shire.hears(
      [
        shire.on_answer(holds.inbox(), answered),
        shire.on_answer(holds.inbox(), answered),
      ],
      react: orders.react,
    )
    |> shire.timers(codec: orders.timers(), fire: orders.fire)
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(holds.definition(rig.storage(rig, fn(_) { holds.initial() })))
  let #(plan, _) = system.add(plan, twice)
  assert system.start(plan, on: backend(rig)) |> result_error
    == Ok([
      HeardTwice(listener: name("orders"), heard: Answers(to: name("holds"))),
    ])
}

fn an_inbox_heard_in_two_groups_of_hearings_is_refused(rig: Rig) {
  let answered = fn(_asked, came) { orders.Answered(came) }
  let twice =
    shire.state_machine(
      named: name("orders"),
      storage: rig.storage(rig, fn(_) { orders.initial() }),
      evolve: orders.evolve,
    )
    |> shire.accepts(orders.inbox(), decide: orders.decide)
    |> shire.hears(
      [shire.on_answer(holds.inbox(), answered)],
      react: orders.react,
    )
    |> shire.timers(codec: orders.timers(), fire: orders.fire)
    |> shire.hears(
      [shire.on_answer(holds.inbox(), fn(_asked, _came) { Nil })],
      react: fn(_, _, _) { shire.Reaction([], []) },
    )
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(holds.definition(rig.storage(rig, fn(_) { holds.initial() })))
  let #(plan, _) = system.add(plan, twice)
  assert system.start(plan, on: backend(rig)) |> result_error
    == Ok([
      HeardTwice(listener: name("orders"), heard: Answers(to: name("holds"))),
    ])
}

fn an_outside_whose_results_are_heard_twice_is_refused(rig: Rig) {
  let resulted = fn(input, came) { notices.Delivered(input, came) }
  let twice =
    shire.state_machine(
      named: name("notices"),
      storage: rig.storage(rig, fn(_) { notices.initial() }),
      evolve: notices.evolve,
    )
    |> shire.accepts(notices.inbox(), decide: notices.decide)
    |> shire.hears(
      [
        shire.on_result(notices.mailer(), resulted),
        shire.on_result(notices.mailer(), resulted),
      ],
      react: notices.react,
    )
  let #(plan, _) = system.plan(origins: origin.codec()) |> system.add(twice)
  let plan =
    system.performs(plan, notices.mailer(), with: fn(_id, text) {
      system.Finished(Ok(text))
    })
  assert system.start(plan, on: backend(rig)) |> result_error
    == Ok([
      HeardTwice(listener: name("notices"), heard: Results(outside: "mailer")),
    ])
}

fn options_out_of_range_are_refused(rig: Rig) {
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

fn every_problem_is_reported_together(rig: Rig) {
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
  let options = Options(..system.defaults(), max_attempts: 0, deepest: 0)
  let assert Error(problems) =
    system.start_with(plan, on: backend(rig), options:)
  assert problems
    == [
      DuplicateName(name("a")),
      HeardTwice(
        listener: name("a"),
        heard: Facts(owner: name("a"), kind: "added"),
      ),
      UnknownStateMachine(
        owner: name("tabs"),
        listener: name("counter"),
        kind: "added",
      ),
      UnknownStateMachine(
        owner: name("nowhere"),
        listener: name("lost"),
        kind: "added",
      ),
      MaxAttemptsBelowOne(0),
      DeepestBelowOne(0),
    ]
}

fn a_state_machine_whose_tables_are_not_installed_does_not_start(rig: Rig) {
  let inner = backend(rig)
  let uninstalled =
    backend.Backend(..inner, installation: fn(state_machine) {
      case contract.name_text(state_machine) {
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

fn a_storage_of_another_backend_does_not_start(rig: Rig) {
  // On each backend, a storage built for another one: the memory
  // backend's, or, on the memory backend, one of another kind.
  let started_on = backend(rig).kind
  let storage = case started_on == memory.kind {
    True ->
      storage.Storage(
        ..memory.storage(fn(_) { tabs.initial() }),
        runs_on: "other",
      )
    False -> memory.storage(fn(_) { tabs.initial() })
  }
  let runs_on = storage.runs_on
  let #(plan, _) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition("tabs", storage))
  let assert Error(problems) = system.start(plan, on: backend(rig))
  assert problems
    == [
      system.StorageOfAnotherBackend(
        state_machine: contract.name("tabs"),
        runs_on:,
        started_on:,
      ),
    ]
}

/// A plan built again, with a storage made anew, for a state machine of the
/// same name on the same backend, reads the state that state machine left
/// there: the state of a state machine lives with the backend, not with one
/// storage value.
fn a_plan_built_again_reads_what_its_state_machine_left_on_the_backend(
  rig: Rig,
) {
  let on = backend(rig)
  let build = fn() {
    let #(plan, tabs) =
      system.plan(origins: origin.codec())
      |> system.add(tabs.definition("tabs", tab_store(rig)))
    let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
    let assert Ok(started) = system.start(plan, on:)
    let assert Ok(tabs) = system.get(started, tabs)
    tabs
  }
  let first = build()
  assert system.send(first, contract.id("o"), origin.a_test(), tabs.Open("t1"))
    == shire.Applied(Nil)
  assert system.send(
      first,
      contract.id("a"),
      origin.a_test(),
      tabs.Add("t1", 7),
    )
    == shire.Applied(Nil)
  let again = build()
  assert reads.state(again, contract.partition("t1"))
    == Ok(tabs.Tab(open: True, total: 7))
}
