//// A plan: its edges, its start-time checks, and getting its contexts.

import canton
import canton/backend
import canton/contract
import canton/memory
import canton/system.{
  Answers, Cycle, DuplicateName, Edge, Facts, HeardTwice, LongestPauseBelowPause,
  MaxAttemptsBelowOne, NotInstalled, NotOfThisSystem, Options, PauseNotPositive,
  Results, StoreUnavailable, UnknownContext,
}
import gleam/option.{None, Some}
import gleam/time/duration
import gleam/time/timestamp
import support/codecs
import support/counter
import support/gate
import support/holds
import support/notices
import support/orders
import support/picky
import support/tabs

fn backend() {
  memory.backend(memory.clock(at: timestamp.from_unix_seconds(0)))
}

fn tab_store() {
  memory.storage(tabs.initial(), tabs.decider())
}

fn counter_store(name: String) {
  memory.storage(counter.initial(), counter.decider(name))
}

fn name(text: String) {
  contract.name(text)
}

/// tabs -> counter, tabs -> gate, counter -> gate, tabs -> picky.
fn wired() -> system.Plan {
  let #(plan, _) =
    system.system() |> system.add(tabs.definition("tabs", tab_store()))
  let #(plan, _) =
    system.add(
      plan,
      counter.definition("counter", "tabs", counter_store("counter")),
    )
  let #(plan, _) =
    system.add(
      plan,
      gate.definition(
        "gate",
        "tabs",
        "counter",
        memory.storage(gate.initial(), gate.decider()),
      ),
    )
  let #(plan, _) =
    system.add(
      plan,
      picky.definition(
        "picky",
        tabs.added("tabs"),
        memory.storage(picky.initial(), picky.decider()),
      ),
    )
  plan
}

pub fn the_edges_are_the_union_of_the_hearings_test() {
  assert system.edges(wired())
    == [
      Edge(
        owner: name("tabs"),
        kind: "added",
        version: 1,
        listener: name("counter"),
      ),
      Edge(
        owner: name("tabs"),
        kind: "added",
        version: 1,
        listener: name("gate"),
      ),
      Edge(
        owner: name("counter"),
        kind: "counted",
        version: 1,
        listener: name("gate"),
      ),
      Edge(
        owner: name("tabs"),
        kind: "added",
        version: 1,
        listener: name("picky"),
      ),
    ]
  let assert Ok(_) = system.start(wired(), on: backend())
}

pub fn a_handle_of_another_plan_is_not_got_test() {
  let #(plan, handle) =
    system.system() |> system.add(tabs.definition("tabs", tab_store()))
  // A branch of the same plan, without the context.
  let #(other, _) =
    system.system() |> system.add(tabs.definition("tabs", tab_store()))
  let assert Ok(started) = system.start(plan, on: backend())
  let assert Ok(other) = system.start(other, on: backend())
  let assert Ok(_) = system.get(started, handle)
  assert system.get(other, handle) |> result_error
    == Ok(NotOfThisSystem(name("tabs")))
  // A plan grown from one keeps the handles it was given.
  let #(grown, _) =
    system.add(
      plan,
      counter.definition("counter", "tabs", counter_store("counter")),
    )
  let assert Ok(grown) = system.start(grown, on: backend())
  let assert Ok(_) = system.get(grown, handle)
}

fn result_error(result: Result(a, e)) -> Result(e, Nil) {
  case result {
    Ok(_) -> Error(Nil)
    Error(error) -> Ok(error)
  }
}

pub fn a_cycle_of_fact_edges_is_refused_test() {
  let #(plan, _) =
    system.system() |> system.add(tabs.hearing("a", tab_store(), ["b"]))
  let #(plan, _) = system.add(plan, tabs.hearing("b", tab_store(), ["c"]))
  let #(plan, _) = system.add(plan, tabs.hearing("c", tab_store(), ["a"]))
  let #(plan, _) = system.add(plan, tabs.hearing("d", tab_store(), ["a"]))
  assert system.start(plan, on: backend()) |> result_error
    == Ok([Cycle(through: [name("a"), name("b"), name("c")])])
}

pub fn a_context_that_hears_itself_is_a_cycle_test() {
  let #(plan, _) =
    system.system() |> system.add(tabs.hearing("a", tab_store(), ["a"]))
  assert system.start(plan, on: backend()) |> result_error
    == Ok([Cycle(through: [name("a")])])
}

pub fn a_topic_whose_owner_is_not_in_the_plan_is_refused_test() {
  let #(plan, _) =
    system.system()
    |> system.add(counter.definition(
      "counter",
      "nowhere",
      counter_store("counter"),
    ))
  assert system.start(plan, on: backend()) |> result_error
    == Ok([
      UnknownContext(
        owner: name("nowhere"),
        listener: name("counter"),
        kind: "added",
      ),
    ])
}

