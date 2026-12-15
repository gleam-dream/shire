//// Delivery: nothing lost, nothing done twice. Crashes before and after a
//// commit, a lost commit, duplicates, the same id with other content,
//// what is parked for a person and what they do with it, a receiver that
//// is down, and whatever delivers coming back.

import acceptance/act_test.{clean}
import canton.{Applied, Conflict, NotWritten, Unknown}
import canton/backend
import canton/contract
import canton/simulation
import canton/system
import canton/work
import flow/app.{type App, InFlight, Issued, OnApproval, RefusedBy, WithAPerson}
import flow/credit
import flow/expect
import flow/numbers
import flow/order
import flow/switch
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/otp/static_supervisor as supervisor
import gleam/string
import gleam/time/duration
import pog
import support/rig

fn limited(s: App, limit: Int) -> Nil {
  assert app.set_limit(s, "cu", limit) == Applied(Nil)
  Nil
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
pub fn a_duplicate_command_is_one_order_test() {
  use rig <- rig.each
  let s = app.new(rig)
  limited(s, 500)
  assert app.open(s, "i1", "cu", 150) == Applied(Nil)
  assert app.open(s, "i1", "cu", 150) == Applied(Nil)
  assert app.open(s, "i1", "cu", 151) == Conflict
  app.settle(s)
  assert app.approve(s, "i1") == Applied(Nil)
  assert app.approve(s, "i1") == Applied(Nil)
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.posted(s, "cu") == 150
  assert app.next_number(s) == 2
  clean(s, ["i1"])
}

/// The same command id with other content is a conflict: never answered
/// applied as a duplicate of the first, never applied.
pub fn the_same_id_with_other_content_is_a_conflict_test() {
  use rig <- rig.each
  let s = app.new(rig)
  assert app.set_limit_as(s, "l", "cu", 100) == Applied(Nil)
  assert app.set_limit_as(s, "l", "cu", 100) == Applied(Nil)
  assert app.set_limit_as(s, "l", "cu", 50) == Conflict
  assert app.credit(s, "cu").limit == 100
}

/// The fact "issued" said again on another line is heard once by every
/// listener, which knows it by the order it is about; said again with
/// another amount, each listener refuses it, so it is parked for a person
/// and never applied. A person's retry is taken (the reference refuses
/// it), runs the line again, and it parks again: never applied.
pub fn a_fact_said_again_is_heard_once_and_a_changed_one_parked_test() {
  use rig <- rig.each
  let s = app.new(rig)
  limited(s, 100)
  assert app.open(s, "i1", "cu", 35) == Applied(Nil)
  app.settle(s)
  app.say_issued(s, "again", order_fact("i1", 35))
  app.settle(s)
  assert app.points_of(s, "cu") == 3
  assert app.posted(s, "cu") == 35
  clean(s, ["i1"])
  app.say_issued(s, "changed", order_fact("i1", 95))
  app.settle(s)
  assert app.points_of(s, "cu") == 3
  assert app.posted(s, "cu") == 35
  let assert [held] = app.parked(s, "points")
  let assert work.Refused(_) = held.why
  let assert [ledger_held] = app.parked(s, "ledger")
  let assert work.Refused(_) = ledger_held.why
  assert system.retry(s.system, held.work) == Ok(Nil)
  app.settle(s)
  assert app.points_of(s, "cu") == 3
  let assert [_] = app.parked(s, "points")
}

/// A fact whose first line was parked holds its place: canton delivers a
/// partition's lines in order to each reader, so the later line of the
/// same fact waits behind the parked one, never delivered, never parked
/// itself (the reference parks it as a conflict). Neither is applied.
pub fn a_fact_parked_holds_the_later_lines_behind_it_test() {
  use rig <- rig.each
  let s = app.new(rig)
  let assert backend.Fact(of:, kind:, version:, about:, ..) =
    app.issued_line(order_fact("i1", 35))
  let unreadable = backend.Fact(of:, kind:, version:, about:, body: "garbage")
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

/// A line whose content no longer matches its id is parked for a person,
/// never delivered. Canton keeps no digest of a line's content, so a line
/// changed in the table is delivered as it now reads: pending.
pub fn a_line_whose_content_does_not_match_its_id_is_parked_test() {
  use pool <- rig.on_postgres
  let s = app.on_pool(pool)
  let key = "tamper" <> int.to_string(expect.unique())
  assert app.open(s, key, "cu", 10) == Applied(Nil)
  // The ask for a number of series A now asks for one of series B.
  let changed = rig.term().encode(numbers.Take("B", key))
  let assert Ok(_) =
    pog.query(
      "DO $$ DECLARE s text; BEGIN FOR s IN SELECT nspname FROM pg_namespace
       WHERE nspname LIKE 't%\\_orders' LOOP EXECUTE format(
       'UPDATE %I.canton_outbox SET body = %L WHERE partition = %L
        AND kind = ''ask'' AND addressee = ''numbers''', s, '" <> changed <> "', '" <> key <> "'); END LOOP; END $$",
    )
    |> pog.execute(pool)
  app.settle(s)
  expect.pending("a line's content is not checked against its id", fn() {
    let assert [_] = app.parked(s, "numbers")
    assert app.numbers_of(s, "B").taken == app.numbers_of(s, "none").taken
  })
  // What happens instead: the changed line is delivered as it now reads,
  // and series B gave the order a number it never asked for.
  assert app.parked(s, "numbers") == []
  let assert Ok(#(1, _)) = numbers.of_order(app.numbers_of(s, "B"), key)
}

// Crashes and a lost commit.

/// Every reply to a commit is lost: the open committed, and the caller is
/// told it is unknown, never "no"; asked again with the same id it is the
/// one order. Also when the commit itself is lost on its way.
pub fn a_lost_commit_is_unknown_and_asking_again_is_one_order_test() {
  use rig <- rig.each
  use fault <- list.each([simulation.LoseReply, simulation.LoseCommit])
  let s = app.new(rig)
  limited(s, 100)
  let #(faulty, hand) = simulation.faulty(s.backend)
  let through = app.on(s, faulty)
  simulation.inject(hand, [fault])
  let assert Unknown(_) = app.open(through, "i1", "cu", 30)
  assert app.open(through, "i1", "cu", 30) == Applied(Nil)
  simulation.close(hand)
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.next_number(s) == 2
  assert app.posted(s, "cu") == 30
  clean(s, ["i1"])
}

/// The store cannot be reached: a command is answered "not written,
/// unavailable" (certain), never "no" and never "applied"; once it is
/// back, the same id applies once.
pub fn the_store_down_is_never_a_no_test() {
  use rig <- rig.each
  let s = app.new(rig)
  limited(s, 100)
  let #(faulty, hand) = simulation.faulty(s.backend)
  let through = app.on(s, faulty)
  simulation.inject(hand, [simulation.RefuseTurn(busy: False)])
  let assert NotWritten(canton.Unavailable) =
    app.set_limit_as(through, "l2", "cu", 200)
  assert app.set_limit_as(through, "l2", "cu", 200) == Applied(Nil)
  simulation.close(hand)
  assert app.credit(s, "cu").limit == 200
}

/// The copy dies mid-turn, before its commit: nothing of the turn is
/// kept; the caller asks again, on the restarted copy, and it is the one
/// order.
pub fn a_crash_before_the_commit_keeps_nothing_test() {
  use rig <- rig.each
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
  assert app.open(s, "i1", "cu", 30) == Applied(Nil)
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.next_number(s) == 2
  assert app.charged(s, "cu") == 30
  clean(s, ["i1"])
}

/// The copy dies right after a commit, before anything is delivered: what
/// the turn wrote is carried to its end by the restarted copy, once.
pub fn a_crash_after_the_commit_loses_nothing_test() {
  use rig <- rig.each
  let s = app.new(rig)
  limited(s, 100)
  assert app.open(s, "i1", "cu", 30) == Applied(Nil)
  let s = app.restart(s)
  assert app.open(s, "i1", "cu", 30) == Applied(Nil)
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.posted(s, "cu") == 30
  assert app.points_of(s, "cu") == 3
  clean(s, ["i1"])
}

/// The copy dies while orders are in flight, mid-delivery: the restarted
/// copy carries each to its end, each once.
pub fn a_crash_mid_flight_loses_and_doubles_nothing_test() {
  use rig <- rig.each
  let s = app.new(rig)
  limited(s, 1000)
  let orders = names("i", 5)
  list.each(orders, fn(i) {
    assert app.open(s, i, "cu", 10) == Applied(Nil)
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
  clean(s, orders)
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
pub fn a_repeated_failure_is_parked_after_its_tries_and_retried_test() {
  use rig <- rig.each
  let s = app.new(rig)
  limited(s, 100)
  switch.set(s.tag, "credit", "cu", switch.Broken)
  let assert NotWritten(canton.Undecodable(why)) = app.set_limit(s, "cu", 200)
  assert string.contains(why, "does not decode")
  assert app.open(s, "i1", "cu", 10) == Applied(Nil)
  settle_for(s, 8)
  let assert [held] = app.parked(s, "")
  let assert work.NotWritten(canton.Undecodable(_)) = held.why
  assert app.act(s, "i1") == InFlight("credit")
  switch.set(s.tag, "credit", "cu", switch.Up)
  assert system.retry(s.system, held.work) == Ok(Nil)
  settle_for(s, 2)
  assert app.act(s, "i1") == Issued(1)
  clean(s, ["i1"])
}

/// A person gives up an ask that was parked: its sender is answered with
/// a refusal naming them, and the order ends refused, releasing what it
/// held. Canton's skip moves the receiver past the ask and writes no
/// answer, so the order waits for ever: pending.
pub fn skipping_an_ask_answers_its_sender_with_a_refusal_test() {
  use rig <- rig.each
  let s = app.new(rig)
  limited(s, 100)
  switch.set(s.tag, "credit", "cu", switch.Broken)
  assert app.open(s, "i1", "cu", 10) == Applied(Nil)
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
  expect.pending("a skipped ask is never answered", fn() {
    let assert RefusedBy("credit", _) = app.act(s, "i1")
  })
  // What happens instead: the order still waits on credit's answer. The
  // library's own checks see nothing wrong; only the flow's invariant
  // that every order ends or waits on a person names it.
  assert app.act(s, "i1") == InFlight("credit")
  let assert Ok(report) = system.reconcile(s.system, duration.minutes(5), [])
  let assert [_] = report.skipped
  expect.pending("the library's checks see a skipped ask as settled", fn() {
    let assert [_, ..] = report.violations
  })
  let report = app.reconcile(s, app.scope(s, ["A"], ["cu"], ["i1"]))
  assert report.violations
    == [
      system.Broken(
        "every order holds its money where its outcome says",
        "i1 neither ended nor waits on a person",
      ),
    ]
}

/// A reply nobody asked for is parked, never taken as delivered; a
/// person's skip clears it, and the order goes on.
pub fn a_reply_nobody_asked_for_is_parked_test() {
  use rig <- rig.each
  let s = app.new(rig)
  limited(s, 500)
  assert app.open(s, "i1", "cu", 150) == Applied(Nil)
  app.settle(s)
  forge_reply(s)
  app.settle(s)
  let assert WithAPerson(OnApproval, _) = app.act(s, "i1")
  let assert [held] = app.parked(s, "")
  let assert work.NoSuchAsk(_) = held.why
  let assert Ok(Nil) =
    system.skip(s.system, held.work, by: "ana", because: "forged")
  assert app.parked(s, "") == []
  assert app.approve(s, "i1") == Applied(Nil)
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  // The forged answer is still an answer without its ask: the
  // reconciliation names it even once a person skipped it.
  let report = app.reconcile(s, app.scope(s, ["A"], ["cu"], ["i1"]))
  let assert [system.AnswerWithoutAsk(_)] = report.violations
  expect.pending(
    "an answer without its ask stays a violation after a person's skip",
    fn() { clean(s, ["i1"]) },
  )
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
    [backend.Answer(ask:, came: Ok(came))],
    [],
  )
}

/// A receiver that is down is tried for as long as it is down, never
/// parked; once back, it is delivered. The reference names it a violation
/// past its grace; canton lists it apart, as work being tried again.
pub fn a_receiver_that_is_down_is_waited_for_never_parked_test() {
  use rig <- rig.each
  let s = app.new(rig)
  limited(s, 100)
  switch.set(s.tag, "credit", "cu", switch.Down)
  assert app.open(s, "i1", "cu", 10) == Applied(Nil)
  settle_for(s, 8)
  assert app.parked(s, "") == []
  let report = app.reconcile(s, app.scope(s, ["A"], [], ["i1"]))
  let assert [_, ..] = report.trying
  assert app.act(s, "i1") == InFlight("credit")
  switch.set(s.tag, "credit", "cu", switch.Up)
  settle_for(s, 2)
  assert app.act(s, "i1") == Issued(1)
  clean(s, ["i1"])
}

// Whatever delivers comes back.

/// Whatever delivers is killed again and again, mid-turn, in every
/// context in turn: the next copy carries on each time, and an order
/// still reaches its end. Canton runs no deliverer of its own: the
/// application's loop over `pending` and `perform` is what is killed.
pub fn whatever_delivers_comes_back_however_often_it_is_killed_test() {
  use rig <- rig.each
  let s = app.new(rig)
  limited(s, 100)
  assert app.open(s, "i1", "cu", 10) == Applied(Nil)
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
  clean(s, ["i1"])
}

/// The store's pool dies, three times: when the application supervises
/// its pool, the pool is started again under its name, and an order
/// reaches its end. Canton holds no pool of its own: what it needs is
/// that the pool's name outlives the pool.
pub fn the_flow_recovers_after_its_pool_dies_test() {
  use _ <- rig.on_postgres
  let name = process.new_name("flow_pool")
  let config =
    pog.default_config(pool_name: name)
    |> pog.host("127.0.0.1")
    |> pog.port(rig.port())
    |> pog.database("canton_test")
    |> pog.user("canton")
    |> pog.pool_size(2)
  let assert Ok(sup) =
    app.in_process(
      fn() {
        let assert Ok(started) =
          supervisor.new(supervisor.OneForOne)
          |> supervisor.restart_tolerance(intensity: 10, period: 5)
          |> supervisor.add(pog.supervised(config))
          |> supervisor.start
        process.unlink(started.pid)
        started.pid
      },
      5000,
    )
  let pool = pog.named_connection(name)
  let s = app.on_pool(wait_ready(pool, 100))
  limited(s, 100)
  list.each([1, 2, 3], fn(_) {
    let assert Ok(pid) = process.named(name)
    process.kill(pid)
    let _ = wait_ready(pool, 100)
    Nil
  })
  assert eventually(fn() { app.open(s, "i1", "cu", 10) == Applied(Nil) }, 50)
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.posted(s, "cu") == 10
  process.kill(sup)
}

fn wait_ready(pool: pog.Connection, tries: Int) -> pog.Connection {
  // A query of a pool whose name is not registered exits: caught.
  let ready =
    !expect.fails(fn() {
      let assert Ok(_) = pog.query("SELECT 1") |> pog.execute(pool)
    })
  case ready, tries {
    True, _ -> pool
    False, 0 -> panic as "the pool never came back"
    False, _ -> {
      process.sleep(50)
      wait_ready(pool, tries - 1)
    }
  }
}

fn eventually(check: fn() -> Bool, tries: Int) -> Bool {
  case check(), tries {
    True, _ -> True
    False, 0 -> False
    False, _ -> {
      process.sleep(50)
      eventually(check, tries - 1)
    }
  }
}

/// Two copies serve one customer's credit and one series of numbers, at
/// once: no update is lost, every number is used once.
pub fn two_copies_lose_no_update_test() {
  use rig <- rig.each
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
        assert app.open(s, pair.0, "cu", 1) == Applied(Nil)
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
  clean(s, orders)
}
