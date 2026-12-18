//// The fault wrapper around a backend: each fault armed is injected into
//// the next operation it matches, and reported as injected; nothing else
//// changes.

import gleam/erlang/process
import gleam/list
import gleam/option
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import shire.{Applied, Busy, NotWritten, Unavailable, Unknown}
import shire/backend.{type Backend}
import shire/contract
import shire/memory
import shire/simulation.{
  Advance, AnswerUncertain, CrashAfterPerforming, Fail, Line, LockBusy,
  LoseAnswer, LoseCommit, LoseReply, NoAnswer, Note, RefuseTurn, Survey,
  TakeLong,
}
import shire/system.{type StateMachine, type System, Settled}
import shire/work.{Deliver, LineId}
import shire_conformance/support/counter
import shire_conformance/support/ledger
import shire_conformance/support/listing
import shire_conformance/support/notices
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/reads
import shire_conformance/support/tabs

type World {
  World(
    system: System(Origin),
    inner: Backend,
    clock: memory.Clock,
    faulty: simulation.Faulty,
    tabs: StateMachine(
      tabs.Tab,
      tabs.Command,
      tabs.Timer,
      Nil,
      tabs.Refusal,
      Origin,
    ),
    counter: StateMachine(
      counter.State,
      counter.Command,
      counter.Timer,
      Nil,
      counter.Refusal,
      Origin,
    ),
    notices: StateMachine(
      notices.State,
      notices.Command,
      shire.NoTimer,
      Nil,
      notices.Refusal,
      Origin,
    ),
    mailed: process.Subject(String),
  )
}

fn world() -> World {
  let clock = memory.clock(at: timestamp.from_unix_seconds(0))
  let inner = memory.backend(clock)
  let #(wrapped, faulty) = simulation.faulty(inner)
  let mailed = process.new_subject()
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      memory.storage(fn(_) { tabs.initial() }),
    ))
  let #(plan, counter) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        memory.storage(fn(_) { counter.initial() }),
      ),
    )
  let #(plan, _) =
    system.add(plan, ledger.definition(memory.storage(fn(_) { [] })))
  let #(plan, notices) =
    system.add(
      plan,
      notices.definition(memory.storage(fn(_) { notices.initial() })),
    )
  let plan =
    system.performs(plan, notices.mailer(), with: fn(_, text) {
      process.send(mailed, text)
      system.Finished(Ok("receipt:" <> text))
    })
  let assert Ok(started) = system.start(plan, on: wrapped)
  let started = simulation.calls(started, faulty)
  let assert Ok(tabs) = system.get(started, tabs)
  let assert Ok(counter) = system.get(started, counter)
  let assert Ok(notices) = system.get(started, notices)
  World(started, inner, clock, faulty, tabs, counter, notices, mailed)
}

fn recorded(
  world: World,
  state_machine: String,
  partition: String,
  id: String,
) {
  let assert Ok(found) =
    world.inner.recorded(
      contract.name(state_machine),
      contract.partition(partition),
      contract.id(id),
    )
  found
}

fn mailed(world: World) -> Int {
  list.length(drain(world.mailed, []))
}

fn drain(subject, got) {
  case process.receive(subject, 0) {
    Ok(one) -> drain(subject, [one, ..got])
    Error(Nil) -> got
  }
}

pub fn a_lost_reply_commits_and_answers_unknown_test() {
  let world = world()
  simulation.inject(world.faulty, [LoseReply])
  let assert Unknown(_) =
    system.send(world.tabs, contract.id("o1"), origin.a_test(), tabs.Open("t1"))
  assert simulation.injected(world.faulty) == [LoseReply]
  let assert option.Some(_) = recorded(world, "tabs", "t1", "o1")
  // Asked again under the same id, it answers as the first time.
  assert system.send(
      world.tabs,
      contract.id("o1"),
      origin.a_test(),
      tabs.Open("t1"),
    )
    == Applied(Nil)
  assert simulation.injected(world.faulty) == []
}