pub fn two_contexts_with_one_name_are_refused_test() {
  let #(plan, _) =
    system.system() |> system.add(tabs.definition("tabs", tab_store()))
  let #(plan, _) = system.add(plan, tabs.definition("tabs", tab_store()))
  assert system.start(plan, on: backend()) |> result_error
    == Ok([DuplicateName(name("tabs"))])
}

pub fn a_topic_heard_twice_is_refused_test() {
  let #(plan, _) =
    system.system() |> system.add(tabs.definition("tabs", tab_store()))
  let #(plan, _) =
    system.add(plan, tabs.hearing("again", tab_store(), ["tabs", "tabs"]))
  assert system.start(plan, on: backend()) |> result_error
    == Ok([
      HeardTwice(
        listener: name("again"),
        heard: Facts(owner: name("tabs"), kind: "added", version: 1),
      ),
    ])
}

pub fn an_inbox_whose_answers_are_heard_twice_is_refused_test() {
  let answered = fn(partition, _asked, came) {
    orders.Answered(contract.partition_text(partition), came)
  }
  let twice =
    canton.context(
      decider: orders.decider(),
      storage: memory.storage(orders.initial(), orders.decider()),
      accepts: orders.inbox(),
      answer: codecs.no_answer,
      hears: [
        canton.on_answer(holds.inbox(), answered),
        canton.on_answer(holds.inbox(), answered),
      ],
    )
  let #(plan, _) =
    system.system()
    |> system.add(
      holds.definition(memory.storage(holds.initial(), holds.decider())),
    )
  let #(plan, _) = system.add(plan, twice)
  assert system.start(plan, on: backend()) |> result_error
    == Ok([
      HeardTwice(
        listener: name("orders"),
        heard: Answers(to: name("holds"), version: 1),
      ),
    ])
}

pub fn an_outside_whose_results_are_heard_twice_is_refused_test() {
  let resulted = fn(partition, _input, came) {
    notices.Delivered(contract.partition_text(partition), came)
  }
  let twice =
    canton.context(
      decider: notices.decider(),
      storage: memory.storage(notices.initial(), notices.decider()),
      accepts: notices.inbox(),
      answer: codecs.no_answer,
      hears: [
        canton.on_result(notices.mailer(), resulted),
        canton.on_result(notices.mailer(), resulted),
      ],
    )
  let #(plan, _) = system.system() |> system.add(twice)
  let plan =
    system.performs(plan, notices.mailer(), with: fn(_id, text) { Ok(text) })
  assert system.start(plan, on: backend()) |> result_error
    == Ok([
      HeardTwice(listener: name("notices"), heard: Results(outside: "mailer")),
    ])
}

pub fn options_out_of_range_are_refused_test() {
  let options =
    Options(
      max_attempts: 0,
      pause: duration.seconds(0),
      longest_pause: duration.seconds(-1),
    )
  assert system.start_with(system.system(), on: backend(), options:)
    |> result_error
    == Ok([
      MaxAttemptsBelowOne(0),
      PauseNotPositive(duration.seconds(0)),
      LongestPauseBelowPause(
        pause: duration.seconds(0),
        longest: duration.seconds(-1),
      ),
    ])
  assert system.defaults().max_attempts >= 1
}

pub fn every_problem_is_reported_together_test() {
  let #(plan, _) =
    system.system() |> system.add(tabs.hearing("a", tab_store(), ["a", "a"]))
  let #(plan, _) = system.add(plan, tabs.definition("a", tab_store()))
  let #(plan, _) =
    system.add(
      plan,
      counter.definition("counter", "tabs", counter_store("counter")),
    )
  let #(plan, _) =
    system.add(
      plan,
      counter.definition("lost", "nowhere", counter_store("lost")),
    )
  let options = Options(..system.defaults(), max_attempts: 0)
  let assert Error(problems) = system.start_with(plan, on: backend(), options:)
  assert problems
    == [
      DuplicateName(name("a")),
      HeardTwice(
        listener: name("a"),
        heard: Facts(owner: name("a"), kind: "added", version: 1),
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
  let inner = backend()
  let uninstalled =
    backend.Backend(..inner, installation: fn(context) {
      case contract.name_text(context) {
        "counter" -> Ok(backend.NotInstalled(expected: 1, found: None))
        "gate" -> Ok(backend.NotInstalled(expected: 1, found: Some(2)))
        "picky" -> Error(backend.StoreDown("refused"))
        _ -> Ok(backend.Installed)
      }
    })
  assert system.start(wired(), on: uninstalled)
    == Error([
      NotInstalled(name("counter"), expected: 1, found: None),
      NotInstalled(name("gate"), expected: 1, found: Some(2)),
      StoreUnavailable(name("picky"), "refused"),
    ])
  let assert Ok(_) = system.start(wired(), on: inner)
}
