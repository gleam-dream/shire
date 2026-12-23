//// What waits while the other context of a request does not answer. It
//// measures, so `scripts/check` runs it beside nothing.

import folio/runtime.{Accepted}
import folio/telemetry.{Called, Deliver}
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/otp/static_supervisor as supervisor
import gleam/time/duration
import installed
import owing.{Approve}
import owing_check.{type World, World, insist, now, opened, stop, until, working}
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
  report("nothing held", quiet_run)
  // A busy machine alone has made it more than a second.
  let assert True = quiet_run < 2500

  // The office cannot take one request: another transaction has its case.
  let assert Accepted(Nil) =
    insist(w.asking, "held", w.desk.ask, #("held", due))
  let release =
    holding(
      "hub",
      "INSERT INTO office.folio_instances (owner, revision, turn) VALUES ('cases:held', 1, 'none')",
    )
  let took = late(w, north, "request ")
  report("a request held at the office", took)
  let assert True = took < 4500
  release()
  until_idle_but(w, north)

  // The desk cannot take one reply. That is another loop of its worker.
  let assert Accepted(_) =
    insist(w.cases, "held approve", w.office.cases, Approve("held"))
  let release =
    holding(
      "north",
      "INSERT INTO desk.folio_instances (owner, revision, turn) VALUES ('told:held', 1, 'none')",
    )
  // Its delivery has a worker's limit too, five attempts at a lock, and the
  // reply is offered again.
  let events = process.new_subject()
  let cases = installed.observed(w.cases, process.send(events, _))
  let assert Ok(asking) =
    runtime.link(
      installed.open(w.desk.definition, north),
      owing.questions(w.desk, w.office),
      to: cases,
    )
  let took = late(World(..w, asking:), north, "reply ")
  report("a reply held at the desk", took)
  // In one loop with the rest it would be the 3.8 s of a held request.
  let assert True = took < 2500
  let tries = fetched(events, [])
  let assert [_, ..] = tries
  list.each(tries, fn(try) {
    let assert #(telemetry.Failed("retry later"), ms) = try
    let assert True = ms < 4500 as int.to_string(ms)
  })
  io.println(
    "postgres: the held reply was offered "
    <> int.to_string(list.length(tries))
    <> " times, each for at most "
    <> int.to_string(list.fold(tries, 0, fn(most, t) { int.max(most, t.1) }))
    <> " ms",
  )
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

/// How each delivery of a reply ended, and how long it took in ms.
fn fetched(events, seen) {
  case process.receive(events, 0) {
    Ok(Called(call: Deliver("folio_reply", ..), ending:, spent: s, ..)) -> {
      let us =
        s.instance
        + s.place
        + s.connection
        + s.running
        + s.commit
        + s.receiver
        + s.rest
      fetched(events, [#(ending, us / 1000), ..seen])
    }
    Ok(_) -> fetched(events, seen)
    Error(Nil) -> seen
  }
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

/// Another session runs this and stays in its transaction until it is ended.
/// The driver gives a call up after 5 s and closes the connection, but the
/// server goes on with the statement.
fn holding(database: String, statement: String) -> fn() -> Nil {
  let session = installed.connect(database, pog.pool_size(_, 1))
  let sql =
    "DO $$ BEGIN " <> statement <> "; PERFORM pg_sleep(300); END $$ -- holding"
  process.spawn(fn() {
    pog.query(sql) |> pog.execute(pog.named_connection(session))
  })
  let pool = installed.connect(database, pog.pool_size(_, 1))
  let held = fn(what) {
    installed.number(
      pool,
      "SELECT count("
        <> what
        <> ") FROM pg_stat_activity WHERE query LIKE 'DO $$%-- holding' AND state = 'active' AND wait_event = 'PgSleep'",
    )
  }
  until("the held lock", 250, fn() { held("*") == 1 })
  fn() {
    let assert 1 = held("pg_terminate_backend(pid)")
    until("the lock's end", 250, fn() { held("*") == 0 })
  }
}

/// The most that work of the desk's own ran late, in ms by its database's
/// clock, with only the desk's worker.
fn late(w: World, north: Pool, prefix: String) -> Int {
  let items = 120
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(w.asking, duration.milliseconds(20)))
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