pub fn a_lost_commit_writes_nothing_and_answers_unknown_test() {
  let world = world()
  simulation.inject(world.faulty, [LoseCommit])
  let assert Unknown(shire.CommitUnanswered(_)) =
    system.send(world.tabs, contract.id("o1"), origin.a_test(), tabs.Open("t1"))
  assert simulation.injected(world.faulty) == [LoseCommit]
  assert recorded(world, "tabs", "t1", "o1") == option.None
  // Asked again under the same id, it runs, once.
  assert system.send(
      world.tabs,
      contract.id("o1"),
      origin.a_test(),
      tabs.Open("t1"),
    )
    == Applied(Nil)
  assert system.send(
      world.tabs,
      contract.id("o1"),
      origin.a_test(),
      tabs.Open("t1"),
    )
    == Applied(Nil)
  assert reads.state(world.tabs, contract.partition("t1"))
    == Ok(tabs.Tab(open: True, total: 0))
}

pub fn bookkeeping_whose_answer_is_lost_was_written_all_the_same_test() {
  let world = world()
  assert system.send(
      world.tabs,
      contract.id("o1"),
      origin.a_test(),
      tabs.Open("t1"),
    )
    == Applied(Nil)
  assert system.send(
      world.tabs,
      contract.id("a1"),
      origin.a_test(),
      tabs.Add("t1", 5),
    )
    == Applied(Nil)
  let fact =
    Deliver(
      contract.name("counter"),
      LineId(contract.name("tabs"), contract.partition("t1"), 2),
    )
  simulation.inject(world.faulty, [LoseAnswer(Note)])
  let assert Error(_) = system.pending(world.system, at_most: 1000)
  assert simulation.injected(world.faulty) == [LoseAnswer(Note)]
  // The lines were noted and the marks moved though the answer was lost:
  // the line is offered all the same, once.
  assert list.contains(listing.pending(world.system), fact)
  assert system.perform(world.system, fact) == Settled
  assert listing.perform(world.system, fact) == system.Stale
  let assert Ok(state) = reads.state(world.counter, contract.partition("t1"))
  assert state.seen == [5]
}

pub fn a_refused_turn_writes_nothing_test() {
  let world = world()
  simulation.inject(world.faulty, [RefuseTurn(LockBusy)])
  assert system.send(
      world.tabs,
      contract.id("o1"),
      origin.a_test(),
      tabs.Open("t1"),
    )
    == NotWritten(Busy)
  simulation.inject(world.faulty, [RefuseTurn(NoAnswer)])
  assert system.send(
      world.tabs,
      contract.id("o1"),
      origin.a_test(),
      tabs.Open("t1"),
    )
    == NotWritten(Unavailable)
  assert simulation.injected(world.faulty)
    == [RefuseTurn(LockBusy), RefuseTurn(NoAnswer)]
  assert recorded(world, "tabs", "t1", "o1") == option.None
}

pub fn a_delivery_whose_commit_reply_is_lost_is_not_delivered_again_test() {
  let world = world()
  assert system.send(
      world.tabs,
      contract.id("o1"),
      origin.a_test(),
      tabs.Open("t1"),
    )
    == Applied(Nil)
  assert system.send(
      world.tabs,
      contract.id("a1"),
      origin.a_test(),
      tabs.Add("t1", 5),
    )
    == Applied(Nil)
  let fact =
    Deliver(
      contract.name("counter"),
      LineId(contract.name("tabs"), contract.partition("t1"), 2),
    )
  simulation.inject(world.faulty, [LoseReply])
  let assert system.Retrying(work.Unknown(_), _) =
    listing.perform(world.system, fact)
  assert simulation.injected(world.faulty) == [LoseReply]
  // Its turn committed, and moved the place in the same commit: the line
  // is not offered again, and performing it runs nothing.
  assert !list.contains(listing.pending(world.system), fact)
  assert listing.perform(world.system, fact) == system.Stale
  let assert Ok(state) = reads.state(world.counter, contract.partition("t1"))
  assert state.seen == [5]
}

