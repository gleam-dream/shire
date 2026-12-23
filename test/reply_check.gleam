//// The replies to requests that were owed, on PostgreSQL: who fetches which,
//// what becomes of one that nobody knows, what an observer hears, and what a
//// copy does with one. `scripts/check` runs it.

import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import installed
import owing.{Approve, Cancel, Open}
import owing_check.{type World, World, insist, now, opened, rows, until, working}
import pog
import shire/error
import shire/internal/moment
import shire/port.{type Postgres}
import shire/runtime.{type Store, Accepted, Comparison, Owed, Reproduced}
import shire/telemetry.{type Event, Called, Deliver, Submit}

type Pool =
  process.Name(pog.Message)

pub fn main() -> Nil {
  let admin = installed.connect("postgres", pog.pool_size(_, 4))
  let north = database(admin, "north")
  let south = database(admin, "south")
  let hub = database(admin, "hub")
  list.each([north, south], installed.new(_, "desk", 1, [owing.told_table]))
  installed.new(hub, "office", 1, [owing.case_table])
  askers(north, south, hub)
  unknown(opened(north, hub, owing.shared), north)
  observed(opened(north, hub, owing.shared), north)
  compared(hub)
  restored(admin, hub)
  bereft(admin, hub)
  copied(admin, opened(north, hub, owing.shared))
  forgotten(admin)
  adopted(admin)
}

pub fn database(admin: Pool, name: String) -> Pool {
  installed.create(admin, name)
  again(name)
}

pub fn again(name: String) -> Pool {
  installed.connect(name, pog.pool_size(_, 10))
}

pub fn told(pool: Pool, id: String) -> List(#(String, String)) {
  rows(pool, "SELECT id, told FROM desk.told WHERE id = '" <> id <> "'")
}

/// The case is open, and this many turns are owed its end.
pub fn owed(w: World, id: String, turns: Int) -> Nil {
  use <- until("what is owed for " <> id, 500)
  let owner = "cases:" <> id
  installed.number(
    w.pool,
    "SELECT count(*) FROM office.shire_obligations WHERE turn IS NULL AND owner = '"
      <> owner
      <> "'",
  )
  == turns
}

pub fn quiet(w: World, desk: Pool) -> Bool {
  installed.number(desk, "SELECT count(*) FROM desk.shire_pending") == 0
  && installed.number(w.pool, "SELECT count(*) FROM office.shire_pending") == 0
}

