//// Delivery: nothing lost, nothing done twice. Crashes before and after a
//// commit, a lost commit, duplicates, the same id with other content,
//// what is parked for a person and what they do with it, a receiver that
//// is down, and whatever delivers coming back.

import canton.{Applied, Conflict, NotWritten, Unknown}
import canton/backend
import canton/contract
import canton/simulation
import canton/system
import canton/work
import canton_conformance/flow/app.{
  type App, InFlight, Issued, OnApproval, RefusedBy, WithAPerson, clean, limited,
}
import canton_conformance/flow/credit
import canton_conformance/flow/ledger
import canton_conformance/flow/order
import canton_conformance/flow/switch
import canton_conformance/rig.{type Rig}
import canton_conformance/scenario
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option
import gleam/string
import gleam/time/duration

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_duplicate_command_is_one_order),
    scenario.of(the_same_id_with_other_content_is_a_conflict),
    scenario.of(a_fact_said_again_is_heard_once_and_a_changed_one_parked),
    scenario.of(a_fact_parked_holds_the_later_lines_behind_it),
    scenario.of(a_lost_commit_is_unknown_and_asking_again_is_one_order),
    scenario.of(the_store_down_is_never_a_no),
    scenario.of(a_crash_before_the_commit_keeps_nothing),
    scenario.of(a_crash_after_the_commit_loses_nothing),
    scenario.of(a_crash_mid_flight_loses_and_doubles_nothing),
    scenario.of(a_repeated_failure_is_parked_after_its_tries_and_retried),
    scenario.of(skipping_an_ask_answers_its_sender_with_a_refusal),
    scenario.of(a_reply_nobody_asked_for_is_parked),
    scenario.of(a_receiver_that_is_down_is_waited_for_never_parked),
    scenario.of(whatever_delivers_comes_back_however_often_it_is_killed),
    scenario.of(two_copies_lose_no_update),
  ]
}

/// Settle, moving the clock a minute on each time, `times` times: past
/// every pause of the work tried again.
fn settle_for(s: App, times: Int) -> Nil {
  case times {
    0 -> Nil
    _ -> {
      app.wait(s, duration.minutes(1))
      settle_for(s, times - 1)
    }
  }
}

fn order_fact(id: String, amount: Int) -> order.IssuedFact {
  order.IssuedFact(id, "A", "cu", 1, amount)
}

// Duplicates and conflicts.

/// The same open twice is one order; the same verdict twice is one
/// verdict; the same order opened with other content is never taken as
/// the first. Where the reference answers it refused, canton answers it a
/// conflict: the id was used for another command.
fn a_duplicate_command_is_one_order(rig: Rig) {
  let s = app.new(rig)
  limited(s, 500)
  assert app.open(s, "i1", "cu", 150) == canton.Owed
  assert app.open(s, "i1", "cu", 150) == canton.Owed
  assert app.open(s, "i1", "cu", 151) == Conflict
  app.settle(s)
  assert app.approve(s, "i1") == canton.Owed
  assert app.approve(s, "i1") == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.posted(s, "cu") == 150
  assert app.next_number(s) == 2
  clean(s)
}

/// The same command id with other content is a conflict: never answered
/// applied as a duplicate of the first, never applied.
fn the_same_id_with_other_content_is_a_conflict(rig: Rig) {
  let s = app.new(rig)
  assert app.set_limit_as(s, "l", "cu", 100) == Applied(Nil)
  assert app.set_limit_as(s, "l", "cu", 100) == Applied(Nil)
  assert app.set_limit_as(s, "l", "cu", 50) == Conflict
  assert app.credit(s, "cu").limit == 100
}

/// The fact "issued" said again on another line is heard once by every
/// listener, which knows it by the order it is about; said again with
/// another amount, each listener's rules crash on it (a signal is never
/// refused), so it is parked for a person and never applied. A person's
/// retry is taken, runs the line again, and it parks again: never applied.
fn a_fact_said_again_is_heard_once_and_a_changed_one_parked(rig: Rig) {
  let s = app.new(rig)
  limited(s, 100)
  assert app.open(s, "i1", "cu", 35) == canton.Owed
  app.settle(s)
  app.say_issued(s, "again", order_fact("i1", 35))
  app.settle(s)
  assert app.points_of(s, "cu") == 3
  assert app.posted(s, "cu") == 35
  clean(s)
  app.say_issued(s, "changed", order_fact("i1", 95))
  app.settle(s)
  assert app.points_of(s, "cu") == 3
  assert app.posted(s, "cu") == 35
  // Set aside at once: a person's screen reads why each was parked.
  let assert option.Some(in_points) = s.points
  let assert Ok([held]) = system.parked_in(in_points)
  let changed = ledger.changed("i1", 35, 95)
  assert held.why == work.SetAside(changed)
  let assert Ok([ledger_held]) = system.parked_in(s.ledger)
  assert ledger_held.why == work.SetAside(changed)
  assert system.retry(s.system, held.work) == Ok(Nil)
  app.settle(s)
  assert app.points_of(s, "cu") == 3
  let assert [_] = app.parked(s, "points")
}

