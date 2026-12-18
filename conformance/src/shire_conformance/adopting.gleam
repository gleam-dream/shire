//// Code outside a state machine hands it an outside event as the command
//// itself, sent under the id of the event's origin, so that the event and
//// what the state machine writes of it cannot come apart: at every crash
//// a send leaves nothing or everything (the state, the fact announced),
//// and sending again applies it once and answers as the first time. A
//// table that existing code reads, kept by a listener that hears the
//// fact, may lag but never disagrees, and holds each fact once however
//// often it is delivered.

import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import shire.{Applied, NotWritten, Unavailable, Unknown}
import shire/backend.{type Backend}
import shire/contract
import shire/memory
import shire/simulation.{LoseCommit, LoseReply, NoAnswer, RefuseTurn}
import shire/system.{type StateMachine}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/approvals.{Approve}
import shire_conformance/support/joined
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/reads

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(an_outside_event_sent_as_its_command_is_all_or_nothing),
    scenario.of(a_listeners_table_holds_each_fact_once_however_delivered),
    scenario.of(a_listeners_table_never_disagrees_whatever_fails),
  ]
}

type World {
  World(
    system: system.System(Origin),
    clock: memory.Clock,
    faulty: simulation.Faulty,
    approvals: StateMachine(
      approvals.State,
      approvals.Command,
      shire.NoTimer,
      Nil,
      approvals.Refusal,
      Origin,
    ),
    listing: StateMachine(
      approvals.State,
      shire.NoCommand,
      shire.NoTimer,
      Nil,
      Nil,
      Origin,
    ),
  )
}

fn world(rig: Rig) -> World {
  let clock = memory.clock(at: timestamp.from_unix_seconds(0))
  let #(backend, faulty) = simulation.faulty(rig.backend(rig, clock))
  let #(plan, approvals_handle) =
    system.plan(origins: origin.codec())
    |> system.add(approvals.definition(rig.storage(rig, fn(_) { [] })))
  let #(plan, listing_handle) =
    system.add(plan, approvals.listing(rig.storage(rig, fn(_) { [] })))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(approvals) = system.get(started, approvals_handle)
  let assert Ok(listing) = system.get(started, listing_handle)
  World(system: started, clock:, faulty:, approvals:, listing:)
}

/// What the approvals state machine wrote of a run: its state, and the
/// facts it announced of the run.
fn written(world: World, run: String) -> #(List(String), List(String)) {
  let assert Ok(state) = reads.state(world.approvals, contract.partition(run))
  let assert Ok(page) =
    system.facts(
      world.system,
      approvals.approved(),
      after: contract.beginning(),
      at_most: 100,
    )
  let facts =
    list.filter_map(page.facts, fn(envelope) {
      case envelope.fact {
        #(of, by) if of == run -> Ok(by)
        _ -> Error(Nil)
      }
    })
  #(state, facts)
}

fn listed(world: World, run: String) -> List(String) {
  let assert Ok(listed) = reads.state(world.listing, contract.partition(run))
  listed
}

/// An approval given on a screen is the command, sent under the screen's
/// own id for it. A crash before the turn writes, a commit lost on its
/// way, or a reply lost after the commit: the send leaves nothing or
/// everything, the state and the fact, never one without the other; sent
/// again under the same id, it applies once and answers as the first time.
fn an_outside_event_sent_as_its_command_is_all_or_nothing(rig: Rig) {
  let world = world(rig)
  let send = fn(screen_id, run) {
    system.send(
      world.approvals,
      contract.id(screen_id),
      origin.a_test(),
      Approve(run:, by: "ana"),
    )
  }
  let crashes = [
    #("r-before", RefuseTurn(NoAnswer), fn(answer) {
      answer == NotWritten(Unavailable)
    }),
    #("r-commit", LoseCommit, fn(answer) {
      case answer {
        Unknown(_) -> True
        _ -> False
      }
    }),
    #("r-reply", LoseReply, fn(answer) {
      case answer {
        Unknown(_) -> True
        _ -> False
      }
    }),
  ]
  list.each(crashes, fn(crash) {
    let #(run, fault, as_told) = crash
    let screen_id = "screen-approval-" <> run
    simulation.inject(world.faulty, [fault])
    let answer = send(screen_id, run)
    assert as_told(answer)
    let #(state, facts) = written(world, run)
    assert state == facts
    assert state == [] || state == ["ana"]
    // Sent again under the screen's id: applied once, the same answer
    // every time after.
    assert send(screen_id, run) == Applied(Nil)
    assert send(screen_id, run) == Applied(Nil)
    assert written(world, run) == #(["ana"], ["ana"])
    // The listing hears it in a turn of its own: it may lag, never
    // disagree, and holds it once.
    let lagging = listed(world, run)
    assert lagging == [] || lagging == ["ana"]
    let assert Ok(_) = system.settle(world.system)
    assert listed(world, run) == ["ana"]
  })
  simulation.close(world.faulty)
}