/// One turn settles what the case owes to four who asked: twice one desk, once
/// a desk of the same name in another database, and once a caller. Every one
/// hears of it once, and nobody of another's.
fn askers(north: Pool, south: Pool, hub: Pool) -> Nil {
  let n = opened(north, hub, owing.shared)
  let s = opened(south, hub, owing.shared)
  let due = now(n) + 600_000
  use <- working(n)
  use <- working(s)
  // Equal IDs in both desks.
  let assert Accepted(Nil) = insist(n.asking, "a", n.desk.ask, #("many", due))
  let assert Accepted(Nil) = insist(s.asking, "a", s.desk.ask, #("many", due))
  let assert Accepted(Nil) = insist(n.asking, "b", n.desk.ask, #("many", due))
  let assert Owed = insist(n.cases, "direct", n.office.cases, Open("many", due))
  owed(n, "many", 4)
  let assert Accepted("approved") =
    insist(n.cases, "many approve", n.office.cases, Approve("many"))
  until("the replies", 500, fn() { quiet(n, north) && quiet(s, south) })
  let one = #("many", "approved")
  let assert [_, _] = told(north, "many")
  let assert True = told(north, "many") == [one, one]
  let assert True = told(south, "many") == [one]
  let assert runtime.Settled(Ok("approved")) = owing_check.settled(n, "direct")
  let assert Ok(Reproduced) = runtime.replay(n.cases, "many approve")
  io.println(
    "postgres: one turn settled what it owed to two requests of one desk, one of another deployment of it and a caller; each was told once",
  )
}

/// The desk has lost its request, as after the restore of an older backup. The
/// reply is set aside with a reason and others go on. Once the desk has asked
/// again it has the answer, and the reply can be resumed.
fn unknown(w: World, desk: Pool) -> Nil {
  let due = now(w) + 600_000
  let ask = fn(id) {
    let assert Accepted(Nil) = insist(w.asking, id, w.desk.ask, #(id, due))
    owed(w, id, 1)
  }
  let approve = fn(id) {
    insist(w.cases, id <> " approve", w.office.cases, Approve(id))
  }
  use <- working(w)
  ask("lost")
  until("the request", 500, fn() { quiet_desk(desk) })
  // Commands are in base64: this one begins with `lost`.
  let lost = "SELECT id FROM desk.shire_journal WHERE command LIKE 'bG9zdA%'"
  installed.execute(
    desk,
    "DELETE FROM desk.shire_instances WHERE turn IN (" <> lost <> ")",
  )
  installed.execute(
    desk,
    "DELETE FROM desk.shire_journal WHERE id IN (" <> lost <> ")",
  )
  let assert 0 =
    installed.number(desk, "SELECT count(*) FROM (" <> lost <> ") AS left_over")
  let assert Accepted("approved") = approve("lost")
  let held = fn() {
    let assert Ok(held) = runtime.quarantined(w.cases, 10)
    held
  }
  until("the quarantine", 1500, fn() { held() != [] })
  let assert [item] = held()
  let assert True = string.starts_with(item.workflow, "shire_reply:desk:")
  let assert True =
    string.contains(item.reason, "nothing here asked for this reply")
    as item.reason
  ask("found")
  let assert Accepted("approved") = approve("found")
  until("another reply", 500, fn() {
    told(desk, "found") == [#("found", "approved")]
  })
  let assert [] = told(desk, "lost")
  let assert Accepted(Nil) =
    insist(w.asking, "lost", w.desk.ask, #("lost", due))
  until("the answer to the repeated request", 500, fn() {
    told(desk, "lost") == [#("lost", "approved")]
  })
  // The reply that was set aside is a repeat of it now.
  let assert Ok(Nil) = runtime.resume(w.cases, item.id)
  until("the queues", 500, fn() { quiet(w, desk) })
  let assert [_] = told(desk, "lost")
  io.println(
    "postgres: a reply to a request that the asker had lost was quarantined at the third try and held no other back; the request, sent again, brought the answer itself, and the resumed reply was a repeat",
  )
}

pub fn quiet_desk(desk: Pool) -> Bool {
  installed.number(desk, "SELECT count(*) FROM desk.shire_pending") == 0
}

/// It is in each text that the application gives here.
const secret = "Xq9 geheim"

/// What each side's observer hears of a request, its settlement and the reply.
fn observed(w: World, desk: Pool) -> Nil {
  let events = process.new_subject()
  let cases = installed.observed(w.cases, process.send(events, _))
  let asking = runtime.open(w.desk.definition, desk)
  let assert Ok(asking) = asking
  let assert Ok(asking) =
    runtime.link(
      installed.observed(asking, process.send(events, _)),
      owing.questions(w.desk, w.office),
      to: cases,
    )
  let w = World(..w, asking:, cases:)
  let id = secret
  let seen =
    working(w, fn() {
      let assert Accepted(Nil) =
        insist(w.asking, id, w.desk.ask, #(id, now(w) + 600_000))
      owed(w, id, 1)
      let assert Accepted("approved") =
        insist(w.cases, id <> " yes", w.office.cases, Approve(id))
      until("the reply", 500, fn() { told(desk, id) == [#(id, "approved")] })
      until("the queues", 500, fn() { quiet(w, desk) })
      // A few polls that find nothing.
      process.sleep(50)
      drained(events, [])
    })
  let calls =
    list.filter_map(seen, fn(event) {
      case event {
        Called(context:, call: Submit(workflow), ending:, ..) ->
          Ok(#(context, "submit " <> workflow, ending))
        Called(context:, call: Deliver(workflow, _, _), ending:, ..) ->
          Ok(#(context, "deliver " <> workflow, ending))
        _ -> Error(Nil)
      }
    })
  let expected = [
    #("desk", "submit ask", telemetry.Accepted),
    #("office", "submit cases", telemetry.Owed),
    #("office", "submit cases", telemetry.Accepted),
    #("desk", "deliver questions", telemetry.Accepted),
    #("desk", "submit told", telemetry.Accepted),
    #("office", "deliver shire_reply", telemetry.Accepted),
  ]
  let once = fn(call) { list.count(calls, fn(c) { c == call }) == 1 }
  let assert True =
    list.all(expected, once) && list.length(calls) == list.length(expected)
    as string.inspect(calls)
  // One start for each worker, whatever the number of queues it reads.
  let started = fn(context) {
    list.count(seen, fn(e) { e == telemetry.WorkerStarted(context) })
  }
  let assert #(1, 1) = #(started("desk"), started("office"))
  let assert [#(origin, _)] =
    rows(desk, "SELECT id, '' FROM desk.shire_deployment")
  list.each(seen, fn(event) {
    let text = string.inspect(event)
    let assert False =
      list.any([secret, "Xq9", "geheim", origin], string.contains(text, _))
      as text
  })
  io.println(
    "postgres: "
    <> int.to_string(list.length(seen))
    <> " events of a request that was owed: its six turns once each, and no text of the application or name of a deployment",
  )
}

fn drained(from: process.Subject(Event), seen: List(Event)) -> List(Event) {
  case process.receive(from, 0) {
    Ok(event) -> drained(from, [event, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

/// `compare` decides settling turns again and passes over replies that wait.
fn compared(hub: Pool) -> Nil {
  let app = owing.office(owing.case_postgres(), owing.shared)
  let store = installed.open(app.definition, hub)
  let due =
    { runtime.now(store) |> result.map(moment.unix) |> result.unwrap(0) }
    + 600_000
  // A reply that waits for a desk without a worker.
  let desk = again("north")
  let w = opened(desk, hub, owing.shared)
  let assert Accepted(Nil) =
    insist(w.asking, "waits", w.desk.ask, #("waits", due))
  let assert Ok([ticket]) = runtime.ready(w.asking, 10)
  let assert Ok(_) = runtime.deliver(w.asking, ticket)
  let assert Accepted("approved") =
    insist(w.cases, "waits approve", w.office.cases, Approve("waits"))
  let assert 1 =
    installed.number(
      hub,
      "SELECT count(*) FROM office.shire_pending WHERE machine LIKE 'shire_reply:%'",
    )
  let assert Ok(Comparison([], decided)) =
    runtime.compare(app.definition, hub, turns: 100)
  let assert True = decided > 8
  // The control: a rule that settles otherwise.
  let other =
    owing.office(owing.case_postgres(), fn(status, command) {
      case command, status {
        Approve(_), Some("open") -> owing.rule(status, Cancel(command.id))
        _, _ -> owing.shared(status, command)
      }
    })
  let assert Ok(Comparison([found], _)) =
    runtime.compare(other.definition, hub, turns: 100)
  let assert True =
    found == runtime.Turn("input:waits approve", "cases", runtime.Diverged)
  until_idle(w, desk)
  io.println(
    "postgres: compare decided "
    <> int.to_string(decided)
    <> " turns again beside a reply that waited, and found the settlement that another rule decides otherwise",
  )
}

pub fn until_idle(w: World, desk: Pool) -> Nil {
  use <- working(w)
  until("the queues", 500, fn() { quiet(w, desk) })
}

/// The desk is restored from a backup of before its requests were delivered,
/// takes its original's place and sends them again. One was settled and its
/// reply taken, one is settled and its reply still waits, and one is open at an
/// office that does not know who asked, as after a detach.
fn restored(admin: Pool, hub: Pool) -> Nil {
  let asked = ["taken", "waiting", "unheard"]
  let approve = fn(w: World, id) {
    let assert Accepted("approved") =
      insist(w.cases, id <> " approve", w.office.cases, Approve(id))
    Nil
  }
  let w = opened(few("north"), hub, owing.shared)
  list.each(asked, fn(id) {
    insist(w.asking, id, w.desk.ask, #(id, now(w) + 600_000))
  })
  let backup = cloned(admin, "north", "north_backup")
  let north = few("north")
  let w = opened(north, w.pool, owing.shared)
  let assert Ok([_, _, _] as tickets) = runtime.ready(w.asking, 10)
  list.each(tickets, fn(ticket) {
    let assert Ok(_) = runtime.deliver(w.asking, ticket)
  })
  approve(w, "taken")
  let replies =
    "SELECT count(*) FROM office.shire_pending WHERE machine LIKE 'shire_reply:%'"
  working(w, fn() {
    until("the reply", 500, fn() {
      told(north, "taken") != [] && installed.number(w.pool, replies) == 0
    })
  })
  let assert [#(_, "approved")] = told(north, "taken")
  approve(w, "waiting")
  installed.execute(
    w.pool,
    "UPDATE office.shire_obligations SET asker = NULL, sent = NULL WHERE owner = 'cases:unheard'",
  )
  // The original is gone.
  let w = opened(backup, w.pool, owing.shared)
  working(w, fn() {
    let hears = fn(id) {
      until("the answer to a request sent again: " <> id, 250, fn() {
        told(backup, id) != []
      })
    }
    hears("waiting")
    hears("taken")
    until("the request", 250, fn() { quiet_desk(backup) })
    approve(w, "unheard")
    hears("unheard")
    until("the queues", 500, fn() { quiet(w, backup) })
  })
  list.each(asked, fn(id) {
    let assert True = told(backup, id) == [#(id, "approved")]
  })
  io.println(
    "postgres: a desk restored to before its requests were delivered sent them again and heard once of each: of one whose reply its original had taken, one whose reply still waited, and an open one whose asker the office did not know",
  )
}

/// The backup is of after the request was delivered and before its reply came.
/// Nothing sends either again until an operator has the request sent again.
fn bereft(admin: Pool, hub: Pool) -> Nil {
  let w = opened(few("north"), hub, owing.shared)
  let item = asked(w, few("north"), "gone")
  let backup = cloned(admin, "north", "north_later")
  let north = few("north")
  let w = opened(north, w.pool, owing.shared)
  let assert Accepted("approved") =
    insist(w.cases, "gone approve", w.office.cases, Approve("gone"))
  until_idle(w, north)
  let assert [_] = told(north, "gone")
  let w = opened(backup, w.pool, owing.shared)
  working(w, fn() { process.sleep(500) })
  let assert [] = told(backup, "gone")
  let open = fn() {
    let assert Ok(open) = runtime.unanswered(w.asking, w.desk.questions)
    open
  }
  let before = open()
  let assert True = list.contains(before, item)
  // One that is still open there stays open.
  let assert True = list.all(before, sent_again(w.asking, _))
  let assert False = list.contains(open(), item)
  let assert [#(_, "approved")] = told(backup, "gone")
  // It may be done twice.
  let assert Ok(Nil) = runtime.send_again(w.asking, item)
  let assert [_] = told(backup, "gone")
  io.println(
    "postgres: a desk restored to between its request and the reply did not hear by itself; the request, sent again, brought the settlement, and once more changed nothing",
  )
}

fn sent_again(store: Store(Postgres), id: String) -> Bool {
  runtime.send_again(store, id) == Ok(Nil)
}

/// Submit a request and deliver it. Gives the ID of the outlet's item.
fn asked(w: World, desk: Pool, id: String) -> String {
  insist(w.asking, id, w.desk.ask, #(id, now(w) + 600_000))
  let assert Ok([ticket]) = runtime.ready(w.asking, 10)
  let assert Ok(_) = runtime.deliver(w.asking, ticket)
  let assert [#(item, "")] =
    rows(
      desk,
      "SELECT id, '' FROM desk.shire_journal WHERE machine = 'questions' ORDER BY recorded_at DESC LIMIT 1",
    )
  let assert True = item == runtime.id(ticket)
  item
}

/// An outlet had a receiver that the application wrote, and later its first link.
/// What that receiver took asked nobody for an answer: it is not listed as open,
/// where the recipe for a restore would have the office do it again, and it can
/// be erased.
fn adopted(admin: Pool) -> Nil {
  installed.create(admin, "adopted")
  let desk = few("adopted")
  installed.new(desk, "desk", 1, [owing.told_table])
  installed.create(admin, "adopted_hub")
  let hub = few("adopted_hub")
  installed.new(hub, "office", 1, [owing.case_table])
  let plain = owing.desk(owing.told_postgres())
  let assert Ok(by_hand) =
    runtime.connect(
      installed.open(plain.definition, desk),
      plain.questions,
      one_at_a_time_by: fn(_) { "" },
      to: fn(_, _, _) { Ok(Nil) },
    )
  let assert Accepted(Nil) = insist(by_hand, "old", plain.ask, #("old", 0))
  let assert Ok([ticket]) = runtime.ready(by_hand, 10)
  let assert Ok(_) = runtime.deliver(by_hand, ticket)
  let w = opened(desk, hub, owing.shared)
  let item = asked(w, desk, "new")
  let assert Ok([open]) = runtime.unanswered(w.asking, w.desk.questions)
  let assert True = open == item
  let everybody = fn(_, _, _) { Ok(True) }
  // What the desk did for the old question goes, and the open request stays.
  let assert Ok(runtime.Erasure(erased: 3, waiting: [left], ..)) =
    runtime.erase(w.asking, everybody)
  let assert True = left == item
  io.println(
    "postgres: what an outlet delivered before its first link was no open request, and was erased",
  )
}

/// The office is restored to before a request came. The desk holds it for
/// delivered. Sent again it is owed again, and the desk hears of the end.
fn forgotten(admin: Pool) -> Nil {
  let w = opened(few("north"), few("hub"), owing.shared)
  let before = asked(w, few("north"), "kept")
  let backup = cloned(admin, "hub", "hub_earlier")
  let w = opened(few("north"), few("hub"), owing.shared)
  let item = asked(w, few("north"), "forgotten")
  let north = few("north")
  let w = opened(north, backup, owing.shared)
  let owing_now = fn() {
    installed.number(
      backup,
      "SELECT count(*) FROM office.shire_obligations WHERE turn IS NULL AND owner = 'cases:forgotten'",
    )
  }
  working(w, fn() { process.sleep(300) })
  let assert 0 = owing_now()
  // The one that the office still has is a repeat there.
  let assert Ok(Nil) = runtime.send_again(w.asking, before)
  let assert Ok(Nil) = runtime.send_again(w.asking, item)
  let assert Ok(Nil) = runtime.send_again(w.asking, item)
  let assert 1 = owing_now()
  let approve = fn(id) {
    let assert Accepted("approved") =
      insist(w.cases, id <> " approve", w.office.cases, Approve(id))
  }
  approve("kept")
  approve("forgotten")
  until_idle(w, north)
  let assert [#(_, "approved")] = told(north, "kept")
  let assert [#(_, "approved")] = told(north, "forgotten")

  // What is no delivered message of an outlet that this store serves.
  let assert Error(error.Obsolete) = runtime.send_again(w.asking, "work:none")
  let assert Error(error.Obsolete) =
    runtime.send_again(w.asking, "input:forgotten")
  let unlinked = installed.open(w.desk.definition, north)
  let assert Error(error.Unbound("questions")) =
    runtime.send_again(unlinked, item)
  io.println(
    "postgres: an office restored to before a request had no trace of it; the desk sent it again, and heard of its settlement once",
  )
}

/// A copy of the receiver does not give the replies that its original gives.
fn copied(admin: Pool, w: World) -> Nil {
  let due = now(w) + 600_000
  let ask = fn(id) {
    let assert Accepted(Nil) = insist(w.asking, id, w.desk.ask, #(id, due))
    let assert Ok([ticket]) = runtime.ready(w.asking, 10)
    let assert Ok(_) = runtime.deliver(w.asking, ticket)
    Nil
  }
  ask("settled before")
  ask("open")
  let assert Accepted(_) =
    insist(w.cases, "c1", w.office.cases, Approve("settled before"))
  let copy = cloned(admin, "hub", "hub_copy")
  let store = installed.open(w.office.definition, copy)
  let assert Ok(Nil) = runtime.detach(store, "staging")
  let assert Ok([held]) = runtime.quarantined(store, 10)
  let assert "copied" = held.reason
  // The copy may settle what is open in it. Nobody waits for that.
  let assert Ok(#(_, Accepted(_))) =
    runtime.submit(store, "c2", w.office.cases, Cancel("open"))
  let assert Ok(Some(runtime.Settled(Error("cancelled")))) =
    settlement_of(store, w, copy)
  let assert Ok([_]) = runtime.quarantined(store, 10)
  let assert Ok(runtime.Backlog(pending: 1, ..)) = runtime.backlog(store)
  // The original goes on.
  let north = again("north")
  let w = opened(north, again("hub"), owing.shared)
  let assert Accepted(_) =
    insist(w.cases, "c2", w.office.cases, Approve("open"))
  until_idle(w, north)
  let assert [_] = told(north, "settled before")
  let assert [#(_, "approved")] = told(north, "open")
  io.println(
    "postgres: a detached copy kept back the reply that waited in it and owed nobody the end of an open case; its original told the desk of both",
  )
}

fn settlement_of(store: Store(Postgres), w: World, copy: Pool) {
  let assert [#(receipt, _)] =
    rows(
      copy,
      "SELECT substr(id, 7), '' FROM office.shire_obligations WHERE owner = 'cases:open'",
    )
  runtime.settlement(store, receipt, w.office.cases)
}

pub fn cloned(admin: Pool, from: String, to: String) -> Pool {
  refused(admin, from)
  installed.create(admin, to <> " TEMPLATE " <> from)
  allowed(admin, from)
  few(to)
}

/// The server takes 100 connections in all.
pub fn few(name: String) -> Pool {
  installed.connect(name, pog.pool_size(_, 3))
}

pub fn refused(admin: Pool, database: String) -> Nil {
  installed.execute(
    admin,
    "ALTER DATABASE " <> database <> " ALLOW_CONNECTIONS false",
  )
  let _ =
    installed.number(
      admin,
      "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE datname = '"
        <> database
        <> "'",
    )
  Nil
}

pub fn allowed(admin: Pool, database: String) -> Nil {
  installed.execute(
    admin,
    "ALTER DATABASE " <> database <> " ALLOW_CONNECTIONS true",
  )
}
