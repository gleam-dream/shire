//// What an operator sees and does about a listener that is behind, and how a
//// sender starts while one is away. `scripts/check` runs it, and
//// `scripts/planted` runs scenarios by name.

import fan.{numbered}
import folio/error.{Busy, Mismatch, Rejected, SchemaChanged}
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
import gleam/time/duration
import installed
import owing
import owing_check.{insist, stop, until}
import pair
import pog
import reply_check.{allowed, database, refused}

type Pool =
  process.Name(pog.Message)

const scenarios = [
  #("away", away),
  #("ahead", ahead),
  #("damaged", damaged),
  #("nodes", nodes),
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
    |> supervisor.add(runtime.supervised(store, duration.milliseconds(20)))
    |> supervisor.start
  let result = work()
  let assert Ok(Nil) = stop(tree.pid)
  result
}

/// A sender in a database of its own, with two listeners in theirs. The second
/// is asked, and its reply comes back. Neither is opened.
fn sender(admin: Pool, name: String, second: pair.Helper(Postgres)) {
  let hub = fan.hub(["one", "two"])
  let pool = database(admin, name)
  let pools = [database(admin, name <> "_one"), database(admin, name <> "_two")]
  installed.new(pool, "hub", 1, [])
  let helpers = [pair.helper_in("one"), second]
  let connect = fn(hub: fan.Hub(Postgres), helpers: List(pair.Helper(Postgres))) {
    use store, #(link, #(helper, at)) <- list.fold(
      list.zip(fan.links(hub, helpers), list.zip(helpers, pools)),
      installed.open(hub.definition, pool),
    )
    let to = runtime.unopened(helper.definition, at)
    let assert Ok(store) = runtime.link(store, link, to:)
    store
  }
  let assert [one, two] = pools
  #(hub, pool, one, two, connect, helpers)
}

fn received(pool: Pool, schema: String) -> Int {
  installed.number(
    pool,
    "SELECT count(*) FROM "
      <> schema
      <> ".folio_journal WHERE owner LIKE 'answer:%'",
  )
}

