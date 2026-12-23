//// What a context knows of the messages that it sent over a link, on PostgreSQL:
//// after its code has changed, after a restore, and when the other context is
//// gone. `scripts/check` runs it.

import folio/error.{Rejected, Unacknowledged}
import folio/link.{type Link}
import folio/port.{type Postgres}
import folio/runtime.{type Store, Accepted}
import gleam/erlang/process
import gleam/io
import gleam/list
import installed
import owing.{type Desk, type Office, Approve}
import owing_check.{type World, World, insist, now, rows, until, working}
import pair
import pog
import reply_check.{database, owed, quiet, told, until_idle}

type Pool =
  process.Name(pog.Message)

/// `scripts/planted` runs them by name, each with one guard taken out.
const scenarios = [#("changed", changed), #("another", another)]

pub fn main() -> Nil {
  let admin = installed.connect("postgres", pog.pool_size(_, 2))
  let only = scenario()
  use #(name, run) <- list.each(scenarios)
  case only == "" || only == name {
    True -> alone(fn() { run(admin) })
    False -> Nil
  }
}

/// Each scenario has pools of its own, and the server only so many places.
@external(erlang, "folio_test_ffi", "alone")
fn alone(scenario: fn() -> Nil) -> Nil

@external(erlang, "folio_test_ffi", "scenario")
fn scenario() -> String

type Linking =
  fn(Desk(Postgres), Office(Postgres)) -> Link

/// A desk and an office, each in a database of its own.
fn offices(admin: Pool, name: String) -> #(Pool, Pool) {
  let desk = database(admin, name <> "_desk")
  let office = database(admin, name <> "_office")
  installed.new(desk, "desk", 1, [owing.told_table])
  installed.new(office, "office", 1, [owing.case_table])
  #(desk, office)
}

fn opened(pools: #(Pool, Pool), linking: Linking) -> World {
  let desk = owing.desk(owing.told_postgres())
  let office = owing.office(owing.case_postgres(), owing.shared)
  let cases = runtime.checked(installed.open(office.definition, pools.1))
  let asking = installed.open(desk.definition, pools.0)
  let assert Ok(asking) = runtime.link(asking, linking(desk, office), to: cases)
  World(pools.1, desk, office, asking, cases)
}

/// Deliver what waits at the desk. Gives the ID of the one item, and what became
/// of it.
fn deliver_one(store: Store(Postgres)) {
  let assert Ok([ticket]) = runtime.ready(store, 10)
  let delivered = runtime.deliver(store, ticket)
  #(runtime.id(ticket), delivered)
}

fn cases(office: Pool) -> List(#(String, String)) {
  rows(office, "SELECT id, status FROM office.cases ORDER BY 1")
}

/// A release changes what a link makes of a message and of its answer. What was
/// taken before is known by the sender's text, whoever sends it again.
fn changed(admin: Pool) -> Nil {
  let pools = offices(admin, "changed")
  let w = opened(pools, owing.questions)
  let due = now(w) + 600_000
  let ask = fn(id) {
    let assert Accepted(Nil) = insist(w.asking, id, w.desk.ask, #(id, due))
    let assert #(item, Ok(_)) = deliver_one(w.asking)
    owed(w, id, 1)
    item
  }
  let approve = fn(id) {
    let assert Accepted("approved") =
      insist(w.cases, id <> " approve", w.office.cases, Approve(id))
  }
  let before = ask("before")
  approve("before")
  until_idle(w, pools.0)
  let queued = ask("queued")
  approve("queued")
  let open = ask("open")
  let after = opened(pools, owing.reworded)
  // The answer was taken with the old words. It is a repeat with the new ones.
  let assert Ok(Nil) = runtime.send_again(after.asking, before)
  let assert [#(_, "approved")] = told(pools.0, "before")
  // The request brings the answer, and the reply in the queue is a repeat of it.
  let assert Ok(Nil) = runtime.send_again(after.asking, queued)
  let assert Ok(Nil) = runtime.send_again(after.asking, open)
  approve("open")
  until_idle(after, pools.0)
  let assert [#(_, "later approved")] = told(pools.0, "queued")
  let assert [#(_, "later approved")] = told(pools.0, "open")
  let assert [_, _, _] = cases(pools.1)

  // A message that wants no answer.
  installed.new(pools.0, "asker", 1, [])
  installed.new(pools.1, "helper", 1, [])
  let asker = pair.asker()
  let helper = pair.helper()
  let far = installed.open(helper.definition, pools.1)
  let linked = fn(command) {
    let assert Ok(store) =
      installed.open(asker.definition, pools.0)
      |> runtime.link(
        link.forward(from: asker.news, to: helper.answer, command:),
        to: far,
      )
    store
  }
  let s = linked(fn(text) { text })
  let assert Ok(_) = runtime.submit(s, "tell", asker.tell, "yes")
  let assert #(item, Ok(_)) = deliver_one(s)
  let assert Ok(Nil) =
    runtime.send_again(linked(fn(text) { "other " <> text }), item)
  let assert 1 =
    installed.number(pools.1, "SELECT count(*) FROM helper.folio_journal")
  io.println(
    "postgres: a release changed what a link makes of a message and of its answer; what had been taken before was a repeat, sent again or taken from the queue",
  )
}

/// The desk was restored to before its request, and has given the message ID to
/// another one, which the link does not tell from the first. The office refuses
/// it, and the desk does not take the first one's answer for it.
fn another(admin: Pool) -> Nil {
  let pools = offices(admin, "another")
  let w = opened(pools, owing.vague)
  let due = now(w) + 600_000
  let ask = fn(id, request) {
    let assert Accepted(Nil) = insist(w.asking, id, w.desk.ask, request)
    Nil
  }
  ask("7", #("a", due))
  let assert #(first, Ok(_)) = deliver_one(w.asking)
  installed.execute(
    pools.0,
    "TRUNCATE desk.folio_journal, desk.folio_instances, desk.told",
  )
  ask("7", #("a", due + 1))
  let assert #(second, Error(fault)) = deliver_one(w.asking)
  let assert True = first == second
  let assert Unacknowledged(Rejected("reused id")) = fault
  let assert Accepted("approved") =
    insist(w.cases, "approve", w.office.cases, Approve("a"))
  let held = fn(store) {
    let assert Ok(held) = runtime.quarantined(store, 10)
    list.map(held, fn(item) { #(item.id, item.reason) })
  }
  working(w, fn() {
    until("the reply's quarantine", 500, fn() { held(w.cases) != [] })
    until("the request's quarantine", 500, fn() { held(w.asking) != [] })
  })
  let assert [#(reply, reason)] = held(w.cases)
  let assert True =
    reason
    == "rejected internal the request here with this ID is not the one that this reply answers"
    as reason
  let assert True = held(w.asking) == [#(second, "rejected reused id")]
  let assert [] = told(pools.0, "a")

  // What OPERATIONS.md says: both go, and the request comes under another ID.
  installed.execute(
    pools.0,
    "DELETE FROM desk.folio_pending WHERE id = '" <> second <> "'",
  )
  installed.execute(
    pools.1,
    "DELETE FROM office.folio_pending WHERE id = '" <> reply <> "'",
  )
  ask("8", #("a", due + 1))
  until_idle(w, pools.0)
  let assert True = quiet(w, pools.0)
  let assert [#(_, "exists")] = told(pools.0, "a")
  io.println(
    "postgres: a restored desk gave the ID of a lost request to another one; the office refused it, though the link makes the same of both, and the answer to the first one was set aside",
  )
}