/// A fact whose first line was parked holds its place: canton delivers a
/// partition's lines in order to each reader, so the later line of the
/// same fact waits behind the parked one, never delivered, never parked
/// itself (the reference parks it as a conflict). Neither is applied.
fn a_fact_parked_holds_the_later_lines_behind_it(rig: Rig) {
  let s = app.new(rig)
  let assert backend.Fact(of:, kind:, ..) =
    app.issued_line(order_fact("i1", 35))
  let unreadable = backend.Fact(of:, kind:, body: "garbage")
  app.inject(s, order.name(), "i1", "unreadable", [unreadable], [])
  settle_for(s, 4)
  app.say_issued(s, "again", order_fact("i1", 35))
  settle_for(s, 4)
  assert app.points_of(s, "cu") == 0
  assert app.posted(s, "cu") == 0
  let assert [first] = app.parked(s, "points")
  let assert work.NotWritten(canton.Undecodable(_)) = first.why
  let assert [_] = app.parked(s, "ledger")
}

// Crashes and a lost commit.

/// Every reply to a commit is lost: the open committed, and the caller is
/// told it is unknown, never "no"; asked again with the same id it is the
/// one order. Also when the commit itself is lost on its way.
fn a_lost_commit_is_unknown_and_asking_again_is_one_order(rig: Rig) {
  use fault <- list.each([simulation.LoseReply, simulation.LoseCommit])
  let s = app.new(rig)
  limited(s, 100)
  let #(faulty, hand) = simulation.faulty(s.backend)
  let through = app.on(s, faulty)
  simulation.inject(hand, [fault])
  let assert Unknown(_) = app.open(through, "i1", "cu", 30)
  assert app.open(through, "i1", "cu", 30) == canton.Owed
  simulation.close(hand)
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.next_number(s) == 2
  assert app.posted(s, "cu") == 30
  clean(s)
}

/// The store cannot be reached: a command is answered "not written,
/// unavailable" (certain), never "no" and never "applied"; once it is
/// back, the same id applies once.
fn the_store_down_is_never_a_no(rig: Rig) {
  let s = app.new(rig)
  limited(s, 100)
  let #(faulty, hand) = simulation.faulty(s.backend)
  let through = app.on(s, faulty)
  simulation.inject(hand, [simulation.RefuseTurn(simulation.NoAnswer)])
  let assert NotWritten(canton.Unavailable) =
    app.set_limit_as(through, "l2", "cu", 200)
  assert app.set_limit_as(through, "l2", "cu", 200) == Applied(Nil)
  simulation.close(hand)
  assert app.credit(s, "cu").limit == 200
}

/// The copy dies mid-turn, before its commit: nothing of the turn is
/// kept; the caller asks again, on the restarted copy, and it is the one
/// order.
fn a_crash_before_the_commit_keeps_nothing(rig: Rig) {
  let s = app.new(rig)
  limited(s, 100)
  switch.set(s.tag, "orders", "i1", switch.Hangs)
  switch.listen(s.tag)
  let caller = process.spawn_unlinked(fn() { app.open(s, "i1", "cu", 30) })
  let assert Ok(hung) = switch.await_hang(s.tag, 5000)
  assert hung == caller
  process.kill(caller)
  switch.set(s.tag, "orders", "i1", switch.Up)
  let s = app.restart(s)
  assert app.order(s, "i1") == order.New
  assert app.open(s, "i1", "cu", 30) == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.next_number(s) == 2
  assert app.charged(s, "cu") == 30
  clean(s)
}

