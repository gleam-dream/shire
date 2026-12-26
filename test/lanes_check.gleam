//// A worker beside work that does not end, on PostgreSQL: one turn that is
//// held, or more callers than a context takes. `test/page_test.gleam` has the
//// rules of a page without a database. `scripts/check` runs it, and
//// `scripts/planted` runs scenarios by name.
////
//// It counts what is delivered and in which order, and never asks that
//// something is quick enough.

import gleam/bool
import gleam/erlang/process.{type Name, type Pid, type Subject}
import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import installed
import owing_check.{insist, until}
import pog
import shire/codec
import shire/context
import shire/error
import shire/internal/meter
import shire/internal/protocol
import shire/internal/sql
import shire/port.{type Postgres}
import shire/runtime.{Accepted}
import shire/telemetry
import shire/workflow.{type Address}

type Pool =
  Name(pog.Message)

type Store =
  runtime.Store(Postgres)

/// A turn or a receiver that has begun and waits until it is let go.
type Held {
  Held(instance: String, item: String, by: Pid, go: Subject(Nil))
}

type World {
  World(
    pool: Pool,
    store: Store,
    /// One instance does one item, now.
    work: Address(#(String, String), Nil, Nil),
    /// The item is queued for that instance, or behind a letter if it says so.
    /// With `alone` only the letter is, whose name is the first word.
    queue: Address(#(String, String), Nil, Nil),
    /// The turns of an instance whose name begins with `held`.
    held: Subject(Held),
  )
}

const scenarios = [
  #("free", free),
  #("backlog", backlog),
  #("followed", followed),
  #("stopped", stopped),
  #("failing", failing),
  #("starved", starved),
  #("dying", dying),
  #("endless", endless),
  #("crowd", crowd),
  #("fewer", fewer),
  #("letters", letters),
  #("broken", broken),
]

pub fn main() -> Nil {
  let admin = installed.connect("postgres", pog.pool_size(_, 2))
  let only = scenario()
  use #(name, run) <- list.each(scenarios)
  case only == "" || only == name {
    True ->
      alone(fn() {
        installed.create(admin, "lanes_" <> name)
        run(world("lanes_" <> name))
      })
    False -> Nil
  }
}

@external(erlang, "shire_test_ffi", "alone")
fn alone(scenario: fn() -> Nil) -> Nil

@external(erlang, "shire_test_ffi", "scenario")
fn scenario() -> String

@external(erlang, "shire_test_ffi", "micros")
fn micros() -> Int

/// How many turns of a context have a place, and how many wait for one.
@external(erlang, "shire_test_ffi", "places")
fn places(scope: #(pog.Connection, String)) -> #(Int, Int)

fn world(database: String) -> World {
  // More connections than places, so that none waits for one.
  let pool = installed.connect(database, pog.pool_size(_, 20))
  installed.new(pool, "lanes", 1, [])
  let held = process.new_subject()
  let pair = codec.pair(codec.text, codec.text)
  let at = fn(ctx, name, key) {
    workflow.at(
      ctx,
      name,
      command: pair,
      key:,
      answer: codec.unit,
      refusal: codec.unit,
    )
  }
  let ctx = context.rooted("lanes", codec.text) |> context.revision(1)
  let #(ctx, work) =
    at(ctx, "work", fn(c: #(String, String)) {
      dies(c.1 == "dies in the key")
      c.0
    })
  // Each item has an instance of its own here: a deadline would take the place
  // of the one before it.
  let #(ctx, queue) =
    at(ctx, "queue", fn(c: #(String, String)) { c.0 <> " " <> c.1 })
  let #(ctx, letters) = workflow.outlet(ctx, "letters", codec.text)
  let #(ctx, soon) = workflow.deadline(ctx, "soon", of: queue, to: work)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        work,
        port.none(),
        decide: fn(_, _, c, _) {
          dies(c.1 == "dies in the rule")
          case c.0 {
            "held" <> _ -> wait(held, c.0, c.1)
            _ -> Nil
          }
          workflow.Accept(Nil, Nil)
        },
        evolve: fn(_, _) { Nil },
        react: fn(_, _) { [] },
      ),
    )
    |> context.workflow(
      workflow.define(
        queue,
        port.none(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, now) {
          let c: #(String, String) = s.command
          case c.1 {
            "letter" -> [
              workflow.in_order([
                workflow.publish(letters, c.0),
                workflow.send(work, #(c.0, "behind the letter")),
              ]),
            ]
            "alone" -> [workflow.publish(letters, c.0)]
            _ -> [
              workflow.arm(
                soon,
                c,
                due: timestamp.add(now, duration.milliseconds(1)),
              ),
            ]
          }
        },
      ),
    )
    |> context.build
  let store = installed.open(definition, pool)
  let name = fn(letter) {
    dies(letter == "dies in the name")
    case string.split(letter, " ") {
      ["none", ..] -> panic as "this letter has no name"
      [name, ..] -> name
      [] -> letter
    }
  }
  let receive = fn(_, letter, _) {
    dies(letter == "dies")
    case letter {
      "a" | "held" <> _ -> Ok(wait(held, letter, letter))
      "none" <> _ -> Error(error.Rejected("the receiver was called"))
      _ -> Ok(Nil)
    }
  }
  let assert Ok(store) =
    runtime.connect(store, letters, one_at_a_time_by: name, to: receive)
  World(pool, store, work, queue, held)
}

/// A process that this one is linked to fails, which no code can catch.
fn dies(here: Bool) -> Nil {
  use <- bool.guard(!here, Nil)
  process.kill(process.spawn(process.sleep_forever))
  process.sleep_forever()
}

fn wait(held: Subject(Held), instance: String, item: String) -> Nil {
  let go = process.new_subject()
  // Application code may do this, and is ended all the same.
  process.trap_exits(item == "endless")
  process.send(held, Held(instance, item, process.self(), go))
  process.receive_forever(go)
}

fn queued(w: World, instance: String, item: String) -> Nil {
  let id = instance <> " " <> item
  let assert Accepted(Nil) = insist(w.store, id, w.queue, #(instance, item))
  Nil
}

fn taken(w: World) -> Held {
  let assert Ok(held) = process.receive(w.held, 60_000) as "no turn is held"
  held
}

/// How many items were done.
fn done(w: World) -> Int {
  installed.number(
    w.pool,
    "SELECT count(*) FROM lanes.shire_journal WHERE machine = 'work'",
  )
}

fn waits(w: World) -> Int {
  installed.number(w.pool, "SELECT count(*) FROM lanes.shire_pending")
}

fn worker(store: Store, poll_ms: Int) -> runtime.Runner {
  let assert Ok(started) = runtime.start(store, duration.milliseconds(poll_ms))
  started.data
}

/// Let every held turn go until this many items are done. One that was held for
/// longer than a turn may take comes again.
fn let_go(w: World, first: Held, all: Int) -> Nil {
  process.send(first.go, Nil)
  use <- until("the held turns", 3000)
  case process.receive(w.held, 0) {
    Ok(held) -> process.send(held.go, Nil)
    Error(Nil) -> Nil
  }
  done(w) == all
}

fn numbers(n: Int) -> List(String) {
  int.range(from: n, to: 0, with: [], run: fn(all, i) {
    [int.to_string(i), ..all]
  })
}

/// More than two pages of other instances are done beside one held turn. Its
/// instance is entered once, and its next item waits.
fn free(w: World) -> Nil {
  queued(w, "held", "first")
  let worker = worker(w.store, 20)
  let first = taken(w)
  let assert "first" = first.item
  queued(w, "held", "second")
  list.each(numbers(40), fn(n) {
    queued(w, "one", n)
    queued(w, "other" <> n, "x")
  })
  until("the others", 3000, fn() { done(w) == 80 })
  let assert Error(Nil) = process.receive(w.held, 0)
    as "the held instance was entered twice at once"
  let_go(w, first, 82)
  let assert Ok(Nil) = runtime.stop(worker)
  io.println(
    "postgres: a worker did 80 items of other instances beside a turn that was held, and none of the same one",
  )
}

/// What a busy instance has waiting is no delay for the others: this worker polls
/// once a minute, and what is due behind it comes all the same. Each instance
/// sees its own in due order, though looks pass over them meanwhile.
///
/// On a machine that stands still the held turn outlives its limit and is put
/// back, and then others may overtake it, as DESIGN.md says. Such a run does not
/// show that nothing waited, so there is another one. A wait that is Shire's own
/// comes each time.
fn backlog(w: World) -> Nil {
  let another = fn(name) {
    fn() {
      installed.create(w.pool, name)
      world(name)
    }
  }
  let runs = [
    fn() { w },
    another("lanes_backlog_2"),
    another("lanes_backlog_3"),
  ]
  let assert True = list.any(runs, fn(run) { behind(run()) == 0 })
    as "items were put back in each of three runs"
  io.println(
    "postgres: 181 items behind 40 of an instance that was held were done without a wait, each instance's in order",
  )
}

/// One run of it. What was not put back is in order in any case. Gives how many
/// items were.
fn behind(w: World) -> Int {
  list.each(numbers(40), fn(n) { queued(w, "held", n) })
  list.each(numbers(60), fn(n) {
    list.each(["a", "b", "c"], fn(name) { queued(w, name, n) })
  })
  queued(w, "last", "x")
  installed.execute(
    w.pool,
    "CREATE TABLE public.queued AS SELECT id, row_number() OVER (ORDER BY due, id) AS place FROM lanes.shire_pending",
  )
  installed.execute(
    w.pool,
    "CREATE TABLE public.put_back (id text PRIMARY KEY)",
  )
  installed.execute(
    w.pool,
    "CREATE FUNCTION public.put_back() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN INSERT INTO public.put_back VALUES (NEW.id) ON CONFLICT DO NOTHING; RETURN NULL; END'",
  )
  installed.execute(
    w.pool,
    "CREATE TRIGGER put_back AFTER UPDATE ON lanes.shire_pending FOR EACH ROW EXECUTE FUNCTION public.put_back()",
  )
  let assert 221 = waits(w)
  let worker = worker(w.store, 60_000)
  let first = taken(w)
  until("the others", 3000, fn() { done(w) == 181 })
  let_go(w, first, 221)
  let assert 0 =
    installed.number(
      w.pool,
      "SELECT count(*) FROM (SELECT place < lag(place) OVER (PARTITION BY owner ORDER BY recorded_at) AS early FROM lanes.shire_journal JOIN public.queued USING (id) WHERE id NOT IN (SELECT id FROM public.put_back)) o WHERE early",
    )
  let assert 221 =
    installed.number(
      w.pool,
      "SELECT count(*) FROM lanes.shire_journal JOIN public.queued USING (id)",
    )
  let assert Ok(Nil) = runtime.stop(worker)
  installed.number(w.pool, "SELECT count(*) FROM public.put_back")
}

/// The letter goes out by another loop, and only once the held turn runs. What
/// follows it goes at once, into a page that is not at its end: this worker polls
/// once a minute.
fn followed(w: World) -> Nil {
  queued(w, "held", "first")
  queued(w, "a", "letter")
  let worker = worker(w.store, 60_000)
  let #(letters, turns) =
    list.partition([taken(w), taken(w)], fn(one) { one.item == "a" })
  let assert [first] = turns
  let assert 0 = done(w)
  list.each(letters, fn(one) { process.send(one.go, Nil) })
  until("what follows the letter", 1000, fn() { done(w) == 1 })
  // The worker ends that turn after a while, and then looks in any case.
  let assert True = process.is_alive(first.by) as "it waited for the held turn"
  let_go(w, first, 2)
  let assert Ok(Nil) = runtime.stop(worker)
  io.println(
    "postgres: what followed a letter was done at once beside a turn that was held",
  )
}

/// While work keeps coming the page never ends, and a worker stops all the same.
/// `page_test` holds that it takes nothing more from then on.
fn stopped(w: World) -> Nil {
  queued(w, "held", "first")
  let worker = worker(w.store, 5)
  let first = taken(w)
  let coming = process.spawn_unlinked(fn() { more(w, 1) })
  until("a long page", 3000, fn() { done(w) > 80 })
  let ended = process.new_subject()
  process.spawn(fn() {
    let from = micros()
    let assert Ok(Nil) = runtime.stop(worker)
    process.send(ended, { micros() - from } / 1000)
  })
  process.send(first.go, Nil)
  let ms = next(w, ended)
  let before = done(w)
  until("more work", 3000, fn() { waits(w) > 40 })
  process.kill(coming)
  let assert True = done(w) == before
  io.println(
    "postgres: a worker stopped in the middle of a page that would not have ended, after "
    <> int.to_string(ms)
    <> " ms",
  )
}

/// The next answer, while every held turn goes on. One that was held for longer
/// than a turn may take is tried again, and would be held for good.
fn next(w: World, from: Subject(a)) -> a {
  within(12_000, w, from)
}

fn within(looks: Int, w: World, from: Subject(a)) -> a {
  let assert True = looks > 0 as "no answer came"
  use <- result.lazy_unwrap(process.receive(from, 5))
  case process.receive(w.held, 0) {
    Ok(held) -> process.send(held.go, Nil)
    Error(Nil) -> Nil
  }
  within(looks - 1, w, from)
}

fn more(w: World, n: Int) -> Nil {
  queued(w, "more" <> int.to_string(n), "x")
  more(w, n + 1)
}

/// A look that fails is the last one of its page. The loop waits then, as after
/// any failed poll, and goes on once it can.
fn failing(w: World) -> Nil {
  let events = process.new_subject()
  queued(w, "held", "first")
  queued(w, "a", "x")
  let worker = worker(installed.observed(w.store, process.send(events, _)), 5)
  let first = taken(w)
  until("the other", 3000, fn() { done(w) == 1 })
  let from = micros()
  installed.execute(w.pool, "ALTER SCHEMA lanes RENAME TO away")
  // One look is the page's, and six are of the letters' loop, whose five pauses
  // begin with 5 ms and double. A page that went on would look without a pause.
  let looks = failures(events, 7, 0)
  let took = { micros() - from } / 1000
  installed.execute(w.pool, "ALTER SCHEMA away RENAME TO lanes")
  let assert True = took >= 155
    as { int.to_string(looks) <> " looks in " <> int.to_string(took) <> " ms" }
  queued(w, "b", "x")
  let_go(w, first, 3)
  let assert Ok(Nil) = runtime.stop(worker)
  io.println(
    "postgres: a look that failed ended its page, and the worker went on when it could",
  )
}

/// Queue this many items for one instance, without its key function.
fn put(w: World, instance: String, item: String, many: Int) -> Nil {
  let text = fn(text) {
    "rtrim(translate(encode('" <> text <> "', 'base64'), '+/', '-_'), '=')"
  }
  installed.execute(
    w.pool,
    "INSERT INTO lanes.shire_pending (id, due, machine, command, depth)
     SELECT 'work:' || gen_random_uuid(), (extract(epoch FROM clock_timestamp()) * 1000)::bigint, 'work', " <> text(
      instance,
    ) <> " || '.' || " <> text(item) <> ", 1 FROM generate_series(1, " <> int.to_string(
      many,
    ) <> ")",
  )
  // The next ones are due later.
  process.sleep(2)
}

/// The next item of an instance that is free waits for a few looks, though much
/// is queued behind it for one that is held. This worker polls once a minute.
fn starved(w: World) -> Nil {
  let events = process.new_subject()
  put(w, "held slow", "first", 1)
  put(w, "held", "first", 1)
  put(w, "held slow", "x", 100)
  put(w, "held", "second", 1)
  put(w, "held slow", "x", 1600)
  let worker =
    worker(installed.observed(w.store, process.send(events, _)), 60_000)
  let assert #([free], [_]) =
    list.partition([taken(w), taken(w)], fn(one) { one.instance == "held" })
  // The page has gone to the end of the queue.
  let before = looks(events, 0, 500)
  let assert True = before >= 1700 / 16
  process.send(free.go, Nil)
  let assert "second" = taken(w).item
  let after = looks(events, 0, 500)
  // The one that found it. Those of the turn's own end are no looks.
  let assert True = after <= 4 as { int.to_string(after) <> " looks" }
  let assert Ok(Nil) = runtime.stop(worker)
  io.println(
    "postgres: the next item of a free instance was found after "
    <> int.to_string(after)
    <> " looks, with 1600 items of another one behind it",
  )
}

/// Code whose process dies is a failure of its own item, wherever it runs. The
/// third pauses the item, with a reason, and nothing else notices.
fn dying(w: World) -> Nil {
  let events = process.new_subject()
  put(w, "a", "dies in the key", 1)
  put(w, "b", "dies in the rule", 1)
  queued(w, "dies", "alone")
  queued(w, "dies in the name", "alone")
  queued(w, "held", "killed")
  list.each(numbers(40), fn(n) { queued(w, "one", n) })
  let worker = worker(installed.observed(w.store, process.send(events, _)), 20)
  list.each(numbers(3), fn(_) { process.kill(taken(w).by) })
  until("the others", 3000, fn() { done(w) == 40 })
  let paused = fn() {
    let assert Ok(items) = runtime.quarantined(w.store, 10)
    list.map(items, fn(item) { #(item.failures, item.reason) })
  }
  until("the pauses", 3000, fn() { list.length(paused()) == 5 })
  let assert [#(3, "died")] = list.unique(paused())
  let assert ["died", "died", "died", "died", "died"] = told(events, [])
  // An instance goes on beside its paused item.
  queued(w, "b", "x")
  until("the instance", 3000, fn() { done(w) == 41 })
  whole(w)
  let assert Ok(Nil) = runtime.stop(worker)
  io.println(
    "postgres: a key function, a rule, a receiver and the name of a lane whose process died, and a turn that was killed, were three failures of their items each, beside 40 others",
  )
}

/// A turn that never ends is ended once none of it could commit, and counted.
/// A worker that stops ends it too, though its code traps exits.
fn endless(w: World) -> Nil {
  let events = process.new_subject()
  put(w, "held", "endless", 1)
  let worker = worker(installed.observed(w.store, process.send(events, _)), 20)
  let first = taken(w)
  let from = micros()
  queued(w, "one", "x")
  until("the other", 3000, fn() { done(w) == 1 })
  let again = taken(w)
  let took = { micros() - from } / 1000
  let assert False = process.is_alive(first.by)
  // A begun attempt has 5 s, and may begin after 5 s.
  let assert True = took >= 10_000 as { int.to_string(took) <> " ms" }
  let assert Ok([runtime.Queued(reason: "did not return", ..), ..]) =
    runtime.queues(w.store)
  let assert Ok(Nil) = runtime.stop(worker)
  let assert False = process.is_alive(again.by)
  let assert [] = told(events, [])
  whole(w)
  io.println(
    "postgres: a turn that never returned was ended after "
    <> int.to_string(took)
    <> " ms and counted, and a stop ended its next run",
  )
}

/// Every place and every connection is there again.
fn whole(w: World) -> Nil {
  until("the places", 1000, fn() {
    places(#(pog.named_connection(w.pool), "lanes")) == #(0, 0)
  })
  let has = process.new_subject()
  let db = pog.named_connection(w.pool)
  let all =
    list.map(numbers(20), fn(_) {
      use <- process.spawn
      let _ =
        pog.transaction(db, fn(tx) {
          let assert Ok(_) = pog.query("SELECT 1") |> pog.execute(tx)
          process.send(has, Nil)
          process.sleep_forever()
          Ok(Nil)
        })
      Nil
    })
  list.each(all, fn(_) {
    let assert Ok(Nil) = process.receive(has, 10_000) as "a connection is gone"
  })
  list.each(all, fn(pid) {
    process.unlink(pid)
    process.kill(pid)
  })
}

/// What was told of items that were paused. No page was lost.
fn told(
  events: Subject(telemetry.Event),
  faults: List(String),
) -> List(String) {
  case process.receive(events, 0) {
    Ok(telemetry.PageLost(..)) -> panic as "a page was lost"
    Ok(telemetry.Quarantined(fault:, ..)) -> told(events, [fault, ..faults])
    Ok(_) -> told(events, faults)
    Error(Nil) -> faults
  }
}

/// How many looks there were until none came for so many milliseconds.
fn looks(events: Subject(telemetry.Event), seen: Int, quiet: Int) -> Int {
  case process.receive(events, quiet) {
    Ok(telemetry.Called(call: telemetry.Upkeep, ..)) ->
      looks(events, seen + 1, quiet)
    Ok(_) -> looks(events, seen, quiet)
    Error(Nil) -> seen
  }
}

/// Wait until so many calls of the worker's own have failed.
fn failures(events: Subject(telemetry.Event), all: Int, seen: Int) -> Int {
  use <- bool.guard(seen >= all, seen)
  let assert Ok(event) = process.receive(events, 60_000) as "no failed look"
  failures(events, all, seen + failure(event))
}

/// 1 for a call of the worker's own that failed.
fn failure(event: telemetry.Event) -> Int {
  case event {
    telemetry.Called(call: telemetry.Upkeep, ending: telemetry.Done, ..) -> 0
    telemetry.Called(call: telemetry.Upkeep, ..) -> 1
    _ -> 0
  }
}

/// Admission takes as many callers of one context, and at first so many have a
/// place.
const callers = 256

const at_once = 8

/// Callers fill the context's queue, and the next one is told `Busy`. The
/// worker is not: it gets a place long before the callers are through.
fn crowd(w: World) -> Nil {
  let events = process.new_subject()
  let store = installed.observed(w.store, process.send(events, _))
  let scope = #(pog.named_connection(w.pool), "lanes")
  let ended = process.new_subject()
  let ask = fn(instance) {
    runtime.submit(store, instance, w.work, #(instance, "x"))
    |> result.replace(Nil)
  }
  let calling = fn(name, from, to) {
    use n <- list.each(list.drop(numbers(to), from))
    process.spawn(fn() { process.send(ended, ask(name <> n)) })
  }
  calling("held", 0, at_once)
  let held = list.map(list.repeat(Nil, at_once), fn(_) { taken(w) })
  calling("caller", at_once, callers)
  let full = #(at_once, callers - at_once)
  until("a full queue", 3000, fn() { places(scope) == full })
  let assert Error(error.Busy) = ask("one more") as "the queue takes no more"
  let worker = worker(store, 20)
  until("the worker in the queue", 1000, fn() { places(scope).1 > full.1 })
  list.each(held, fn(one) { process.send(one.go, Nil) })
  let before = served_before_the_worker(events, 0)
  let assert True = before < callers / 2
    as { int.to_string(before) <> " callers were served first" }
  // How each ends is not in question.
  list.each(numbers(callers), fn(_) { next(w, ended) })
  let assert Ok(Nil) = runtime.stop(worker)
  io.println(
    "postgres: a worker beside "
    <> int.to_string(callers)
    <> " callers had its turn after "
    <> int.to_string(before)
    <> " of them, and one caller more was told Busy",
  )
}

/// A store that allows three places has three turns at once, though the pool has
/// connections for more, and so has a worker on it.
fn fewer(w: World) -> Nil {
  let store = runtime.places(w.store, at_most: 3)
  let scope = #(pog.named_connection(w.pool), "lanes")
  let ended = process.new_subject()
  list.each(numbers(5), fn(n) {
    process.spawn(fn() {
      let name = "held" <> n
      process.send(ended, runtime.submit(store, name, w.work, #(name, "x")))
    })
  })
  until("two that wait", 3000, fn() { places(scope) == #(3, 2) })
  // Those that had a place go, and the two others have theirs.
  list.each(numbers(5), fn(_) { process.send(taken(w).go, Nil) })
  list.each(numbers(5), fn(_) {
    let assert Ok(_) = next(w, ended)
  })
  list.each(numbers(5), fn(n) { queued(w, "held" <> n, "later") })
  let worker = worker(store, 20)
  until("two deliveries that wait", 3000, fn() { places(scope).0 == 3 })
  list.each(numbers(5), fn(_) {
    let one = taken(w)
    let assert True = places(scope).0 <= 3
    process.send(one.go, Nil)
  })
  let assert Ok(Nil) = runtime.stop(worker)
  io.println(
    "postgres: a store that allows three places had three turns at once, called and delivered",
  )
}

/// How many calls ended before the worker's first look did.
fn served_before_the_worker(events: Subject(telemetry.Event), n: Int) -> Int {
  let assert Ok(event) = process.receive(events, 60_000)
  case event {
    telemetry.Called(call: telemetry.Upkeep, ending: telemetry.Done, ..) -> n
    telemetry.Called(call: telemetry.Upkeep, ..) ->
      panic as { "the worker had " <> string.inspect(event) }
    telemetry.Called(ending: telemetry.Accepted, ..) ->
      served_before_the_worker(events, n + 1)
    _ -> served_before_the_worker(events, n)
  }
}

/// Letters to forty others are taken beside one whose receiver does not answer,
/// and the next one of the same name waits for it. A letter whose name raises is
/// never offered, and is paused as after any exception.
fn letters(w: World) -> Nil {
  let gone = fn() {
    installed.number(
      w.pool,
      "SELECT count(*) FROM lanes.shire_journal WHERE machine = 'letters'",
    )
  }
  queued(w, "held first", "alone")
  let worker = worker(w.store, 20)
  let first = taken(w)
  let assert "held first" = first.item
  let ended = process.monitor(first.by)
  // A receiver has 5 seconds. One other letter fits in there on a busy machine too.
  queued(w, "1 x", "alone")
  until("the letter to another", 3000, fn() { gone() == 1 })
  let assert True = process.is_alive(first.by)
    as "a letter waited for one of another name"
  queued(w, "held second", "alone")
  queued(w, "none", "alone")
  list.each(list.drop(numbers(40), 1), fn(n) { queued(w, n <> " x", "alone") })
  until("the letters to others", 3000, fn() { gone() == 40 })
  // The others may take longer than that. Then the call was ended, and its letter
  // comes again or the next one of its name overtakes it. Neither comes before
  // the end of the call: what came first is received first.
  let since =
    process.new_selector()
    |> process.select_map(w.held, Ok)
    |> process.select_specific_monitor(ended, Error)
    |> process.selector_receive(0)
  let assert True = case since {
    Ok(Ok(_)) -> False
    Ok(Error(_)) | Error(Nil) -> True
  }
    as "two letters of one name were on their way at once"
  process.send(first.go, Nil)
  until("the held letters", 3000, fn() {
    case process.receive(w.held, 0) {
      Ok(held) -> process.send(held.go, Nil)
      Error(Nil) -> Nil
    }
    gone() == 42
  })
  until("the pause", 3000, fn() { runtime.quarantined(w.store, 9) != Ok([]) })
  let assert Ok([runtime.Quarantined(workflow: "letters", reason: "raised", ..)]) =
    runtime.quarantined(w.store, 9)
  let assert Ok(Nil) = runtime.stop(worker)
  io.println(
    "postgres: a receiver took 40 letters beside one that it held, and the next of that name only after it",
  )
}

/// A run of a call that waits, and whether its save is to break a constraint
/// that the decision named.
type Run {
  Run(call: String, breaks: Subject(Bool))
}

/// The run after a broken constraint goes in front of those that wait for a
/// place: the call was admitted before, and nobody was in its way.
fn broken(w: World) -> Nil {
  let schema = protocol.Schema("lanes", [], 1)
  let db = pog.named_connection(w.pool)
  let runs = process.new_subject()
  let ask = fn(name) {
    process.spawn(fn() {
      let call = sql.call(db, schema, sql.within(60_000), meter.new(False))
      use tx <- sql.serial(call)
      let breaks = process.new_subject()
      process.send(runs, Run(name, breaks))
      case process.receive_forever(breaks) {
        True -> sql.undo(tx)
        False -> Ok(Nil)
      }
    })
  }
  let next = fn() {
    let assert Ok(run) = process.receive(runs, 60_000)
    run
  }
  list.each(["broken", ..numbers(at_once - 1)], ask)
  let held = list.map(list.repeat(Nil, at_once), fn(_) { next() })
  list.each(list.repeat("waits", 40), ask)
  until("a queue", 3000, fn() { places(#(db, "lanes")) == #(at_once, 40) })
  let assert #([first], held) =
    list.partition(held, fn(run) { run.call == "broken" })
  process.send(first.breaks, True)
  // Its place went to one that waited, and the next one that is free is its own.
  let other = next()
  let assert "waits" = other.call
  until("the second run", 3000, fn() { places(#(db, "lanes")).1 == 40 })
  let assert [one, ..held] = held
  process.send(one.breaks, False)
  let again = next()
  let assert "broken" = again.call
  list.each([again, other, ..held], fn(run) { process.send(run.breaks, False) })
  list.each(numbers(39), fn(_) { process.send(next().breaks, False) })
  io.println(
    "postgres: a turn that broke a constraint ran again before 39 that waited for a place",
  )
}
