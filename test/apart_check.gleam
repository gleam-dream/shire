//// What one listener that is stopped, slow or failing does to the other
//// listeners of its sender and to the sender's own work. `scripts/check` runs
//// it, and `scripts/planted` runs scenarios by name.

import fan.{type Hub, numbered}
import folio/port.{type Postgres}
import folio/runtime.{type Store, Accepted}
import folio/workflow.{type Address}
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/otp/static_supervisor as supervisor
import gleam/time/duration
import installed
import owing_check.{insist, stop, until}
import pair
import pog
import reply_check.{allowed, database, refused}

type Pool =
  process.Name(pog.Message)

const scenarios = [
  #("stopped", stopped),
  #("slow", slow),
  #("stubborn", stubborn),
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

@external(erlang, "folio_test_ffi", "micros")
fn micros() -> Int

/// The most that anything healthy may be late, in ms. It is a few ms, a busy
/// machine makes it a second, and behind a listener that is away it is never
/// less than the 5 s that its items keep every lane.
const bound = 4500

type World {
  World(
    hub: Hub(Postgres),
    store: Store(Postgres),
    /// The hub's database. The healthy listeners `two` and `three` are there
    /// too, so that one query sees both sides.
    pool: Pool,
    /// The database of the listener `one`.
    one: Pool,
  )
}

fn world(admin: Pool, name: String) -> World {
  let pool = database(admin, name)
  let one = database(admin, name <> "_one")
  let hub = fan.hub(["one", "two", "three"])
  installed.new(pool, "hub", 1, [])
  let listeners = {
    use #(schema, at) <- list.map([
      #("one", one),
      #("two", pool),
      #("three", pool),
    ])
    installed.new(at, schema, 1, [])
    let helper = pair.helper_in(schema)
    // Each listener has a pool of its own, as an application gives it.
    let served = case schema {
      "one" -> one
      _ -> installed.connect(name, pog.pool_size(_, 8))
    }
    #(helper, installed.open(helper.definition, served))
  }
  let links = fan.links(hub, list.map(listeners, fn(l) { l.0 }))
  let store = {
    use store, #(link, #(_, to)) <- list.fold(
      list.zip(links, listeners),
      installed.open(hub.definition, pool),
    )
    let assert Ok(store) = runtime.link(store, link, to:)
    store
  }
  World(hub:, store:, pool:, one:)
}

/// What a listener's turn does before it is saved.
fn before_each(pool: Pool, schema: String, statement: String) -> Nil {
  installed.execute(
    pool,
    "CREATE FUNCTION public.before_each() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN "
      <> statement
      <> " RETURN NEW; END $$",
  )
  installed.execute(
    pool,
    "CREATE TRIGGER before_each BEFORE INSERT ON "
      <> schema
      <> ".folio_journal FOR EACH ROW EXECUTE FUNCTION public.before_each()",
  )
}

fn healed(pool: Pool, schema: String) -> Nil {
  installed.execute(
    pool,
    "DROP TRIGGER before_each ON " <> schema <> ".folio_journal",
  )
}

fn submitted(
  w: World,
  to: Address(String, Nil, Nil),
  texts: List(String),
) -> Nil {
  let answers = process.new_subject()
  use texts <- list.each(list.sized_chunk(texts, 16))
  list.each(texts, fn(text) {
    process.spawn(fn() {
      process.send(answers, insist(w.store, text, to, text))
    })
  })
  use _ <- list.each(texts)
  let assert Ok(Accepted(Nil)) = process.receive(answers, 20_000)
}

fn working(w: World, work: fn() -> a) -> #(a, Int) {
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(w.store, duration.milliseconds(20)))
    |> supervisor.start
  let result = work()
  let began = micros()
  let assert Ok(Nil) = stop(tree.pid)
  #(result, { micros() - began } / 1000)
}

/// `count(*)`, and the most ms between two moments, both of the same server.
fn late(pool: Pool, moments: String, from: String) -> #(Int, Int) {
  let assert Ok(pog.Returned(_, [found])) =
    pog.query(
      "SELECT count(*), coalesce(max("
      <> moments
      <> "), 0)::bigint FROM "
      <> from,
    )
    |> pog.returning({
      use count <- d.field(0, d.int)
      use most <- d.field(1, d.int)
      d.success(#(count, most))
    })
    |> pog.execute(pog.named_connection(pool))
  found
}

fn reached(w: World, workflow: String, sender: String, prefix: String) {
  let from = "hub." <> "folio_journal s JOIN " <> workflow <> " r ON r.owner = "
  fn(there: String) {
    late(
      w.pool,
      "r.moment - s.moment",
      from
        <> "'"
        <> there
        <> ":' || split_part(s.owner, ':', 2) WHERE starts_with(s.owner, '"
        <> sender
        <> ":"
        <> prefix
        <> " ')",
    )
  }
}