pub fn a_failed_read_is_a_store_failure_test() {
  let world = world()
  simulation.inject(world.faulty, [Fail(Survey)])
  let assert Error(_) = system.pending(world.system, at_most: 1000)
  assert simulation.injected(world.faulty) == [Fail(Survey)]
  let assert Ok(_) = system.pending(world.system, at_most: 1000)
}

pub fn an_outside_unsure_and_slow_test() {
  let world = world()
  assert system.send(
      world.notices,
      contract.id("n1"),
      origin.a_test(),
      notices.Send("n1", "hi"),
    )
    == Applied(Nil)
  let call =
    work.Call(LineId(contract.name("notices"), contract.partition("n1"), 1))
  simulation.inject(world.faulty, [AnswerUncertain])
  assert listing.perform(world.system, call) == Settled
  assert listing.settle(world.system) == 1
  assert mailed(world) == 1
  let assert Ok(notices.Unsure(_)) =
    reads.state(world.notices, contract.partition("n1"))
  assert system.send(
      world.notices,
      contract.id("n2"),
      origin.a_test(),
      notices.Send("n2", "hi"),
    )
    == Applied(Nil)
  let call =
    work.Call(LineId(contract.name("notices"), contract.partition("n2"), 1))
  // Taking long, with nothing done meanwhile, it answers as it would.
  simulation.inject(world.faulty, [TakeLong(duration.minutes(1))])
  assert listing.perform(world.system, call) == Settled
  assert listing.settle(world.system) == 1
  assert mailed(world) == 1
  assert reads.state(world.notices, contract.partition("n2"))
    == Ok(notices.Sent("receipt:hi"))
  assert simulation.injected(world.faulty)
    == [AnswerUncertain, TakeLong(duration.minutes(1))]
}

pub fn an_outside_that_crashes_after_performing_is_uncertain_test() {
  let world = world()
  assert system.send(
      world.notices,
      contract.id("n1"),
      origin.a_test(),
      notices.Send("n1", "hi"),
    )
    == Applied(Nil)
  let call =
    work.Call(LineId(contract.name("notices"), contract.partition("n1"), 1))
  simulation.inject(world.faulty, [CrashAfterPerforming])
  assert listing.perform(world.system, call) == Settled
  assert mailed(world) == 1
  assert simulation.injected(world.faulty) == [CrashAfterPerforming]
  // The crash is the call's result: uncertain, and never performed again.
  assert listing.settle(world.system) == 1
  let assert Ok(notices.Unsure(reason)) =
    reads.state(world.notices, contract.partition("n1"))
  assert string.contains(reason, "injected: crashed after performing")
  memory.advance(world.clock, by: duration.hours(1))
  assert listing.settle(world.system) == 0
  assert mailed(world) == 0
}

pub fn a_fault_not_injected_is_dropped_test() {
  let world = world()
  simulation.inject(world.faulty, [Fail(Advance)])
  assert simulation.injected(world.faulty) == []
  // Dropped: it no longer applies.
  assert system.send(
      world.tabs,
      contract.id("o1"),
      origin.a_test(),
      tabs.Open("t1"),
    )
    == Applied(Nil)
  listing.settle(world.system)
  assert simulation.injected(world.faulty) == []
}

pub fn settle_says_so_when_the_store_does_not_answer_for_a_piece_test() {
  let world = world()
  assert system.send(
      world.tabs,
      contract.id("o1"),
      origin.a_test(),
      tabs.Open("t1"),
    )
    == Applied(Nil)
  assert system.send(
      world.tabs,
      contract.id("a1"),
      origin.a_test(),
      tabs.Add("t1", 5),
    )
    == Applied(Nil)
  // The store does not answer for the first piece: settle stops and says
  // so, and the piece is as it was.
  simulation.inject(world.faulty, [Fail(Line)])
  let assert Error(_) = system.settle(world.system)
  assert simulation.injected(world.faulty) == [Fail(Line)]
  let assert Ok([_, ..]) = system.pending(world.system, at_most: 1000)
  // Called again, it performs what was left.
  let assert Ok(performed) = system.settle(world.system)
  assert performed > 0
  assert system.pending(world.system, at_most: 1000) == Ok([])
}
