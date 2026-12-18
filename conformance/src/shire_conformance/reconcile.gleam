//// The reconciliation alone: a system run to rest reconciles clean, with
//// the work set aside for a person listed apart, and each kind of
//// violation is found when its situation is written straight through the
//// backend's port, past the system that would never write it. Every test
//// runs on each backend.

import gleam/dynamic
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import shire.{Applied}
import shire/backend.{
  type Backend, Answer, Arm, Commit, Decided, Line, WasApplied,
}
import shire/contract
import shire/memory
import shire/storage
import shire/system.{type StateMachine, type System}
import shire/work.{type LineId, Deliver, LineId, TimerId, Track}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/counter
import shire_conformance/support/holds
import shire_conformance/support/ids
import shire_conformance/support/ledger
import shire_conformance/support/listing
import shire_conformance/support/notices
import shire_conformance/support/orders
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/picky
import shire_conformance/support/reads
import shire_conformance/support/tabs

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_system_at_rest_reconciles_clean_and_lists_what_is_aside),
    scenario.of(a_line_passed_without_its_turn_is_lost),
    scenario.of(a_call_passed_without_its_result_stored_is_lost),
    scenario.of(an_ask_whose_turn_is_recorded_without_its_answer_is_unanswered),
    scenario.of(an_ask_answered_twice_is_found),
    scenario.of(an_answer_with_no_ask_is_found),
    scenario.of(an_answer_written_outside_the_asks_turn_is_found),
    scenario.of(a_timer_past_due_beyond_the_grace_is_overdue),
    scenario.of(a_timer_spent_without_its_firing_is_found),
    scenario.of(a_skip_that_did_not_pass_the_line_is_found),
    scenario.of(a_line_nobody_reads_is_found),
    scenario.of(a_broken_invariant_is_found_with_what_and_where),
    scenario.of(a_state_that_cannot_be_read_is_found),
    scenario.of(a_view_reads_every_partition_a_turn_wrote),
  ]
}

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

