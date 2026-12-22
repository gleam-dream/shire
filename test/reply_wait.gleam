//// What waits while the other context of a request does not answer. It
//// measures, so `scripts/check` runs it beside nothing.

import folio/runtime.{Accepted}
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/otp/static_supervisor as supervisor
import installed
import owing.{Approve}
import owing_check.{type World, insist, now, opened, stop, until, working}
import pog
import reply_check.{
  again, allowed, database, owed, quiet, quiet_desk, refused, told, until_idle,
}

type Pool =
  process.Name(pog.Message)

/// The desk has work of its own due every 50 ms, while one request, one reply
/// or the whole office cannot go on. The bounds are those of
/// `examples/src/blocked_page.gleam`.
pub fn main() -> Nil {
  let admin = installed.connect("postgres", pog.pool_size(_, 4))
  let north = database(admin, "north")
  let hub = database(admin, "hub")
  installed.new(north, "desk", 1, [owing.told_table])
  installed.new(hub, "office", 1, [owing.case_table])
  let w = opened(north, hub, owing.shared)
  let due = now(w) + 600_000
  let quiet_run = late(w, north, "quiet ")
  let assert True = quiet_run < 1000
  report("nothing held", quiet_run)

  // The office cannot take one request: another transaction has its case.
  let assert Accepted(Nil) =
    insist(w.asking, "held", w.desk.ask, #("held", due))
  let release =
    holding(
      hub,
      "INSERT INTO office.folio_instances (owner, revision) VALUES ('cases:held', 1)",
    )
  let took = late(w, north, "request ")
  let assert True = took < 4500
  report("a request held at the office", took)
  release()
  until_idle_but(w, north)

  // The desk cannot take one reply. That is another loop of its worker.
  let assert Accepted(_) =
    insist(w.cases, "held approve", w.office.cases, Approve("held"))
  let release =
    holding(
      north,
      "INSERT INTO desk.folio_instances (owner, revision) VALUES ('told:held', 1)",
    )
  let took = late(w, north, "reply ")
  let assert True = took < 1000
  report("a reply held at the desk", took)
  release()
  until_idle(w, north)
  let assert [#("held", "approved")] = told(north, "held")

  // The office is away: its database takes no connection.
  let asked = ["away 1", "away 2", "away 3"]
  list.each(asked, fn(id) {
    let assert Accepted(Nil) = insist(w.asking, id, w.desk.ask, #(id, due))
  })
  refused(admin, "hub")
  let took = late(w, north, "meanwhile ")
  report("the office away", took)
  let assert True = took < 6000
  allowed(admin, "hub")
  let w = opened(north, again("hub"), owing.shared)
  working(w, fn() {
    list.each(asked, fn(id) {
      owed(w, id, 1)
      insist(w.cases, id <> " approve", w.office.cases, Approve(id))
    })
    until("the replies", 1500, fn() { quiet(w, north) })
  })
  list.each(asked, fn(id) {
    let assert True = told(north, id) == [#(id, "approved")]
  })
}

fn until_idle_but(w: World, north: Pool) -> Nil {
  use <- working(w)
  until("the request", 1500, fn() { quiet_desk(north) })
  owed(w, "held", 1)
}

fn report(held: String, late: Int) -> Nil {
  io.println(
    "postgres: "
    <> held
    <> ": the desk's own work was late by "
    <> int.to_string(late)
    <> " ms at most",
  )
}

/// Another session runs this and stays in its transaction until it is told.
fn holding(pool: Pool, sql: String) -> fn() -> Nil {
  let gates = process.new_subject()
  let owner = process.new_subject()
  process.spawn(fn() {
    let gate = process.new_subject()
    let _ =
      pog.transaction(pog.named_connection(pool), fn(db) {
        let assert Ok(_) = pog.query(sql) |> pog.execute(db)
        process.send(gates, gate)
        let _ = process.receive(gate, 120_000)
        Error(Nil)
      })
    process.send(owner, Nil)
  })
  let assert Ok(gate) = process.receive(gates, 5000)
  fn() {
    process.send(gate, Nil)
    let assert Ok(Nil) = process.receive(owner, 5000)
    Nil
  }
}

/// The most that work of the desk's own ran late, in ms by its database's
/// clock, with only the desk's worker.
fn late(w: World, north: Pool, prefix: String) -> Int {
  let items = 120
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(w.asking, 20))
    |> supervisor.start
  let ids =
    list.index_map(list.repeat(Nil, items), fn(_, n) {
      prefix <> int.to_string(n)
    })
  list.each(ids, fn(id) {
    process.spawn(fn() {
      let assert Accepted(Nil) = insist(w.asking, id, w.desk.later, #(id, True))
    })
    process.sleep(50)
  })
  let done = " FROM desk.folio_journal r JOIN desk.folio_journal a
    ON a.owner = r.owner AND a.id LIKE 'input:%' AND r.id NOT LIKE 'input:%'
    WHERE starts_with(r.owner, 'later:" <> prefix <> "')"
  until("the desk's own work", 3000, fn() {
    installed.number(north, "SELECT count(*)" <> done) == items
  })
  let most =
    installed.number(
      north,
      "SELECT max(r.moment - a.moment - 10)::bigint" <> done,
    )
  let assert Ok(Nil) = stop(tree.pid)
  most
}