/// The listing's turn of a fact is recorded under an id derived from the
/// fact's line: a delivery whose commit is lost writes nothing and is
/// tried again; one whose reply is lost wrote, and its retry is taken as
/// done. Either way the table holds the fact once.
fn a_listeners_table_holds_each_fact_once_however_delivered(rig: Rig) {
  let world = world(rig)
  let approve = fn(screen_id, by) {
    system.send(
      world.approvals,
      contract.id(screen_id),
      origin.a_test(),
      Approve(run: "r1", by:),
    )
  }
  assert approve("s1", "ana") == Applied(Nil)
  simulation.inject(world.faulty, [LoseCommit])
  let assert Ok(_) = system.settle(world.system)
  assert listed(world, "r1") == []
  memory.advance(world.clock, by: duration.minutes(10))
  let assert Ok(_) = system.settle(world.system)
  assert listed(world, "r1") == ["ana"]

  assert approve("s2", "bea") == Applied(Nil)
  simulation.inject(world.faulty, [LoseReply])
  let assert Ok(_) = system.settle(world.system)
  assert listed(world, "r1") == ["ana", "bea"]
  memory.advance(world.clock, by: duration.minutes(10))
  let assert Ok(_) = system.settle(world.system)
  assert listed(world, "r1") == ["ana", "bea"]
  assert system.pending(world.system, at_most: 10) == Ok([])
  simulation.close(world.faulty)
}

/// Every fault, at random: callers who send until they know, a caller who
/// may give up when told nothing was written, deliveries lost and taken
/// twice, copies that die with the work they took. At every step each
/// run's listing is the start of who approved it, each approval once; at
/// the end, all of it; and the end is the run's in order without faults,
/// but for the order of approvals of one run given at once.
fn a_listeners_table_never_disagrees_whatever_fails(rig: Rig) {
  let seeds = case rig.name(rig) == memory.kind {
    True -> 60
    False -> 3
  }
  int.range(from: 1, to: seeds + 1, with: Nil, run: fn(_, seed) {
    let ran =
      simulation.run_on(
        approving(rig),
        on: fn(clock) { rig.backend(rig, clock) },
        seed:,
        faults: simulation.every_fault(),
        budget: 4000,
      )
    case ran {
      Ok(_) -> Nil
      Error(failed) -> panic as simulation.describe(failed)
    }
  })
}

fn sorted(state_machine, partition) {
  reads.state(state_machine, partition)
  |> result.map(list.sort(_, string.compare))
}

fn approving(rig: Rig) -> fn(Backend) -> simulation.Scenario(Origin) {
  fn(backend) {
    let #(plan, approvals_handle) =
      system.plan(origins: origin.codec())
      |> system.add(approvals.definition(rig.storage(rig, fn(_) { [] })))
    let #(plan, listing_handle) =
      system.add(plan, approvals.listing(rig.storage(rig, fn(_) { [] })))
    let assert Ok(started) =
      system.start_with(
        plan,
        on: backend,
        options: system.Options(
          ..system.defaults(),
          max_attempts: 3,
          pause: duration.seconds(1),
          longest_pause: duration.seconds(30),
          claim: duration.seconds(30),
        ),
      )
    let assert Ok(approvals) = system.get(started, approvals_handle)
    let assert Ok(listing) = system.get(started, listing_handle)
    let give = fn(n, run, by) {
      simulation.send(
        approvals,
        "screen-" <> int.to_string(n),
        origin.a_test(),
        Approve(run:, by:),
      )
    }
    let script = [
      give(1, "r1", "ana"),
      give(2, "r1", "bea"),
      give(3, "r2", "ana"),
      simulation.attempt(
        approvals,
        "screen-4",
        origin.a_test(),
        Approve(run: "r2", by: "cid"),
      ),
      give(5, "r1", ""),
      give(6, "r1", "dan"),
      give(7, "r2", "eve"),
    ]
    let both =
      system.both(
        system.view(of: approvals, by: reads.state),
        system.view(of: listing, by: reads.state),
      )
    let agree = fn(at_end: Bool) {
      fn(both) {
        let #(given, heard) = both
        joined.union([joined.keys(given), joined.keys(heard)])
        |> list.filter_map(fn(run) {
          let given = joined.at(given, run, [])
          let heard = joined.at(heard, run, [])
          let once = list.length(list.unique(given)) == list.length(given)
          let start = list.take(given, list.length(heard)) == heard
          let all = !at_end || heard == given
          case once && start && all {
            True -> Error(Nil)
            False ->
              Ok(
                "run "
                <> run
                <> ": given "
                <> string.inspect(given)
                <> ", listed "
                <> string.inspect(heard),
              )
          }
        })
      }
    }
    simulation.scenario(started, script)
    |> simulation.always(system.invariant(
      named: "each approval applies once, and its listing never disagrees",
      over: both,
      check: agree(False),
    ))
    |> simulation.finally(system.invariant(
      named: "every approval applied is listed",
      over: both,
      check: agree(True),
    ))
    // Two people approving one run at once may be applied in either
    // order: the end is the run's in order but for that.
    |> simulation.order_insensitive(system.both(
      system.view(of: approvals, by: sorted),
      system.view(of: listing, by: sorted),
    ))
  }
}