/// The copy dies right after a commit, before anything is delivered: what
/// the turn wrote is carried to its end by the restarted copy, once.
fn a_crash_after_the_commit_loses_nothing(rig: Rig) {
  let s = app.new(rig)
  limited(s, 100)
  assert app.open(s, "i1", "cu", 30) == canton.Owed
  let s = app.restart(s)
  assert app.open(s, "i1", "cu", 30) == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.posted(s, "cu") == 30
  assert app.points_of(s, "cu") == 3
  clean(s)
}

/// The copy dies while orders are in flight, mid-delivery: the restarted
/// copy carries each to its end, each once.
fn a_crash_mid_flight_loses_and_doubles_nothing(rig: Rig) {
  let s = app.new(rig)
  limited(s, 1000)
  let orders = names("i", 5)
  list.each(orders, fn(i) {
    assert app.open(s, i, "cu", 10) == canton.Owed
  })
  switch.set(s.tag, "ledger", "*", switch.Hangs)
  assert app.settle_until_hang(s)
  switch.set(s.tag, "ledger", "*", switch.Up)
  let s = app.restart(s)
  app.settle(s)
  assert list.all(orders, fn(i) {
    case app.act(s, i) {
      Issued(_) -> True
      _ -> False
    }
  })
  assert app.posted(s, "cu") == 50
  assert app.charged(s, "cu") == 50
  assert app.next_number(s) == 6
  clean(s)
}

fn upto(n: Int) -> List(Int) {
  int.range(from: n, to: 0, with: [], run: list.prepend)
}

fn names(prefix: String, count: Int) -> List(String) {
  upto(count) |> list.map(fn(i) { prefix <> int.to_string(i) })
}

// Parked for a person, and what they do.

/// A failure that repeats on a message (its receiver's state does not
/// decode) is tried its attempts, then parked for a person; after the
/// fix, a person's retry carries it through. A command sent on that state
/// is answered not written (certain), where the reference answers
/// unknown.
fn a_repeated_failure_is_parked_after_its_tries_and_retried(rig: Rig) {
  let s = app.new(rig)
  limited(s, 100)
  switch.set(s.tag, "credit", "cu", switch.Broken)
  let assert NotWritten(canton.Undecodable(why)) = app.set_limit(s, "cu", 200)
  assert string.contains(why, "does not decode")
  assert app.open(s, "i1", "cu", 10) == canton.Owed
  settle_for(s, 8)
  let assert [held] = app.parked(s, "")
  let assert work.NotWritten(canton.Undecodable(_)) = held.why
  assert app.act(s, "i1") == InFlight("credit")
  switch.set(s.tag, "credit", "cu", switch.Up)
  assert system.retry(s.system, held.work) == Ok(Nil)
  settle_for(s, 2)
  assert app.act(s, "i1") == Issued(1)
  clean(s)
}

/// A person gives up an ask that was parked: its sender is answered that
/// it was passed over, by whom and why, and the order ends refused,
/// releasing what it held.
fn skipping_an_ask_answers_its_sender_with_a_refusal(rig: Rig) {
  let s = app.new(rig)
  limited(s, 100)
  switch.set(s.tag, "credit", "cu", switch.Broken)
  assert app.open(s, "i1", "cu", 10) == canton.Owed
  settle_for(s, 8)
  let assert [held] = app.parked(s, "")
  switch.set(s.tag, "credit", "cu", switch.Up)
  let assert Ok(Nil) =
    system.skip(
      s.system,
      held.work,
      by: "ana",
      because: "credit is being migrated",
    )
  settle_for(s, 2)
  assert app.act(s, "i1")
    == RefusedBy("credit", "passed over by ana: credit is being migrated")
  let assert Ok(report) = system.reconcile(s.system, duration.minutes(5), [])
  let assert [_] = report.skipped
  assert report.violations == []
  clean(s)
}

/// A reply nobody asked for is parked, never taken as delivered; a
/// person's skip clears it, and the order goes on.
fn a_reply_nobody_asked_for_is_parked(rig: Rig) {
  let s = app.new(rig)
  limited(s, 500)
  assert app.open(s, "i1", "cu", 150) == canton.Owed
  app.settle(s)
  forge_reply(s)
  app.settle(s)
  let assert WithAPerson(OnApproval, _) = app.act(s, "i1")
  let assert [held] = app.parked(s, "")
  let assert work.NoSuchAsk(_) = held.why
  let assert Ok(Nil) =
    system.skip(s.system, held.work, by: "ana", because: "forged")
  assert app.parked(s, "") == []
  assert app.approve(s, "i1") == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  // The forged answer, skipped by a person, is settled: the
  // reconciliation is clean again.
  clean(s)
}

