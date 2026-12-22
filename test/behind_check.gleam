//// What an operator sees and does about a listener that is behind. `scripts/check` runs it, and
//// `scripts/planted` runs scenarios by name.

import fan.{numbered}
import folio/error.{Rejected}
import folio/port.{type Postgres}
import folio/runtime.{
  type Queued, type Store, Accepted, Outlet, Own, Queued, Reply, Unserved,
}
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/static_supervisor as supervisor
import gleam/string
import installed
import owing
import owing_check.{insist, stop, until}
import pog
import reply_check.{database}

type Pool =
  process.Name(pog.Message)

const scenarios = [
  #("queued", queued),
  #("removed", removed),
  #("resumed", resumed),
]

pub fn main() -> Nil {
  let admin = installed.connect("postgres", pog.pool_size(_, 2))
  let only = scenario()
  use #(name, run) <- list.each(scenarios)
  case only == "" || only == name {
    True -> alone(fn() { run(admin) })
    False -> Nil
  }
}

@external(erlang, "folio_test_ffi", "alone")
fn alone(scenario: fn() -> Nil) -> Nil

@external(erlang, "folio_test_ffi", "scenario")
fn scenario() -> String

fn working(store: Store(Postgres), work: fn() -> a) -> a {
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(store, 20))
    |> supervisor.start
  let result = work()
  let assert Ok(Nil) = stop(tree.pid)
  result
}

fn tell(hub: fan.Hub(Postgres), store, texts: List(String)) -> Nil {
  use text <- list.each(texts)
  let assert Accepted(Nil) = insist(store, text, hub.tell, text)
}

fn queue(store: Store(Postgres), name: String) -> Queued {
  let assert Ok(queues) = runtime.queues(store)
  let assert Ok(found) = list.find(queues, fn(q) { q.queue == Outlet(name) })
  found
}