fn told(pool: Pool) -> Int {
  installed.number(
    pool,
    "SELECT count(*) FROM hub.folio_journal WHERE owner LIKE 'told:%'",
  )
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

/// The second listener takes no connection when its sender starts.
fn away(admin: Pool) -> Nil {
  let #(hub, pool, one, two, connect, helpers) =
    sender(admin, "away", pair.helper_in("two"))
  installed.new(one, "one", 1, [])
  installed.new(two, "two", 1, [])
  refused(admin, "away_two")
  let store = connect(hub, helpers)
  let assert [_, second] = helpers
  let unopened = runtime.unopened(second.definition, two)
  // A worker of its own does not start on it, and a call says why.
  let assert Error(_) =
    runtime.start(
      runtime.within(unopened, duration.milliseconds(500)),
      duration.milliseconds(20),
    )
  let assert Error(Busy) =
    runtime.submit(
      runtime.within(unopened, duration.milliseconds(500)),
      "x",
      second.answer,
      "yes x",
    )
  let texts = numbered("yes", 40)
  use <- working(store)
  tell(hub, store, texts)
  until("the listener that is there", 250, fn() { received(one, "one") == 40 })
  until("its receipts", 250, fn() { queue(store, "one").pending == 0 })
  until("a reason", 500, fn() { queue(store, "two").reason != "" })
  let assert Queued(
    pending: 40,
    late: 40,
    paused: 0,
    oldest: Some(_),
    reason:,
    ..,
  ) = queue(store, "two")
  let assert Queued(pending: 0, late: 0, oldest: None, reason: "", ..) =
    queue(store, "one")
  allowed(admin, "away_two")
  // Its own pool may still be connecting again.
  let look = installed.connect("away_two", pog.pool_size(_, 1))
  until("the listener that was away", 1500, fn() { received(look, "two") == 40 })
  until("its replies", 1500, fn() { told(pool) == 40 })
  let assert Ok(#(_, Accepted(_))) =
    runtime.submit(unopened, "x", second.answer, "yes x")
  io.println(
    "postgres: a sender started and served one listener while the other took no connection; its queue said "
    <> reason
    <> ", and once it was back it had everything",
  )
}

/// The second listener's database is at the next release, and then the sender
/// has the new code too.
fn ahead(admin: Pool) -> Nil {
  let #(hub, pool, one, two, connect, helpers) =
    sender(admin, "ahead", pair.helper_in("two"))
  installed.new(one, "one", 1, [])
  installed.new(two, "two", 2, [])
  let store = connect(hub, helpers)
  let assert [first, second] = helpers
  let assert Error(SchemaChanged) =
    runtime.submit(
      runtime.unopened(second.definition, two),
      "x",
      second.answer,
      "yes x",
    )
  let said =
    working(store, fn() {
      tell(hub, store, numbered("yes", 40))
      until("the other listener", 250, fn() { received(one, "one") == 40 })
      until("a reason", 500, fn() { queue(store, "two").reason != "" })
      let assert Queued(late: 40, paused: 0, reason:, ..) = queue(store, "two")
      reason
    })
  let assert True = string.contains(said, "schema changed")
  let assert 0 = received(two, "two")
  let store = connect(hub, [first, pair.helper_at("two", 2)])
  working(store, fn() {
    until("the listener ahead", 1500, fn() { received(two, "two") == 40 })
    until("its replies", 1500, fn() { told(pool) == 40 })
  })
  io.println(
    "postgres: a sender started and served one listener while the other was a release ahead; its queue said "
    <> said
    <> ", and new code delivered everything",
  )
}

/// What `open` refuses, a link refuses when it is first used: nothing runs
/// there, and the queue says so until it is repaired. What the definitions
/// alone tell is refused at once.
fn damaged(admin: Pool) -> Nil {
  let #(hub, pool, one, two, connect, helpers) =
    sender(admin, "damaged", pair.helper_in("two"))
  installed.new(one, "one", 1, [])
  installed.new(two, "two", 1, [
    "ALTER TABLE two.folio_pending ADD COLUMN mistake text",
  ])
  let assert [_, second] = helpers
  let assert Error(SchemaChanged) = runtime.open(second.definition, two)
  let bare = installed.open(hub.definition, pool)
  let assert [_, link] = fan.links(hub, helpers)
  let other = runtime.unopened(pair.helper_in("two").definition, two)
  let assert Error(Mismatch("two")) = runtime.link(bare, link, to: other)
  let store = connect(hub, helpers)
  use <- working(store)
  tell(hub, store, ["yes damaged"])
  until("a reason", 500, fn() { queue(store, "two").reason != "" })
  let assert Queued(late: 1, paused: 0, reason:, ..) = queue(store, "two")
  let assert True = string.contains(reason, "schema changed") as reason
  let assert 0 = received(two, "two")
  installed.execute(two, "ALTER TABLE two.folio_pending DROP COLUMN mistake")
  until("the repaired listener", 1500, fn() { received(two, "two") == 1 })
  io.println(
    "postgres: a link to a schema that open refuses ran nothing there, said so, and delivered once it was repaired",
  )
}

/// Two nodes serve one sender, and only one has the code for the listener's
/// release, as during a release. The other one postpones what it takes, and
/// that delays an item, but holds none back.
fn nodes(admin: Pool) -> Nil {
  let #(hub, pool, one, two, connect, helpers) =
    sender(admin, "nodes", pair.helper_in("two"))
  installed.new(one, "one", 1, [])
  installed.new(two, "two", 2, [])
  let assert [first, _] = helpers
  let old = connect(hub, helpers)
  let new = connect(hub, [first, pair.helper_at("two", 2)])
  use <- working(old)
  use <- working(new)
  list.each(numbered("yes", 200), fn(text) {
    tell(hub, new, [text])
    process.sleep(20)
  })
  until("both listeners", 1000, fn() {
    received(one, "one") == 200 && told(pool) == 200
  })
  let late =
    installed.number(
      pool,
      "SELECT max(r.moment - s.moment)::bigint FROM hub.folio_journal s
       JOIN hub.folio_journal r ON r.owner = 'told:' || split_part(s.owner, ':', 2)
       WHERE s.owner LIKE 'tell:%'",
    )
  io.println(
    "postgres: beside a node with old code for a listener, all of 200 events reached it, the last after "
    <> int.to_string(late)
    <> " ms",
  )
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
    Queued(
      Own,
      pending: 1,
      late: 0,
      paused: 0,
      following: 0,
      oldest: None,
      reason: "",
      untaken: None,
    ),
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
      runtime.connect(
        store,
        outlet,
        one_at_a_time_by: fn(_) { "" },
        to: fn(_, _, _) { Ok(Nil) },
      )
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
    let assert Ok(store) =
      runtime.connect(
        bare,
        outlet,
        one_at_a_time_by: fn(_) { "" },
        to: fn(_, _, _) { answer },
      )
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
    until("the second quarantine", 9000, fn() { paused() == 1210 })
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
    until("the resumed items", 9000, fn() { queue(whole, "one").pending == 10 })
  })
  let assert 10 = paused()
  io.println(
    "postgres: 1,200 items paused for one reason were resumed by one call, once more while their cause was still there, and ten others stayed paused",
  )
}