/// For five seconds, twenty times a second, an event for every listener and
/// work of the sender's own, while `one` is in trouble. Everything else has to
/// be in time.
fn in_time(w: World, what: String, prefix: String) -> Nil {
  let n = 100
  let slowest = process.new_subject()
  list.each(numbered(prefix, n), fn(text) {
    process.spawn(fn() {
      let began = micros()
      let assert Accepted(Nil) = insist(w.store, text, w.hub.tell, text)
      process.send(slowest, { micros() - began } / 1000)
      insist(w.store, "later " <> text, w.hub.later, #(text, True))
    })
    process.sleep(50)
  })
  let callers =
    list.fold(numbered(prefix, n), 0, fn(most, _) {
      let assert Ok(ms) = process.receive(slowest, 20_000)
      int.max(most, ms)
    })
  let looks = fn() {
    [
      #("two", reached(w, "two.folio_journal", "tell", prefix)("answer")),
      #("three", reached(w, "three.folio_journal", "tell", prefix)("answer")),
      #("its replies", reached(w, "hub.folio_journal", "tell", prefix)("told")),
      #(
        "own work",
        late(
          w.pool,
          "r.moment - a.moment - 10",
          "hub.folio_journal r JOIN hub.folio_journal a ON a.owner = r.owner
            AND a.id LIKE 'input:%' AND r.id NOT LIKE 'input:%'
            WHERE starts_with(r.owner, 'later:" <> prefix <> " ')",
        ),
      ),
    ]
  }
  let found = settled(looks, n, 100)
  let said =
    list.map([#("callers", #(n, callers)), ..found], fn(one) {
      let #(who, #(count, most)) = one
      who
      <> " "
      <> int.to_string(count)
      <> " in "
      <> int.to_string(most)
      <> " ms"
    })
    |> list.fold(what <> ", of " <> int.to_string(n) <> ":", fn(all, one) {
      all <> " " <> one <> ";"
    })
  io.println("postgres: " <> said)
  let assert True =
    callers <= bound
    && list.all(found, fn(one) { one.1.0 == n && one.1.1 <= bound })
    as said
  Nil
}

/// Look until everything is there, or for `left` times 100 ms.
fn settled(looks, n: Int, left: Int) {
  let found: List(#(String, #(Int, Int))) = looks()
  case left == 0 || list.all(found, fn(one) { one.1.0 == n }) {
    True -> found
    False -> {
      process.sleep(100)
      settled(looks, n, left - 1)
    }
  }
}

fn waiting(w: World) -> Int {
  installed.number(w.pool, "SELECT count(*) FROM hub.folio_pending")
}

/// The listener that was away has everything once, and nothing was paused.
fn caught_up(w: World, sent: Int) -> Nil {
  let assert 0 =
    installed.number(
      w.pool,
      "SELECT count(*) FROM hub.folio_pending WHERE paused",
    )
  until("the backlog of one", 6000, fn() { waiting(w) == 0 })
  let assert True =
    installed.number(w.one, "SELECT count(*) FROM one.folio_journal") == sent
  Nil
}

/// `one` takes no connection, and 2,000 events wait for it already.
fn stopped(admin: Pool) -> Nil {
  let w = world(admin, "stopped")
  submitted(w, w.hub.note, numbered("before", 2000))
  refused(admin, "stopped_one")
  let _ = {
    use <- working(w)
    in_time(w, "a listener stopped with 2,000 events waiting", "stopped")
    allowed(admin, "stopped_one")
    caught_up(w, 2100)
  }
  Nil
}

/// Each turn of `one` takes a second, and 400 events wait for it.
fn slow(admin: Pool) -> Nil {
  let w = world(admin, "slow")
  submitted(w, w.hub.note, numbered("before", 400))
  before_each(w.one, "one", "PERFORM pg_sleep(1);")
  let #(_, took) = {
    use <- working(w)
    in_time(w, "a listener that takes a second for a turn", "slow")
    let assert True = waiting(w) > 200
  }
  // The pages of all loops end within one budget.
  io.println(
    "postgres: a worker beside it stopped in " <> int.to_string(took) <> " ms",
  )
  let assert True = took < 8500
  healed(w.one, "one")
  let _ = working(w, fn() { caught_up(w, 500) })
  Nil
}

/// More than a page of items fail at `one` each time, after two seconds. The
/// listener is well otherwise, and its other events reach it between them. One
/// that failed is due again at once here: a loop that always began at the oldest
/// would never come to the others.
fn stubborn(admin: Pool) -> Nil {
  let w = world(admin, "stubborn")
  submitted(w, w.hub.note, numbered("stuck", 20))
  // Commands are in base64.
  before_each(
    w.one,
    "one",
    "IF starts_with(NEW.owner, 'answer:stuck') THEN PERFORM pg_sleep(2);
     RAISE EXCEPTION 'stuck' USING ERRCODE = '53400'; END IF;",
  )
  list.each(
    [
      "CREATE FUNCTION public.at_once() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.available = 0; RETURN NEW; END $$",
      "CREATE TRIGGER at_once BEFORE UPDATE ON hub.folio_pending FOR EACH ROW EXECUTE FUNCTION public.at_once()",
    ],
    installed.execute(w.pool, _),
  )
  let _ = {
    use <- working(w)
    in_time(w, "a listener with 20 events that keep failing", "beside")
    let at_one = fn() {
      installed.number(
        w.one,
        "SELECT count(*) FROM one.folio_journal WHERE starts_with(owner, 'answer:beside')",
      )
    }
    until("the other events of that listener", 3000, fn() { at_one() == 100 })
    // The listener has an event a moment before its sender is done with it.
    until("only what keeps failing", 250, fn() { waiting(w) == 20 })
    process.sleep(100)
    let assert 20 = waiting(w)
    healed(w.one, "one")
    caught_up(w, 120)
  }
  io.println(
    "postgres: 100 other events reached that listener between 20 that kept failing, and those followed when it was repaired",
  )
}