/// Each part of a backlog by its name, also what this release does not serve.
fn queued(admin: Pool) -> Nil {
  let pool = database(admin, "queued")
  installed.new(pool, "hub", 1, [])
  let hub = fan.hub(["one", "two", "gone"])
  let all = installed.open(hub.definition, pool)
  tell(hub, all, numbered("yes", 3))
  let assert Accepted(Nil) =
    insist(all, "later", hub.later, #("in an hour", True))
  installed.execute(
    pool,
    "UPDATE hub.folio_pending SET due = due + 3600000 WHERE machine = 'later'",
  )
  // The next release has no longer the last outlet, and never served it.
  let hub = fan.hub(["one", "two"])
  let store = installed.open(hub.definition, pool)
  let assert Ok([ticket, ..]) = runtime.ready(store, 10)
  let assert True = runtime.id(ticket) != ""
  installed.execute(
    pool,
    "UPDATE hub.folio_pending SET paused = true, failures = 3, reason = 'no'
     WHERE id = (SELECT max(id) FROM hub.folio_pending WHERE machine = 'two')",
  )
  let assert Ok([
    Queued(Own, pending: 1, late: 0, paused: 0, oldest: None, reason: ""),
    Queued(Outlet("one"), pending: 3, late: 3, paused: 0, oldest: Some(_), ..),
    Queued(Outlet("two"), pending: 3, late: 2, paused: 1, oldest: Some(_), ..),
    Queued(
      Unserved("gone"),
      pending: 3,
      late: 3,
      paused: 0,
      oldest: Some(_),
      ..,
    ),
  ]) = runtime.queues(store)
  // A reply that nobody has fetched.
  let desk_pool = database(admin, "queued_desk")
  installed.new(desk_pool, "desk", 1, [owing.told_table])
  installed.new(pool, "office", 1, [owing.case_table])
  let w = owing_check.opened(desk_pool, pool, owing.shared)
  let assert Accepted(Nil) =
    insist(w.asking, "a", w.desk.ask, #("a", owing_check.now(w) + 600_000))
  let assert Ok([ticket]) = runtime.ready(w.asking, 10)
  let assert Ok(_) = runtime.deliver(w.asking, ticket)
  let assert Accepted("approved") =
    insist(w.cases, "yes", w.office.cases, owing.Approve("a"))
  let assert Ok([Queued(Own, pending: 0, ..), Queued(Reply(to), pending: 1, ..)]) =
    runtime.queues(w.cases)
  let assert True = string.starts_with(to, "folio_reply:desk:")
  io.println(
    "postgres: the queues told the own work, two outlets, one that this release does not have and a reply apart",
  )
}

/// An outlet is removed: nothing new goes there, the rest is delivered, and
/// then the next release does not have it.
fn removed(admin: Pool) -> Nil {
  let pool = database(admin, "removed")
  installed.new(pool, "hub", 1, [])
  let hub = fan.hub(["one", "gone"])
  let store = installed.open(hub.definition, pool)
  tell(hub, store, numbered("yes", 5))
  // Too early: no worker of the next release delivers it.
  let next = fan.hub(["one"])
  let serve = fn(hub: fan.Hub(Postgres), store) {
    use store, outlet <- list.fold(hub.outlets, store)
    let assert Ok(store) =
      runtime.connect(store, outlet, fn(_, _, _) { Ok(Nil) })
    store
  }
  let left = fn(store) {
    let assert Ok(queues) = runtime.queues(store)
    list.fold(queues, 0, fn(sum, q) {
      case q.queue {
        Unserved("gone") | Outlet("gone") -> sum + q.pending
        _ -> sum
      }
    })
  }
  let early = serve(next, installed.open(next.definition, pool))
  working(early, fn() {
    until("the outlet that stayed", 250, fn() {
      queue(early, "one").pending == 0
    })
    process.sleep(200)
    let assert 5 = left(early)
  })
  let store = serve(hub, store)
  working(store, fn() { until("the rest", 250, fn() { left(store) == 0 }) })
  let assert Ok([Queued(Own, ..), Queued(Outlet("one"), ..)]) =
    runtime.queues(early)
  io.println(
    "postgres: five items of an outlet removed too early stayed, under its name, until a release that has it delivered them",
  )
}

/// One call resumes everything that was paused for one reason, also if there
/// is more than a page, and ends also while the cause is still there.
fn resumed(admin: Pool) -> Nil {
  let pool = database(admin, "resumed")
  installed.new(pool, "hub", 1, [])
  let hub = fan.hub(["one"])
  let assert [outlet] = hub.outlets
  let bare = installed.open(hub.definition, pool)
  let answering = fn(answer) {
    let assert Ok(store) = runtime.connect(bare, outlet, fn(_, _, _) { answer })
    store
  }
  let #(broken, whole) = #(
    answering(Error(Rejected("broken"))),
    answering(Ok(Nil)),
  )
  tell(hub, bare, numbered("yes", 1210))
  installed.execute(
    pool,
    "UPDATE hub.folio_pending SET paused = true, failures = 3,
       reason = CASE WHEN n <= 1200 THEN 'rejected broken' WHEN n <= 1205 THEN 'rejected broken too' ELSE 'copied' END
     FROM (SELECT id AS numbered, row_number() OVER (ORDER BY id) AS n FROM hub.folio_pending) o WHERE id = numbered",
  )
  let paused = fn() {
    installed.number(
      pool,
      "SELECT count(*) FROM hub.folio_pending WHERE paused",
    )
  }
  working(broken, fn() {
    let assert Ok(1200) =
      runtime.resume_all(broken, paused_for: "rejected broken")
    until("the second quarantine", 3000, fn() { paused() == 1210 })
  })
  // Two at once: each item is resumed by one of them.
  let counts = process.new_subject()
  list.each([1, 2], fn(_) {
    process.spawn(fn() {
      let assert Ok(n) =
        runtime.resume_all(whole, paused_for: "rejected broken")
      process.send(counts, n)
    })
  })
  let assert Ok(a) = process.receive(counts, 20_000)
  let assert Ok(b) = process.receive(counts, 20_000)
  let assert 1200 = a + b as { int.to_string(a) <> " and " <> int.to_string(b) }
  let assert 10 = paused()
  let assert Ok(0) = runtime.resume_all(whole, paused_for: "rejected broken")
  working(whole, fn() {
    until("the resumed items", 1500, fn() { queue(whole, "one").pending == 10 })
  })
  let assert 10 = paused()
  io.println(
    "postgres: 1,200 items paused for one reason were resumed by one call, once more while their cause was still there, and ten others stayed paused",
  )
}