/// An answer, written by credit's partition of the customer, to an ask
/// of the order's that was never written.
fn forge_reply(s: App) -> Nil {
  let ask =
    work.LineId(of: order.name(), partition: contract.partition("i1"), seq: 999)
  let came = contract.inbox_answers(credit.inbox()).encode(Nil)
  app.inject(
    s,
    credit.name(),
    "cu",
    "forged",
    [backend.Answer(ask:, came: contract.Answered(came))],
    [],
  )
}

/// A receiver that is down is tried for as long as it is down, never
/// parked; once back, it is delivered. The reference names it a violation
/// past its grace; canton lists it apart, as work being tried again.
fn a_receiver_that_is_down_is_waited_for_never_parked(rig: Rig) {
  let s = app.new(rig)
  limited(s, 100)
  switch.set(s.tag, "credit", "cu", switch.Down)
  assert app.open(s, "i1", "cu", 10) == canton.Owed
  settle_for(s, 8)
  assert app.parked(s, "") == []
  // The credit's store is down: no invariant can read it, but what is
  // being tried again is listed.
  let assert Ok(report) = system.reconcile(s.system, duration.minutes(5), [])
  let assert [_, ..] = report.trying
  assert app.act(s, "i1") == InFlight("credit")
  switch.set(s.tag, "credit", "cu", switch.Up)
  settle_for(s, 2)
  assert app.act(s, "i1") == Issued(1)
  clean(s)
}

// Whatever delivers comes back.

/// Whatever delivers is killed again and again, mid-turn, in every
/// context in turn: the next copy carries on each time, and an order
/// still reaches its end. Canton runs no deliverer of its own: the
/// application's loop over `pending` and `perform` is what is killed.
fn whatever_delivers_comes_back_however_often_it_is_killed(rig: Rig) {
  let s = app.new(rig)
  limited(s, 100)
  assert app.open(s, "i1", "cu", 10) == canton.Owed
  let contexts = [
    "numbers",
    "credit",
    "payment",
    "orders",
    "ledger",
    "notifier",
    "points",
  ]
  let killed =
    upto(12)
    |> list.map(fn(i) {
      let assert Ok(name) = list.drop(contexts, i % 7) |> list.first
      switch.set(s.tag, name, "*", switch.Hangs)
      let killed = app.settle_until_hang(app.restart(s))
      switch.set(s.tag, name, "*", switch.Up)
      killed
    })
  assert list.any(killed, fn(k) { k })
  let s = app.restart(s)
  settle_for(s, 2)
  assert app.act(s, "i1") == Issued(1)
  assert app.posted(s, "cu") == 10
  clean(s)
}

/// Two copies serve one customer's credit and one series of numbers, at
/// once: no update is lost, every number is used once.
fn two_copies_lose_no_update(rig: Rig) {
  let s = app.new(rig)
  let copy = app.restart(s)
  limited(s, 1000)
  let orders = names("i", 20)
  let told = process.new_subject()
  list.index_map(orders, fn(order, i) {
    let via = case i % 2 {
      0 -> s
      _ -> copy
    }
    process.spawn(fn() {
      process.send(told, #(order, app.open(via, order, "cu", 1)))
    })
  })
  let heard =
    list.map(orders, fn(_) {
      let assert Ok(pair) = process.receive(told, 10_000)
      pair
    })
  // An answer that is not a decision is asked again with the same id.
  list.each(heard, fn(pair) {
    case pair.1 {
      Applied(Nil) -> Nil
      _ -> {
        assert app.open(s, pair.0, "cu", 1) == canton.Owed
      }
    }
  })
  // Both copies settle at once.
  let done = process.new_subject()
  list.each([s, copy], fn(via) {
    process.spawn(fn() { process.send(done, app.settle(via)) })
  })
  let assert Ok(_) = process.receive(done, 30_000)
  let assert Ok(_) = process.receive(done, 30_000)
  settle_for(s, 2)
  assert list.all(orders, fn(i) {
    case app.act(s, i) {
      Issued(_) -> True
      _ -> False
    }
  })
  assert app.posted(s, "cu") == 20
  assert app.credit(s, "cu").used == 20
  assert app.next_number(s) == 21
  clean(s)
}