type World {
  World(
    system: System(Origin),
    backend: Backend,
    clock: memory.Clock,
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
    orders: StateMachine(
      orders.State,
      orders.Command,
      orders.Timer,
      Nil,
      orders.Refusal,
      Origin,
    ),
    holds: StateMachine(
      holds.State,
      holds.Command,
      holds.Timer,
      holds.Answer,
      holds.Refusal,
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
  )
}

/// Tabs heard by a counter and a picky listener, telling a ledger; orders
/// asking holds; notices calling a mailer. The tab "bad" cannot be read
/// back by the counter's storage.
fn world(rig: Rig) -> World {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let counted = rig.storage(rig, fn(_) { counter.initial() })
  let unreadable_bad =
    storage.Storage(..counted, load: fn(turn, need) {
      case contract.partition_text(storage.partition(turn)) {
        "bad" -> Error(storage.Unreadable("a value of another shape"))
        _ -> counted.load(turn, need)
      }
    })
  let #(plan, counter) =
    system.add(plan, counter.definition("counter", "tabs", unreadable_bad))
  let #(plan, _) =
    system.add(
      plan,
      picky.definition(
        "picky",
        tabs.added("tabs"),
        rig.storage(rig, fn(_) { picky.initial() }),
      ),
    )
  let #(plan, _) =
    system.add(plan, ledger.definition(rig.storage(rig, fn(_) { [] })))
  let #(plan, orders) =
    system.add(
      plan,
      orders.definition(rig.storage(rig, fn(_) { orders.initial() })),
    )
  let #(plan, holds) =
    system.add(
      plan,
      holds.definition(rig.storage(rig, fn(_) { holds.initial() })),
    )
  let #(plan, notices) =
    system.add(
      plan,
      notices.definition(rig.storage(rig, fn(_) { notices.initial() })),
    )
  let plan =
    system.performs(plan, notices.mailer(), with: fn(_, text) {
      system.Finished(Ok("receipt:" <> text))
    })
  let options =
    system.Options(
      ..system.defaults(),
      max_attempts: 2,
      pause: duration.seconds(1),
      longest_pause: duration.seconds(8),
      claim: duration.seconds(30),
    )
  let assert Ok(started) = system.start_with(plan, on: backend, options:)
  let assert Ok(tabs) = system.get(started, tabs)
  let assert Ok(counter) = system.get(started, counter)
  let assert Ok(orders) = system.get(started, orders)
  let assert Ok(holds) = system.get(started, holds)
  let assert Ok(notices) = system.get(started, notices)
  World(started, backend, clock, tabs, counter, orders, holds, notices)
}

fn send(
  state_machine: StateMachine(s, c, sg, answer, r, Origin),
  id: String,
  command: c,
) -> Nil {
  let assert Applied(_) =
    system.send(state_machine, contract.id(id), origin.a_test(), command)
  Nil
}

fn grace() {
  duration.minutes(1)
}

fn report(world: World, invariants: List(system.Invariant)) -> system.Report {
  let assert Ok(report) = system.reconcile(world.system, grace(), invariants)
  report
}

fn violations(world: World) -> List(system.Violation) {
  report(world, []).violations
}

fn line(state_machine: String, partition: String, seq: Int) -> LineId {
  LineId(contract.name(state_machine), contract.partition(partition), seq)
}

/// Commit a turn in a partition of a state machine straight through the port.
fn commit(
  world: World,
  state_machine: String,
  partition: String,
  ending: backend.Ending,
) -> Nil {
  let assert Ok(_) =
    world.backend.turn(
      contract.name(state_machine),
      contract.partition(partition),
      backend.Entry(contract.id("forged"), backend.Unguarded),
      fn(_) { #(ending, dynamic.nil()) },
    )
  Nil
}

/// Everything the world does, run to rest: facts heard, one set aside and
/// parked, one crashing on every try; an ask answered; a call performed;
/// timers armed for later.
fn busy(world: World) -> Nil {
  send(world.tabs, "o1", tabs.Open("t1"))
  send(world.tabs, "a1", tabs.Add("t1", 5))
  // The picky listener sets 60 aside: parked at once.
  send(world.tabs, "a2", tabs.Add("t1", 60))
  send(world.holds, "l1", holds.SetLimit("acc", 100))
  send(world.orders, "s1", orders.Start("acc", "acc", 10))
  send(world.notices, "n1", notices.Send("n1", "hello"))
  listing.settle(world.system)
  Nil
}

fn a_system_at_rest_reconciles_clean_and_lists_what_is_aside(rig: Rig) {
  let world = world(rig)
  busy(world)
  // The counter crashes on 13 on every try, until it is parked.
  send(world.tabs, "o2", tabs.Open("t2"))
  send(world.tabs, "a3", tabs.Add("t2", 13))
  listing.settle(world.system)
  let found = report(world, [])
  assert found.violations == []
  // What the picky listener set aside is with a person, not a violation.
  assert list.map(found.parked, fn(parked) { parked.work })
    == [Deliver(contract.name("picky"), line("tabs", "t1", 4))]
  assert found.skipped == []
  // The counter's first try crashed and waits for its pause.
  assert list.map(found.trying, fn(trying) { trying.work })
    == [Deliver(contract.name("counter"), line("tabs", "t2", 2))]
  // Skipped work is with a person too.
  let assert [parked] = found.parked
  let assert Ok(Nil) =
    system.skip(world.system, parked.work, by: "ana", because: "too much")
  let after = report(world, [])
  assert after.violations == []
  assert after.parked == []
  assert list.map(after.skipped, fn(skipped) { skipped.work }) == [parked.work]
}

fn a_line_passed_without_its_turn_is_lost(rig: Rig) {
  let world = world(rig)
  send(world.tabs, "o1", tabs.Open("t1"))
  send(world.tabs, "a1", tabs.Add("t1", 5))
  // The counter's place moves past the fact, which it never applied: the
  // fact is offered, then passed with no turn.
  let fact = line("tabs", "t1", 2)
  let _ = listing.pending(world.system)
  let assert Ok(True) = world.backend.advance(contract.name("counter"), fact)
  assert list.contains(
    violations(world),
    system.LineLost(contract.name("counter"), fact),
  )
}

fn a_call_passed_without_its_result_stored_is_lost(rig: Rig) {
  let world = world(rig)
  send(world.notices, "n1", notices.Send("n1", "hello"))
  let call = line("notices", "n1", 1)
  // A turn that makes the call done and stores no result, as a bug would.
  let assert Ok(_) =
    world.backend.turn(
      contract.name("notices"),
      contract.partition("n1"),
      backend.Entry(contract.id("forged"), backend.Storing(call)),
      fn(_) {
        #(
          Commit(
            record: Decided(
              contract.id("forged"),
              "",
              WasApplied(""),
              backend.Direct("a forger|it forges"),
              timestamp.from_unix_seconds(0),
            ),
            lines: [],
            timers: [],
            owes: option.None,
            settled: [],
          ),
          dynamic.nil(),
        )
      },
    )
  assert violations(world) == [system.LineLost(contract.name("notices"), call)]
}

fn an_ask_whose_turn_is_recorded_without_its_answer_is_unanswered(rig: Rig) {
  let world = world(rig)
  send(world.holds, "l1", holds.SetLimit("acc", 100))
  send(world.orders, "s1", orders.Start("acc", "acc", 10))
  let ask = line("orders", "acc", 1)
  // The holds record the ask's delivery and write no answer.
  let delivery = ids.of(Deliver(contract.name("holds"), ask), into: "acc")
  commit(
    world,
    "holds",
    "acc",
    Commit(
      record: Decided(
        delivery,
        "d",
        WasApplied(""),
        backend.Direct("a forger|it forges"),
        timestamp.from_unix_seconds(0),
      ),
      lines: [],
      timers: [],
      owes: option.None,
      settled: [],
    ),
  )
  assert violations(world) == [system.Unanswered(ask)]
}

fn an_ask_answered_twice_is_found(rig: Rig) {
  let world = world(rig)
  send(world.holds, "l1", holds.SetLimit("acc", 100))
  send(world.orders, "s1", orders.Start("acc", "acc", 10))
  listing.settle(world.system)
  assert violations(world) == []
  let ask = line("orders", "acc", 1)
  let delivery = ids.of(Deliver(contract.name("holds"), ask), into: "acc")
  commit(
    world,
    "holds",
    "acc",
    Commit(
      record: Decided(
        contract.id("again"),
        "d",
        WasApplied(""),
        backend.Direct("a forger|it forges"),
        timestamp.from_unix_seconds(0),
      ),
      lines: [Line(delivery, Answer(ask:, came: contract.Answered("done")))],
      timers: [],
      owes: option.None,
      settled: [],
    ),
  )
  assert violations(world)
    == [
      system.AnsweredTwice(ask, [
        line("holds", "acc", 1),
        line("holds", "acc", 2),
      ]),
    ]
}

fn an_answer_with_no_ask_is_found(rig: Rig) {
  let world = world(rig)
  let nothing = line("orders", "acc", 7)
  commit(
    world,
    "holds",
    "acc",
    Commit(
      record: Decided(
        contract.id("stray"),
        "d",
        WasApplied(""),
        backend.Direct("a forger|it forges"),
        timestamp.from_unix_seconds(0),
      ),
      lines: [
        Line(
          contract.id("stray"),
          Answer(ask: nothing, came: contract.Answered("x")),
        ),
      ],
      timers: [],
      owes: option.None,
      settled: [],
    ),
  )
  assert violations(world) == [system.AnswerWithoutAsk(line("holds", "acc", 1))]
}

fn an_answer_written_outside_the_asks_turn_is_found(rig: Rig) {
  let world = world(rig)
  send(world.holds, "l1", holds.SetLimit("acc", 100))
  send(world.orders, "s1", orders.Start("acc", "acc", 10))
  let ask = line("orders", "acc", 1)
  // An answer line to a real ask, by a turn that did not take the ask.
  commit(
    world,
    "holds",
    "acc",
    Commit(
      record: Decided(
        contract.id("other"),
        "d",
        WasApplied(""),
        backend.Direct("a forger|it forges"),
        timestamp.from_unix_seconds(0),
      ),
      lines: [
        Line(
          contract.id("other"),
          Answer(ask:, came: contract.Answered("done")),
        ),
      ],
      timers: [],
      owes: option.None,
      settled: [],
    ),
  )
  assert violations(world) == [system.AnswerWithoutAsk(line("holds", "acc", 1))]
}

fn a_timer_past_due_beyond_the_grace_is_overdue(rig: Rig) {
  let world = world(rig)
  send(world.holds, "l1", holds.SetLimit("acc", 100))
  send(world.holds, "p1", holds.Place("acc", "h1", 10))
  let expire =
    TimerId(
      contract.name("holds"),
      contract.partition("acc"),
      holds.timers().encode(holds.Lapse("h1")),
      1,
    )
  let due = timestamp.add(t0(), duration.minutes(30))
  // Due, within the grace: not yet a violation.
  memory.set(world.clock, to: timestamp.add(due, duration.seconds(30)))
  assert violations(world) == []
  memory.set(world.clock, to: timestamp.add(due, duration.minutes(2)))
  assert violations(world) == [system.TimerOverdue(expire, due)]
  // Fired, it is not.
  listing.settle(world.system)
  assert violations(world) == []
}

fn a_timer_spent_without_its_firing_is_found(rig: Rig) {
  let world = world(rig)
  commit(
    world,
    "holds",
    "acc",
    Commit(
      record: Decided(
        contract.id("arm"),
        "d",
        WasApplied(""),
        backend.Direct("a forger|it forges"),
        timestamp.from_unix_seconds(0),
      ),
      lines: [],
      timers: [Arm("lapse|h1", t0())],
      owes: option.None,
      settled: [],
    ),
  )
  let timer =
    TimerId(contract.name("holds"), contract.partition("acc"), "lapse|h1", 1)
  // Spent by a commit that records another id than its firing's.
  commit(
    world,
    "holds",
    "acc",
    Commit(
      record: Decided(
        contract.id("not-the-firing"),
        "d",
        WasApplied(""),
        backend.Direct("a forger|it forges"),
        timestamp.from_unix_seconds(0),
      ),
      lines: [],
      timers: [backend.Spend("lapse|h1", 1)],
      owes: option.None,
      settled: [],
    ),
  )
  assert violations(world) == [system.TimerSpent(timer)]
}

fn a_skip_that_did_not_pass_the_line_is_found(rig: Rig) {
  let world = world(rig)
  send(world.tabs, "o1", tabs.Open("t1"))
  send(world.tabs, "a1", tabs.Add("t1", 5))
  // The counter's place waits at the line it reads.
  let _ = listing.pending(world.system)
  let work = Deliver(contract.name("counter"), line("tabs", "t1", 2))
  // Recorded as skipped, but the place never moved.
  let assert Ok(Nil) =
    world.backend.keep_track(
      work,
      Track(1, 1, None, None, work.Skipped("ana", "why", t0())),
    )
  assert list.contains(violations(world), system.SkipNotPassed(work))
}

fn a_line_nobody_reads_is_found(rig: Rig) {
  let world = world(rig)
  send(world.tabs, "o1", tabs.Open("t1"))
  // A system with a reader named "nowhere" told it, then started again
  // without it.
  let #(plan, with_nowhere) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
  let plan = ledger.joins_as(plan, "nowhere", rig.storage(rig, fn(_) { [] }))
  let assert Ok(before) = system.start(plan, on: world.backend)
  let assert Ok(told) = system.get(before, with_nowhere)
  send(told, "c1", tabs.Copy("t1", "nowhere", "e"))
  assert violations(world)
    == [
      system.NobodyReads(system.TellUnread(
        line("tabs", "t1", 1),
        contract.name("nowhere"),
      )),
    ]
}

fn a_broken_invariant_is_found_with_what_and_where(rig: Rig) {
  let world = world(rig)
  busy(world)
  let tabs_view = system.view(of: world.tabs, by: reads.state)
  // The counter's state of each tab, read beside the tab's.
  let counted_view =
    system.view(of: world.tabs, by: fn(tabs, partition) {
      use tab <- result.try(reads.state(tabs, partition))
      use counted <- result.map(reads.state(world.counter, partition))
      #(tab, counted)
    })
  let counted_all =
    system.invariant(
      named: "the counter counted every amount added",
      over: counted_view,
      check: fn(tabs) {
        list.filter_map(tabs, fn(one) {
          let #(partition, #(tab, state)) = one
          case tab.total == list.fold(state.seen, 0, fn(a, b) { a + b }) {
            True -> Error(Nil)
            False -> Ok("tab " <> contract.partition_text(partition))
          }
        })
      },
    )
  let never =
    system.invariant(
      named: "no tab holds anything",
      over: tabs_view,
      check: fn(tabs) {
        list.filter_map(tabs, fn(one) {
          let #(partition, tab) = one
          case tab.total {
            0 -> Error(Nil)
            _ -> Ok("tab " <> contract.partition_text(partition))
          }
        })
      },
    )
  assert report(world, [counted_all, never]).violations
    == [system.Broken("no tab holds anything", "tab t1")]
}

fn a_state_that_cannot_be_read_is_found(rig: Rig) {
  let world = world(rig)
  // A partition "bad" the counter wrote, whose state its storage cannot
  // read.
  commit(
    world,
    "counter",
    "bad",
    Commit(
      record: Decided(
        contract.id("bad"),
        "d",
        WasApplied(""),
        backend.Direct("a test|it writes"),
        timestamp.from_unix_seconds(0),
      ),
      lines: [],
      timers: [],
      owes: option.None,
      settled: [],
    ),
  )
  let view = system.view(of: world.counter, by: reads.state)
  let anything = system.invariant(named: "any", over: view, check: fn(_) { [] })
  assert report(world, [anything]).violations
    == [
      system.StateUnreadable(
        contract.name("counter"),
        contract.partition("bad"),
        "a value of another shape",
      ),
    ]
}

fn a_view_reads_every_partition_a_turn_wrote(rig: Rig) {
  let world = world(rig)
  let view = system.view(of: world.tabs, by: reads.state)
  assert system.look(view) == Ok([])
  send(world.tabs, "o1", tabs.Open("t1"))
  send(world.tabs, "o9", tabs.Open("t9"))
  send(world.tabs, "a9", tabs.Add("t9", 4))
  // Named by no one, each partition written is read, in key order.
  assert system.look(view)
    == Ok([
      #(contract.partition("t1"), tabs.Tab(open: True, total: 0)),
      #(contract.partition("t9"), tabs.Tab(open: True, total: 4)),
    ])
}
