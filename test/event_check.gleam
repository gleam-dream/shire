//// Events on PostgreSQL: who gets a copy, from when on, and what stays behind.
//// `scripts/check` runs it, and `scripts/planted` runs scenarios by name.

import feed.{Post}
import folio/codec
import folio/conformance.{call}
import folio/error
import folio/event.{type Subscriber, Announced, Imported}
import folio/internal/engine
import folio/internal/moment
import folio/internal/subscription
import folio/port.{type Postgres}
import folio/runtime.{
  type Queued, Accepted, Erasure, Event, Queued, Subscriber, Unserved,
}
import folio/telemetry
import gate.{gated, held}
import gleam/bool
import gleam/dict
import gleam/dynamic/decode as d
import gleam/erlang/process.{type Name}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import installed
import pog
import reply_check.{allowed, cloned, refused}
import shop.{type Listener, type Shop, Order}

type Pool =
  Name(pog.Message)

type Store =
  runtime.Store(Postgres)

/// The shop in one database, and each listener in one of its own, so that one
/// of them can be restored alone.
type World {
  World(
    pool: Pool,
    selling: Shop(Postgres),
    store: Store,
    listeners: List(#(String, #(Pool, Listener(Postgres), Store))),
  )
}

/// `scripts/planted` runs them by name, each with one guard taken out.
const scenarios = [
  #("fan", fan),
  #("untracked", untracked),
  #("cut", cut),
  #("late", late),
  #("nobody", nobody),
  #("since", since),
  #("past", past),
  #("ended", ended),
  #("restarted", restarted),
  #("renamed", renamed),
  #("together", together),
  #("keys", keys),
  #("unserved", unserved),
  #("away", away),
  #("person", person),
  #("imported", imported),
  #("copying", copying),
  #("lost", lost),
  #("replaced", replaced),
  #("checked", checked),
]

const with_admin = [
  #("twice", twice),
  #("moved", moved),
  #("slow", slow),
  #("clone", clone),
  #("older", older),
  #("granted", granted),
  #("compared", compared),
  #("paired", paired),
]

pub fn main() -> Nil {
  let admin = installed.connect("postgres", pog.pool_size(_, 2))
  let only = scenario()
  let run = fn(name, scenario: fn(World) -> Nil) {
    use <- bool.guard(only != "" && only != name, Nil)
    use <- alone
    scenario(world(admin, name, ["billing", "shipping", "loyalty"]))
  }
  list.each(scenarios, fn(one) { run(one.0, one.1) })
  list.each(with_admin, fn(one) { run(one.0, one.1(admin, _)) })
}

/// Each scenario has pools of its own, and the server only so many places.
@external(erlang, "folio_test_ffi", "alone")
fn alone(scenario: fn() -> Nil) -> Nil

@external(erlang, "folio_test_ffi", "scenario")
fn scenario() -> String

fn world(admin: Pool, name: String, names: List(String)) -> World {
  let database = fn(part) {
    let database = name <> "_" <> part
    installed.create(admin, database)
    installed.connect(database, pog.pool_size(_, 4))
  }
  let pool = database("shop")
  installed.new(pool, "shop", 1, [shop.orders_table])
  let selling = shop.shop(shop.orders_postgres())
  let listeners = {
    use name <- list.map(names)
    let pool = database(name)
    installed.new(pool, name, 1, [shop.heard_table(name)])
    let listener = shop.listener(name, shop.heard_postgres())
    let store = runtime.checked(installed.open(listener.definition, pool))
    #(name, #(pool, listener, store))
  }
  let store = runtime.checked(installed.open(selling.definition, pool))
  World(pool, selling, store, listeners)
}

/// The shop's store as a process has it whose code links these listeners, each
/// under its own name.
fn process_with(w: World, names: List(String)) -> Store {
  linked(w, installed.open(w.selling.definition, w.pool), {
    list.map(names, fn(name) { #(name, name) })
  })
}

fn linked(w: World, store: Store, names: List(#(String, String))) -> Store {
  use store, #(subscriber, listener) <- list.fold(names, store)
  let assert Ok(#(_, there, other)) = list.key_find(w.listeners, listener)
  let link = shop.heard_by(w.selling, subscriber, there)
  let assert Ok(store) = runtime.link(store, link, to: other)
  store
}

fn place(w: World, id: String, total: Int) -> Nil {
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(w.store, id, w.selling.place, Order(id, total))
  Nil
}

/// Deliver what is due, as a worker of this process would, until nothing is.
/// Gives what went wrong.
fn work(store: Store) -> List(error.Fault) {
  let assert Ok(tickets) = runtime.ready(store, 1000)
  let #(done, failed) =
    list.map(tickets, runtime.deliver(store, _)) |> result.partition
  case done {
    [] -> failed
    _ -> work(store)
  }
}

fn pool_of(w: World, name: String) -> Pool {
  let assert Ok(#(pool, _, _)) = list.key_find(w.listeners, name)
  pool
}

/// The orders that a listener has, each with how often it had its effect.
fn heard(w: World, name: String) -> List(#(String, Int)) {
  rows(
    pool_of(w, name),
    "SELECT id, times FROM " <> name <> ".heard ORDER BY id",
  )
}

fn rows(pool: Pool, sql: String) -> List(#(String, Int)) {
  let assert Ok(pog.Returned(_, rows)) =
    pog.query(sql)
    |> pog.returning({
      use a <- d.field(0, d.string)
      use b <- d.field(1, d.int)
      d.success(#(a, b))
    })
    |> pog.execute(pog.named_connection(pool))
    as sql
  rows
}

fn waits(w: World) -> List(#(String, Int)) {
  rows(
    w.pool,
    "SELECT machine, count(*) FROM shop.folio_pending GROUP BY machine ORDER BY 1",
  )
}

/// Each copy has its own retries, pause and receipt.
fn fan(w: World) -> Nil {
  let s = process_with(w, ["billing", "shipping"])
  place(w, "a", 5)
  let assert [#("order_placed", 1)] = waits(w)
  let assert Ok([ticket]) = runtime.ready(s, 10)
  let assert Ok(#(_, runtime.Recorded("order_placed", Accepted(names)))) =
    runtime.deliver(s, ticket)
  let assert "heard by billing, shipping" = names
  let assert Ok(runtime.Reproduced) =
    runtime.replay_delivery(s, runtime.id(ticket))
  // A process that does not know the listeners takes no copy.
  let bare = installed.open(w.selling.definition, w.pool)
  let assert Ok([]) = runtime.ready(bare, 10)
  let assert [] = work(s)
  let assert [#("a", 1)] = heard(w, "billing")
  let assert [#("a", 1)] = heard(w, "shipping")
  // Shipping raises on this one, and billing refuses the next. A refusal ends
  // the delivery, and an exception is shipping's alone.
  place(w, "b", 13)
  place(w, "c", -1)
  use <- supervised(s)
  until("the pause", fn() {
    runtime.quarantined(s, 10) |> result.map(list.length) == Ok(1)
  })
  let assert Ok([paused]) = runtime.quarantined(s, 10)
  let assert "order_placed/shipping" = paused.workflow
  let assert [#("a", 1), #("b", 1)] = heard(w, "billing")
  let assert [#("a", 1)] = heard(w, "shipping")
  // Both looks have the same figures, and a served copy is not `Unserved`.
  let assert Ok([Announced("order_placed", event, [billing, shipping])]) =
    event.overview(s)
  let assert #("billing", "billing.hear", True) = #(
    billing.name,
    billing.listener,
    billing.linked,
  )
  let assert True = shipping.linked
  let assert Ok([own, ..others]) = runtime.queues(s)
  let assert #(runtime.Own, 0) = #(own.queue, own.pending)
  let assert True =
    by_queue(others) == by_queue([event, billing.queued, shipping.queued])
  let assert Queued(Event("order_placed"), pending: 0, ..) = event
  let assert Queued(Subscriber("order_placed", "billing"), pending: 0, ..) =
    billing.queued
  let assert Queued(
    Subscriber("order_placed", "shipping"),
    pending: 1,
    paused: 1,
    untaken: None,
    ..,
  ) = shipping.queued
  io.println(
    "postgres: one announcement gave each listener a copy with its own retries, pause and receipt, and a replay of the copying gave the same",
  )
}

/// An announcing turn reads nothing that every other turn of the context
/// writes, so two of them never run into each other over it.
fn untracked(w: World) -> Nil {
  let _ = process_with(w, ["billing"])
  gated(w.pool, "shop.folio_pending", "order_placed")
  let read = process.new_subject()
  held(w.pool, fn() { place(w, "a", 1) }, fn() {
    rows(
      w.pool,
      "SELECT relation::regclass::text, count(*) FROM pg_locks
         WHERE mode = 'SIReadLock' AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
         GROUP BY 1 ORDER BY 1",
    )
    |> list.map(fn(row) { row.0 })
    |> process.send(read, _)
  })
  let assert Ok(relations) = process.receive(read, 0)
  // The look for its own order is tracked, so the view does show such locks.
  let assert True = list.any(relations, string.contains(_, "orders"))
  let assert [] =
    list.filter(relations, fn(name) {
      string.contains(name, "folio_instances")
      || string.contains(name, "folio_links")
      || string.contains(name, "folio_pending")
    })
  io.println(
    "postgres: an announcing turn took no tracked read of the instances, the queue or the subscriptions",
  )
}

fn by_queue(queues: List(Queued)) -> List(Queued) {
  use a, b <- list.sort(queues)
  string.compare(string.inspect(a.queue), string.inspect(b.queue))
}

/// The subscriber's row and figures, as this process sees them.
fn seen(store: Store, name: String) -> Subscriber {
  let assert Ok([Announced(subscribers:, ..)]) = event.overview(store)
  let assert Ok(one) = list.find(subscribers, fn(one) { one.name == name })
  one
}

fn supervised(store: Store, then: fn() -> Nil) -> Nil {
  let assert Ok(worker) = runtime.start(store, duration.milliseconds(5))
  then()
  let assert Ok(Nil) = runtime.stop(worker.data)
  Nil
}

/// The copies of an event are queued in one transaction, or none is.
fn cut(w: World) -> Nil {
  let s = process_with(w, ["billing", "shipping"])
  place(w, "a", 1)
  list.each(
    [
      "CREATE FUNCTION shop.cut() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'cut' USING ERRCODE = '53100'; END $$",
      "CREATE TRIGGER cut BEFORE INSERT ON shop.folio_pending FOR EACH ROW WHEN (NEW.machine = 'order_placed/shipping') EXECUTE FUNCTION shop.cut()",
    ],
    installed.execute(w.pool, _),
  )
  // Billing's copy was written before the failure, and went with it.
  let assert [error.Storage("53100")] = work(s)
  let assert [#("order_placed", 1)] = waits(w)
  let assert [] = heard(w, "billing")
  installed.execute(w.pool, "DROP TRIGGER cut ON shop.folio_pending")
  let assert [] = work(s)
  let assert [#("a", 1)] = heard(w, "billing")
  let assert [#("a", 1)] = heard(w, "shipping")
  io.println(
    "postgres: a copying that failed at the second copy left the event and no copy, and the next one made both",
  )
}

/// A subscription commits while a copying is open that has looked already. That
/// copying cannot know it. The import that follows can, by the row.
fn late(w: World) -> Nil {
  let old = process_with(w, ["billing"])
  place(w, "a", 1)
  gated(w.pool, "shop.folio_pending", "order_placed/billing")
  let copying = {
    use <- held(w.pool, fn() {
      let assert Ok([ticket]) = runtime.ready(old, 10)
      runtime.deliver(old, ticket)
    })
    process_with(w, ["billing", "loyalty"])
  }
  let assert Ok(#(_, runtime.Recorded(_, Accepted("heard by billing")))) =
    copying
  let new = process_with(w, ["billing", "loyalty"])
  let assert [] = work(new)
  let assert [] = heard(w, "loyalty")
  let assert Ok(Imported(1, 0)) =
    event.import_past(new, w.selling.placed, "loyalty", shop.past(10))
  let assert [] = work(new)
  let assert [#("a", 1)] = heard(w, "loyalty")
  let assert [#("a", 1)] = heard(w, "billing")
  io.println(
    "postgres: a copying that was open when the subscription committed did not know it, and the import after it brought that event, once",
  )
}

/// An event that nobody hears is recorded as that, told to the observer, and
/// seen in the overview.
fn nobody(w: World) -> Nil {
  let told = process.new_subject()
  let s = installed.observed(w.store, process.send(told, _))
  let assert Ok([Announced("order_placed", _, [])]) = event.overview(s)
  place(w, "a", 5)
  supervised(s, fn() { until("the warning", fn() { unheard(told) }) })
  let assert [] = waits(w)
  // A first listener starts from here, and the past is imported.
  let s = process_with(w, ["billing"])
  let assert [] = work(s)
  let assert [] = heard(w, "billing")
  let assert Ok(Imported(1, 0)) =
    event.import_past(s, w.selling.placed, "billing", shop.past(10))
  let assert [] = work(s)
  let assert [#("a", 1)] = heard(w, "billing")
  io.println(
    "postgres: an event without a listener told the observer, left a receipt that says so, and an import brought it later",
  )
}

fn unheard(told: process.Subject(telemetry.Event)) -> Bool {
  case process.receive(told, 0) {
    Ok(telemetry.Unheard("shop", "order_placed", "work:" <> _)) -> True
    Ok(_) -> unheard(told)
    Error(Nil) -> False
  }
}

/// What an old process copies reaches a listener that it does not know. It is
/// served from the first copying after its subscription, not from the first
/// announcement. A process that starts again with the old set changes nothing.
fn since(w: World) -> Nil {
  let old = process_with(w, ["billing", "shipping"])
  place(w, "a", 1)
  let assert [] = work(old)
  // Announced before the subscription, and copied after it.
  place(w, "b", 2)
  let new = process_with(w, ["billing", "shipping", "loyalty"])
  let _again = process_with(w, ["billing", "shipping"])
  place(w, "c", 3)
  let assert [] = work(old)
  let assert [#("order_placed/loyalty", 2)] = waits(w)
  // Its copies wait for a process that has its link.
  let loyalty = seen(old, "loyalty")
  let assert #(False, 2) = #(loyalty.linked, loyalty.queued.pending)
  let assert Unserved("order_placed/loyalty") = loyalty.queued.queue
  let assert [] = work(new)
  let assert [#("b", 1), #("c", 1)] = heard(w, "loyalty")
  let assert [_, _, _] = heard(w, "billing")
  io.println(
    "postgres: a process that did not know the new listener copied for it, and left its copies to one that did",
  )
}

/// The import and the live copies meet in one ID.
fn past(w: World) -> Nil {
  let old = process_with(w, ["billing"])
  list.each(["a", "b", "c", "d"], place(w, _, 1))
  let assert [] = work(old)
  // This one waits to be copied while the import runs.
  place(w, "e", 1)
  let assert Error(error.Obsolete) =
    event.import_past(old, w.selling.placed, "loyalty", shop.past(2))
  let new = process_with(w, ["billing", "loyalty"])
  // The row says something else by now than the event did.
  installed.execute(w.pool, "UPDATE shop.orders SET total = 9 WHERE id = 'e'")
  let import_past = fn() {
    event.import_past(new, w.selling.placed, "loyalty", shop.past(2))
  }
  let assert Ok(Imported(5, 0)) = import_past()
  let assert [] = work(new)
  let assert Ok(Imported(0, 5)) = import_past()
  let assert [#("a", 1), #("b", 1), #("c", 1), #("d", 1), #("e", 1)] =
    heard(w, "loyalty")
  let assert [] = waits(w)
  // Live first, then the import, with another text again.
  place(w, "f", 1)
  let assert [] = work(new)
  installed.execute(w.pool, "UPDATE shop.orders SET total = 9 WHERE id = 'f'")
  let assert Ok(Imported(0, 6)) = import_past()
  let assert [] = work(new)
  let assert Error(error.Invalid("page")) =
    event.import_past(new, w.selling.placed, "loyalty", fn(db, _) {
      shop.past(2)(db, None)
    })
  io.println(
    "postgres: an import took each past order once, whether its live copy came before or after, and also if the row had changed since",
  )
}

/// An ended subscription stays ended, and what it left is seen and deleted on
/// purpose.
fn ended(w: World) -> Nil {
  let both = process_with(w, ["billing", "loyalty"])
  let placed = w.selling.placed
  place(w, "a", 1)
  let assert [] = work(both)
  // The code without the link: copies pile up, and are seen.
  let without = process_with(w, ["billing"])
  place(w, "b", 1)
  place(w, "c", 1)
  let assert [] = work(without)
  let loyalty = fn(store) {
    let one = seen(store, "loyalty")
    #(one.linked, one.queued.pending, one.ended != None)
  }
  let assert #(False, 2, False) = loyalty(without)
  let assert Error(error.Invalid("subscriber")) =
    event.discard(without, placed, "loyalty")
  let assert Ok(Nil) = event.unsubscribe(without, placed, "loyalty")
  let assert Error(error.Obsolete) =
    event.unsubscribe(without, placed, "loyalty")
  // A process that starts again with the old set does not bring it back, and
  // still delivers what waits.
  let stale = process_with(w, ["billing", "loyalty"])
  place(w, "d", 1)
  let assert Ok([ticket, ..]) = runtime.ready(without, 10)
  let assert Ok(_) = runtime.deliver(without, ticket)
  let assert #(True, 2, True) = loyalty(stale)
  let assert Ok(2) = event.discard(without, placed, "loyalty")
  let assert [] = work(stale)
  let assert [#("a", 1)] = heard(w, "loyalty")
  let assert [#("a", 1), #("b", 1), #("c", 1), #("d", 1)] = heard(w, "billing")
  // Taken up again, with the gap filled.
  let assert Error(error.Obsolete) =
    event.import_past(stale, placed, "loyalty", shop.past(10))
  let assert Ok(Nil) = event.resubscribe(stale, placed, "loyalty")
  let assert Ok(Imported(3, 1)) =
    event.import_past(stale, placed, "loyalty", shop.past(10))
  let assert [] = work(stale)
  let assert [#("a", 1), #("b", 1), #("c", 1), #("d", 1)] = heard(w, "loyalty")
  io.println(
    "postgres: a listener that was taken out of the code kept its copies until it was ended, an old process did not bring it back, and a new start with an import left no gap",
  )
}

/// A subscription begins again while a `discard` has a page open. That page
/// deletes what waited before, or nothing: what comes with the new beginning
/// stays, also where it is a copy that the page was about to delete.
fn restarted(w: World) -> Nil {
  let s = process_with(w, ["loyalty"])
  let placed = w.selling.placed
  place(w, "a", 1)
  let copy = fn() {
    let assert Ok(tickets) = runtime.ready(s, 1000)
    use ticket <- list.each(tickets)
    case runtime.workflow(ticket) {
      "order_placed" -> {
        let assert Ok(_) = runtime.deliver(s, ticket)
        Nil
      }
      _ -> Nil
    }
  }
  copy()
  let assert Ok(Nil) = event.unsubscribe(s, placed, "loyalty")
  list.each(
    [
      "CREATE FUNCTION public.shut() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_advisory_xact_lock(78); RETURN OLD; END $$",
      "CREATE TRIGGER shut BEFORE DELETE ON shop.folio_pending FOR EACH ROW WHEN (OLD.machine = 'order_placed/loyalty') EXECUTE FUNCTION public.shut()",
    ],
    installed.execute(w.pool, _),
  )
  let begun = process.new_subject()
  let done = process.new_subject()
  let discarded =
    held(w.pool, fn() { event.discard(s, placed, "loyalty") }, fn() {
      process.spawn(fn() {
        let assert Ok(Nil) = event.resubscribe(s, placed, "loyalty")
        let past = event.import_past(s, placed, "loyalty", shop.past(10))
        process.send(begun, Nil)
        list.each(numbered("fresh", 32), place(w, _, 1))
        copy()
        process.send(done, past)
      })
      // It has to wait for the page, which waits here.
      process.receive(begun, 500)
    })
  let assert Ok(past) = process.receive(done, 20_000)
  installed.execute(w.pool, "DROP TRIGGER shut ON shop.folio_pending")
  let assert [] = work(s)
  let assert 33 = list.length(heard(w, "loyalty"))
    as string.inspect(#(discarded, past, heard(w, "loyalty")))
  // The page came first, or it had to begin anew and came too late.
  let assert True =
    #(discarded, past) == #(Ok(1), Ok(Imported(1, 0)))
    || #(discarded, past) == #(Error(error.Obsolete), Ok(Imported(1, 0)))
    || #(discarded, past) == #(Error(error.Obsolete), Ok(Imported(0, 1)))
  // An ending between two pages, after a new beginning, is another one.
  let ending = fn() {
    let assert Ok(Nil) = event.unsubscribe(s, placed, "loyalty")
    let look = fn(_, _, all) {
      let assert Ok(one) = subscription.find(all, "loyalty")
      let assert Some(ending) = one.ended
      Ok(#(one, ending))
    }
    let assert Ok(found) = engine.subscribed(s, placed, look)
    found
  }
  let #(one, first) = ending()
  let assert Ok(Nil) = event.resubscribe(s, placed, "loyalty")
  place(w, "b", 1)
  copy()
  let #(_, second) = ending()
  let assert Error(error.Obsolete) = engine.discard_page(s, one, first, "")
  let assert [#("order_placed/loyalty", 1)] = waits(w)
  let assert Ok(#(1, Some(_))) = engine.discard_page(s, one, second, "")
  io.println(
    "postgres: a subscription that began again while a discard was at work lost none of 33 copies, and one that had ended again since lost none to the first discard",
  )
}

/// The name in the code is the subscription's for good: another one for the same
/// listener is refused, and the text says to keep it, also after its end.
fn renamed(w: World) -> Nil {
  let link = fn(name) {
    let assert Ok(#(_, there, other)) = list.key_find(w.listeners, "loyalty")
    runtime.link(
      installed.open(w.selling.definition, w.pool),
      shop.heard_by(w.selling, name, there),
      to: other,
    )
  }
  let assert Ok(s) = link("loyalty")
  place(w, "a", 1)
  let assert [] = work(s)
  let kept = fn() {
    let assert Error(error.Invalid(why)) = link("rewards")
    let assert True =
      string.contains(why, "Keep the name \"loyalty\"")
      && string.contains(why, "event.subscribe_again")
      as why
    let assert Ok([Announced(subscribers: [_], ..)]) = event.overview(s)
    Nil
  }
  kept()
  let assert Ok(Nil) = event.unsubscribe(s, w.selling.placed, "loyalty")
  kept()
  let assert Ok(Nil) = event.resubscribe(s, w.selling.placed, "loyalty")
  let assert Ok(s) = link("loyalty")
  place(w, "b", 1)
  let assert [] = work(s)
  let assert [#("a", 1), #("b", 1)] = heard(w, "loyalty")
  io.println(
    "postgres: a listener under another name was refused with the name to keep, also after its subscription had ended, and nothing came twice",
  )
}

/// The link of a process whose code sends this subscriber's copies to that
/// listener.
fn sent(
  w: World,
  subscriber: String,
  listener: String,
) -> Result(Store, error.Fault) {
  let assert Ok(#(_, there, other)) = list.key_find(w.listeners, listener)
  let link = shop.heard_by(w.selling, subscriber, there)
  runtime.link(installed.open(w.selling.definition, w.pool), link, to: other)
}

/// What an operator runs before the release with that link.
fn retarget(
  w: World,
  subscriber: String,
  listener: String,
) -> Result(Nil, error.Fault) {
  let assert Ok(#(_, there, other)) = list.key_find(w.listeners, listener)
  let link = shop.heard_by(w.selling, subscriber, there)
  event.retarget(w.store, link, to: other)
}

fn told(done: Result(a, error.Fault), words: List(String)) -> Nil {
  let assert Error(error.Invalid(why)) = done
  use word <- list.each(words)
  let assert True = string.contains(why, word) as why
  Nil
}

/// A subscription goes where it went, until an operator moves it. Then processes
/// with the old link and with the new one serve it, and no other address does.
fn moved(admin: Pool, w: World) -> Nil {
  let _ = process_with(w, ["billing", "loyalty"])
  // A link by mistake: billing would have each order twice, and loyalty none.
  told(sent(w, "loyalty", "billing"), ["loyalty.hear", "event.retarget"])
  told(retarget(w, "loyalty", "billing"), ["\"billing\"", "subscribe_again"])
  place(w, "a", 1)
  let assert [] = work(process_with(w, ["billing", "loyalty"]))
  let assert [#("a", 1)] = heard(w, "billing")
  let assert [#("a", 1)] = heard(w, "loyalty")
  // A move, with a copy waiting that the old address takes after the backup.
  place(w, "b", 1)
  let assert Ok(old) = sent(w, "loyalty", "loyalty")
  let assert Ok([ticket]) = runtime.ready(old, 10)
  let assert Ok(_) = runtime.deliver(old, ticket)
  let backup = cloned(admin, "moved_shop", "moved_backup")
  told(sent(w, "loyalty", "shipping"), ["event.retarget"])
  let assert Ok(Nil) = retarget(w, "loyalty", "shipping")
  let assert Ok(Nil) = retarget(w, "loyalty", "shipping")
  let assert Error(error.Obsolete) = retarget(w, "nobody", "shipping")
  let one = seen(old, "loyalty")
  let assert #("shipping.hear", ["loyalty.hear"]) = #(one.listener, one.former)
  // Old code starts again during the rollout.
  let assert Ok(old) = sent(w, "loyalty", "loyalty")
  let assert Ok(new) = sent(w, "loyalty", "shipping")
  let mine = fn(store) {
    let assert Ok(tickets) = runtime.ready(store, 10)
    use ticket <- list.each(tickets)
    let assert Ok(_) = runtime.deliver(store, ticket)
  }
  mine(old)
  place(w, "c", 1)
  mine(new)
  mine(new)
  let assert [#("a", 1), #("b", 1)] = heard(w, "loyalty")
  let assert [#("c", 1)] = heard(w, "shipping")
  // What the move does not promise: the old address took this one, the sender did
  // not get to record it, and the new address takes it as well.
  place(w, "d", 1)
  let assert Ok([ticket]) = runtime.ready(old, 10)
  let assert Ok(_) = runtime.deliver(old, ticket)
  installed.execute(
    w.pool,
    "ALTER TABLE shop.folio_journal ADD CONSTRAINT shut CHECK (id NOT LIKE 'work:%') NOT VALID",
  )
  let assert Ok([ticket]) = runtime.ready(old, 10)
  let assert Error(_) = runtime.deliver(old, ticket)
  installed.execute(
    w.pool,
    "ALTER TABLE shop.folio_journal DROP CONSTRAINT shut",
  )
  let assert [] = work(new)
  let assert [#("a", 1), #("b", 1), #("d", 1)] = heard(w, "loyalty")
  let assert [#("c", 1), #("d", 1)] = heard(w, "shipping")
  // Neither address is free for another subscription.
  told(sent(w, "points", "loyalty"), ["\"loyalty\""])
  told(sent(w, "points", "shipping"), ["\"loyalty\""])
  // The way back adds no third address.
  let assert Ok(Nil) = retarget(w, "loyalty", "loyalty")
  let assert ["shipping.hear"] = seen(old, "loyalty").former
  // The backup is from before the move. The new release does not start until the
  // move is made again, and what waited there goes to the new address too.
  let w =
    World(
      ..w,
      pool: backup,
      store: installed.open(w.selling.definition, backup),
    )
  told(sent(w, "loyalty", "shipping"), ["event.retarget"])
  let assert Ok(Nil) = retarget(w, "loyalty", "shipping")
  let assert Ok(new) = sent(w, "loyalty", "shipping")
  place(w, "c", 1)
  let _ = work(new)
  let assert [#("b", 1), #("c", 1), #("d", 1)] = heard(w, "shipping")
  let assert [#("a", 1), #("b", 1), #("d", 1)] = heard(w, "loyalty")
  io.println(
    "postgres: a link to another address was refused, also to one that another subscription had; after a move both releases served it, and a sender restored to before it had to be told again",
  )
}

/// Two processes start at the same moment on a sender without the subscription.
/// One of them writes it, and the other is held to that.
fn together(w: World) -> Nil {
  let race = fn(first, second: #(String, String)) {
    let done = process.new_subject()
    let starts = fn(name, listener) {
      process.spawn(fn() {
        let ended = sent(w, name, listener)
        process.send(done, #(listener, ended |> result.replace(Nil)))
      })
    }
    use _ <- list.each(list.repeat(Nil, 20))
    installed.execute(w.pool, "DELETE FROM shop.folio_links")
    starts(first, "loyalty")
    starts(second.0, second.1)
    let assert Ok(one) = process.receive(done, 10_000)
    let assert Ok(other) = process.receive(done, 10_000)
    let assert [#(won, Ok(Nil)), #(_, Error(error.Invalid(_)))] = case one.1 {
      Ok(Nil) -> [one, other]
      Error(_) -> [other, one]
    }
    let assert Ok([Announced(subscribers: [only], ..)]) =
      event.overview(w.store)
    let assert True = only.listener == won <> ".hear"
    Nil
  }
  // Old code and new code for one name, and two names for one listener.
  race("loyalty", #("loyalty", "shipping"))
  race("loyalty", #("points", "loyalty"))
  io.println(
    "postgres: of two processes that started at once with one name for two listeners, or two names for one, one subscribed and the other was refused, 40 times",
  )
}

/// A second name for one listener, when it is meant. A sender that is restored
/// from before it takes it up again, if the code still says that it is meant.
fn twice(admin: Pool, w: World) -> Nil {
  let assert Ok(#(_, there, other)) = list.key_find(w.listeners, "loyalty")
  let again = fn(w, name, beside) {
    runtime.link(
      process_with(w, ["loyalty"]),
      event.subscribe_again(
        w.selling.placed,
        name,
        beside:,
        to: there.hear,
        command: fn(o) { o },
      ),
      to: other,
    )
  }
  let assert Error(error.Invalid(_)) = again(w, "points", ["others"])
  let _ = process_with(w, ["loyalty"])
  let backup = cloned(admin, "twice_shop", "twice_backup")
  let assert Ok(s) = again(w, "points", ["loyalty"])
  // The next start finds it, however it is written.
  let assert Ok(_) = again(w, "points", [])
  let assert Error(error.Invalid(_)) = again(w, "third", ["loyalty"])
  place(w, "a", 1)
  let assert [] = work(s)
  let assert [#("a", 2)] = heard(w, "loyalty")
  let assert Error(error.Mismatch("order_placed/loyalty")) =
    again(w, "loyalty", ["points"])
  // The backup takes its place, and order `a` is placed again.
  let store = installed.open(w.selling.definition, backup)
  let w = World(..w, pool: backup, store:)
  let assert Error(error.Invalid(_)) = again(w, "points", [])
  let assert Ok(s) = again(w, "points", ["loyalty"])
  place(w, "a", 1)
  let assert [] = work(s)
  let assert [#("a", 2)] = heard(w, "loyalty")
  io.println(
    "postgres: a second name that is meant gave the listener each event twice, also after a restore to before it, and a third one was refused",
  )
}

/// One key is one event.
fn keys(w: World) -> Nil {
  let _ = process_with(w, ["billing"])
  place(w, "a", 1)
  // As a mistaken rule would: the same order again, with another total.
  installed.execute(w.pool, "DELETE FROM shop.orders")
  let assert Error(error.ReusedId) =
    runtime.submit(w.store, "again", w.selling.place, Order("a", 2))
  // The same event may come again, and is one.
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(w.store, "same", w.selling.place, Order("a", 1))
  let assert [#("order_placed", 1)] = waits(w)
  let s = process_with(w, ["billing"])
  let assert [] = work(s)
  installed.execute(w.pool, "DELETE FROM shop.orders")
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(w.store, "third", w.selling.place, Order("a", 3))
  let assert [error.ReusedId] = work(s)
  let assert [#("a", 1)] = heard(w, "billing")
  io.println(
    "postgres: a second event under a used key failed its turn while the first waited, and afterwards its copying",
  )
}

/// What no process serves tells since when it waits. A listener that is away or
/// slow does not look like that, and holds back no other.
fn unserved(w: World) -> Nil {
  let _ = process_with(w, ["billing", "loyalty"])
  let s = process_with(w, ["billing"])
  let assert None = seen(s, "loyalty").queued.untaken
  use <- supervised(s)
  place(w, "a", 1)
  until("the copy for loyalty", fn() { seen(s, "loyalty").queued.pending == 1 })
  let assert Ok(copied) = runtime.now(s)
  process.sleep(1000)
  place(w, "b", 1)
  until("the second copy", fn() { seen(s, "loyalty").queued.pending == 2 })
  let assert Ok(now) = runtime.now(s)
  let assert Some(since) = seen(s, "loyalty").queued.untaken
  let assert True =
    moment.unix(since) <= moment.unix(copied)
    && moment.unix(now) - moment.unix(since) >= 1000
  // Linked, and its database does not let it in.
  installed.execute(
    pool_of(w, "loyalty"),
    "ALTER VIEW loyalty.folio_engine_1 RENAME TO folio_engine_2",
  )
  let linked = process_with_any(w, ["billing", "loyalty"])
  use <- supervised(linked)
  until("an attempt", fn() {
    let queued = seen(linked, "loyalty").queued
    queued.reason != "" && queued.untaken != Some(since)
  })
  place(w, "c", 1)
  until("billing", fn() { list.length(heard(w, "billing")) == 3 })
  let assert Subscriber(..) = seen(linked, "loyalty").queued.queue
  let assert 0 = seen(linked, "loyalty").queued.paused
  installed.execute(
    pool_of(w, "loyalty"),
    "ALTER VIEW loyalty.folio_engine_2 RENAME TO folio_engine_1",
  )
  until("loyalty", fn() { list.length(heard(w, "loyalty")) == 3 })
  until("an empty queue", fn() { waits(w) == [] })
  io.println(
    "postgres: copies that no process took told since when, those of a listener that was away told why and waited, and the other listener had its own at once",
  )
}

/// The most that anything healthy may be late, in ms: see `apart_check`.
const bound = 4500

/// One listener's database takes no connection, and each turn of another takes
/// a second. Copies wait for both already. The third listener and the shop
/// itself are in time.
fn slow(admin: Pool, w: World) -> Nil {
  let s = process_with(w, ["billing", "loyalty", "shipping"])
  let before = numbered("before", 100)
  list.each(before, place(w, _, 1))
  let copying = process_with(w, [])
  let assert [] = work(copying)
  installed.execute(
    pool_of(w, "billing"),
    "TRUNCATE billing.heard, billing.folio_journal, billing.folio_instances",
  )
  list.each(
    [
      "CREATE FUNCTION public.slow() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_sleep(1); RETURN NEW; END $$",
      "CREATE TRIGGER slow BEFORE INSERT ON loyalty.folio_journal FOR EACH ROW EXECUTE FUNCTION public.slow()",
    ],
    installed.execute(pool_of(w, "loyalty"), _),
  )
  refused(admin, "slow_shipping")
  let orders = numbered("order", 60)
  let took = process.new_subject()
  use <- supervised(s)
  list.each(orders, fn(id) {
    process.spawn(fn() {
      let from = micros()
      place(w, id, 1)
      process.send(took, { micros() - from } / 1000)
    })
    process.sleep(50)
  })
  let callers =
    list.fold(orders, 0, fn(most, _) {
      let assert Ok(ms) = process.receive(took, 20_000)
      int.max(most, ms)
    })
  let times = fn(pool, schema, workflow) {
    rows(
      pool,
      "SELECT split_part(owner, ':', 2), moment FROM "
        <> schema
        <> ".folio_journal WHERE starts_with(owner, '"
        <> workflow
        <> ":order')",
    )
  }
  until("every order at billing", fn() {
    list.length(times(pool_of(w, "billing"), "billing", "hear")) == 60
  })
  let placed = times(w.pool, "shop", "place") |> dict.from_list
  let late =
    list.fold(times(pool_of(w, "billing"), "billing", "hear"), 0, fn(most, one) {
      let assert Ok(from) = dict.get(placed, one.0)
      int.max(most, one.1 - from)
    })
  io.println(
    "postgres: beside a listener that was shut and one with a second for each turn, each with 100 copies waiting, 60 orders took at most "
    <> int.to_string(callers)
    <> " ms and reached the third listener within "
    <> int.to_string(late)
    <> " ms",
  )
  let assert True = callers <= bound && late <= bound
  let assert True = seen(s, "loyalty").queued.pending > 0
  let assert 160 = seen(s, "shipping").queued.pending
  let assert 0 = seen(s, "shipping").queued.paused
  // Both get the rest once they can.
  // On a connection of its own: the slow turns may hold all of the pool's.
  installed.execute(
    installed.connect("slow_loyalty", pog.pool_size(_, 1)),
    "DROP TRIGGER slow ON loyalty.folio_journal",
  )
  allowed(admin, "slow_shipping")
  until("an empty queue", fn() { waits(w) == [] })
  // The first pool may still be coming back.
  let pool = installed.connect("slow_shipping", pog.pool_size(_, 2))
  let assert 160 =
    installed.number(
      pool,
      "SELECT count(*) FROM shipping.heard WHERE times = 1",
    )
  let assert 160 = list.length(heard(w, "loyalty"))
  Nil
}

@external(erlang, "folio_test_ffi", "micros")
fn micros() -> Int

fn numbered(prefix: String, n: Int) -> List(String) {
  list.repeat(prefix, n) |> list.index_map(shop.numbered)
}

/// A listener whose database is of another release when the sender starts. The
/// subscription is written, and nothing is lost for it.
fn away(w: World) -> Nil {
  let shut = fn(from, to) {
    installed.execute(
      pool_of(w, "loyalty"),
      "ALTER VIEW loyalty.folio_revision_"
        <> from
        <> " RENAME TO folio_revision_"
        <> to,
    )
  }
  shut("1", "2")
  let assert Error(error.SchemaChanged) = {
    let assert Ok(#(pool, there, _)) = list.key_find(w.listeners, "loyalty")
    runtime.open(there.definition, pool)
  }
  let s = process_with_any(w, ["billing", "loyalty"])
  let assert True = seen(s, "loyalty").linked
  use <- supervised(s)
  place(w, "a", 1)
  until("billing", fn() { heard(w, "billing") == [#("a", 1)] })
  until("the reason", fn() { seen(s, "loyalty").queued.reason != "" })
  let assert [] = heard(w, "loyalty")
  shut("2", "1")
  until("loyalty", fn() { heard(w, "loyalty") == [#("a", 1)] })
  until("an empty queue", fn() { waits(w) == [] })
  io.println(
    "postgres: a listener that could not be opened at the start was subscribed, and heard the event once it could",
  )
}

/// The same process, with every listener's store opened by its first call.
fn process_with_any(w: World, names: List(String)) -> Store {
  let listeners = {
    use #(name, #(pool, there, _)) <- list.map(w.listeners)
    #(name, #(pool, there, runtime.unopened(there.definition, pool)))
  }
  process_with(World(..w, listeners:), names)
}

/// The customer whose orders begin with `zoe`. The function names the event
/// only, whoever subscribes later.
fn about(workflow: String, command: String, _) -> Result(Bool, Nil) {
  case workflow {
    "place" | "order_placed" ->
      codec.decode(shop.order(), command)
      |> result.map(fn(order) { string.starts_with(order.id, "zoe") })
    _ -> Error(Nil)
  }
}

/// In how many rows of the sender's Folio tables the customer still is.
fn traces(w: World) -> Int {
  let text = "rtrim(translate(encode('zoe', 'base64'), '+/', '-_'), '=')"
  installed.number(
    w.pool,
    "SELECT (SELECT count(*) FROM shop.folio_journal WHERE command LIKE "
      <> text
      <> " || '%' OR owner LIKE '%zoe%' OR trace::text LIKE '%zoe%')
        + (SELECT count(*) FROM shop.folio_pending WHERE command LIKE "
      <> text
      <> " || '%')
        + (SELECT count(*) FROM shop.folio_instances WHERE owner LIKE '%zoe%')",
  )
}

/// Call `erase` as OPERATIONS.md says, with a worker beside it, until nothing
/// is left.
fn erased(s: Store) -> Nil {
  use <- supervised(s)
  until("the erasure", fn() {
    runtime.erase(s, about) == Ok(Erasure(0, [], []))
  })
}

fn person(w: World) -> Nil {
  let s = process_with(w, ["billing", "loyalty"])
  place(w, "zoe-1", 1)
  place(w, "bob-1", 1)
  // Before the copying: the event waits.
  let assert Ok(Erasure(1, [_], [])) = runtime.erase(s, about)
  let assert Ok(tickets) = runtime.ready(s, 10)
  list.each(tickets, fn(ticket) {
    let assert Ok(_) = runtime.deliver(s, ticket)
  })
  // After it: the event's receipt goes, and both copies wait.
  let assert Ok(Erasure(1, [_, _], [])) = runtime.erase(s, about)
  let assert [] = work(s)
  let assert Ok(Erasure(2, [], [])) = runtime.erase(s, about)
  let assert Ok(Erasure(0, [], [])) = runtime.erase(s, about)
  let assert 0 = traces(w)
  // The application's row went too late. The import knows what was erased, for
  // one who had it and for one who never did.
  let new = process_with(w, ["billing", "loyalty", "shipping"])
  let import_past = event.import_past(new, w.selling.placed, _, shop.past(10))
  let assert Ok(Imported(0, 2)) = import_past("loyalty")
  let assert Ok(Imported(1, 1)) = import_past("shipping")
  let assert [] = work(new)
  let assert [#("bob-1", 1), #("zoe-1", 1)] = heard(w, "loyalty")
  let assert [#("bob-1", 1)] = heard(w, "shipping")
  let assert 0 = traces(w)
  // Once the ID is forgotten too, only the application's own table decides.
  process.sleep(5)
  let assert Ok(4) = runtime.forget(new, duration.milliseconds(1), 10)
  let assert Ok(Imported(1, 1)) = import_past("shipping")
  let assert True = traces(w) > 0
  io.println(
    "postgres: an erasure found a person before and after the copying by the event's name alone, and an import did not bring them back until their ID was forgotten",
  )
}

/// An import has read the person's order and not queued it yet, and the
/// application erases them.
fn imported(w: World) -> Nil {
  let old = process_with(w, ["billing"])
  place(w, "zoe-1", 1)
  place(w, "bob-1", 1)
  let assert [] = work(old)
  let s = process_with(w, ["billing", "loyalty"])
  let read = process.new_subject()
  let importing = process.new_subject()
  process.spawn(fn() {
    let page = fn(db, after) {
      let found = shop.past(10)(db, after)
      case after {
        None -> {
          let go = process.new_subject()
          process.send(read, go)
          let assert Ok(Nil) = process.receive(go, 20_000)
          Nil
        }
        Some(_) -> Nil
      }
      found
    }
    process.send(
      importing,
      event.import_past(s, w.selling.placed, "loyalty", page),
    )
  })
  let assert Ok(go) = process.receive(read, 5000)
  installed.execute(w.pool, "DELETE FROM shop.orders WHERE id LIKE 'zoe%'")
  let eraser = process.spawn(fn() { erased(s) })
  // It waits for the page. Without that it would end before it.
  until("the erasure's end, or its wait", fn() {
    !process.is_alive(eraser)
    || installed.number(
      w.pool,
      "SELECT count(*) FROM pg_locks WHERE NOT granted AND relation = 'shop.folio_links'::regclass",
    )
    == 1
  })
  process.send(go, Nil)
  let assert Ok(Ok(Imported(2, 0))) = process.receive(importing, 10_000)
  until("the erasure", fn() { !process.is_alive(eraser) })
  let assert 0 = traces(w)
  let assert Ok(Imported(0, 1)) =
    event.import_past(s, w.selling.placed, "loyalty", shop.past(10))
  let assert [] = work(s)
  let assert 0 = traces(w)
  io.println(
    "postgres: an erasure waited for the import that had read the person, erased what it queued, and a later import did not find them",
  )
}

/// The same beside an open copying.
fn copying(w: World) -> Nil {
  let s = process_with(w, ["billing", "loyalty"])
  place(w, "zoe-1", 1)
  installed.execute(w.pool, "DELETE FROM shop.orders")
  gated(w.pool, "shop.folio_pending", "order_placed/loyalty")
  let erasing = {
    use <- held(w.pool, fn() {
      let assert Ok([ticket]) = runtime.ready(s, 10)
      runtime.deliver(s, ticket)
    })
    // The event waits as long as its copying is open.
    let assert Ok(Erasure(1, [_], [])) = runtime.erase(s, about)
  }
  let assert Ok(_) = erasing
  let assert Ok(Erasure(1, [_, _], [])) = runtime.erase(s, about)
  erased(s)
  let assert 0 = traces(w)
  io.println(
    "postgres: an erasure beside an open copying said that the event waits, and then that its copies do",
  )
}

/// A listener that was restored to an older backup gets its copies again, by
/// their receipts here.
fn lost(w: World) -> Nil {
  let s = process_with(w, ["billing", "loyalty"])
  list.each(["a", "b", "c"], place(w, _, 1))
  let assert [] = work(s)
  let pool = pool_of(w, "loyalty")
  // The backup is from before `b`: its rows and receipts are gone.
  list.each(
    ["heard WHERE id >= 'b'", "folio_instances", "folio_journal"],
    fn(part) {
      let and = case part {
        "heard" <> _ -> ""
        "folio_instances" -> " WHERE owner >= 'hear:b'"
        _ -> " WHERE owner >= 'hear:b'"
      }
      installed.execute(pool, "DELETE FROM loyalty." <> part <> and)
    },
  )
  let assert [#("a", 1)] = heard(w, "loyalty")
  let receipts =
    rows(
      w.pool,
      "SELECT id, 0 FROM shop.folio_journal WHERE machine = 'order_placed/loyalty'",
    )
  let assert 3 = list.length(receipts)
  list.each(receipts, fn(row) {
    let assert Ok(Nil) = runtime.send_again(s, row.0)
  })
  let assert [#("a", 1), #("b", 1), #("c", 1)] = heard(w, "loyalty")
  let assert [#("a", 1), #("b", 1), #("c", 1)] = heard(w, "billing")
  // An import cannot do this: here they count as delivered.
  let assert Ok(Imported(0, 3)) =
    event.import_past(s, w.selling.placed, "loyalty", shop.past(10))
  io.println(
    "postgres: a listener restored to an older backup got back what it had lost, by the receipts of its copies, and nothing twice",
  )
}

/// The sender's database is replaced under a process that runs, by a backup from
/// before a subscription. The process copies nothing until somebody links again.
fn replaced(w: World) -> Nil {
  let s = process_with(w, ["billing", "loyalty"])
  let assert Ok(Nil) = event.unsubscribe(s, w.selling.placed, "billing")
  place(w, "a", 1)
  let assert [] = work(s)
  installed.execute(
    w.pool,
    "DELETE FROM shop.folio_links WHERE name = 'loyalty'",
  )
  place(w, "b", 1)
  supervised(s, fn() {
    let own = fn() {
      let assert Ok([own, event, ..]) = runtime.queues(s)
      let assert Queued(Event("order_placed"), ..) = event
      #(own.pending, event.pending, event.paused, event.reason)
    }
    let reason = "unlinked order_placed/loyalty"
    until("the reason", fn() { own() == #(0, 1, 0, reason) })
    // It is not counted, and the rest of the context goes on.
    process.sleep(1500)
    let assert True = own() == #(0, 1, 0, reason)
    let assert [#("a", 1)] = heard(w, "loyalty")
    // One process that starts is enough.
    let _ = process_with(w, ["loyalty"])
    until("the copy", fn() { heard(w, "loyalty") == [#("a", 1), #("b", 1)] })
  })
  let assert [] = heard(w, "billing")
  io.println(
    "postgres: a process whose subscriber was gone from a replaced database copied nothing and said why, until another process had linked it; a subscriber that had ended kept nobody back",
  )
}

/// A copy of the sender's database sends nothing of the original's, neither an
/// event that waits to be copied nor a copy.
fn clone(admin: Pool, w: World) -> Nil {
  let s = process_with(w, ["billing"])
  place(w, "a", 1)
  let assert Ok([ticket]) = runtime.ready(s, 10)
  let assert Ok(_) = runtime.deliver(s, ticket)
  place(w, "b", 1)
  let pool = cloned(admin, "clone_shop", "cloned")
  let staged = installed.open(w.selling.definition, pool)
  let assert Ok(Nil) = runtime.detach(staged, copy: "staging")
  let assert Ok(held) = runtime.quarantined(staged, 10)
  let assert ["order_placed", "order_placed/billing"] =
    list.map(held, fn(q) { q.workflow }) |> list.sort(string.compare)
  let assert True = list.all(held, fn(q) { q.reason == "copied" })
  // What the copy announces itself has other IDs, so nobody takes it for the
  // original's.
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(staged, "c", w.selling.place, Order("c", 1))
  place(w, "c", 1)
  let own = fn(pool) {
    rows(
      pool,
      "SELECT id, 0 FROM shop.folio_pending WHERE machine = 'order_placed' AND NOT paused ORDER BY due DESC LIMIT 1",
    )
  }
  let assert True = own(pool) != own(w.pool)
  let assert Ok(runtime.Comparison([], _)) =
    runtime.compare(w.selling.definition, pool, turns: 100)
  io.println(
    "postgres: a detached copy held back an event that waited and a copy that waited",
  )
}

/// The sender is restored to a backup from before the subscription. The next
/// start subscribes again, and what the listeners have already they know by its
/// ID, because the key gives it.
fn older(admin: Pool, w: World) -> Nil {
  let old = process_with(w, ["billing"])
  place(w, "a", 1)
  let assert [] = work(old)
  let backup = cloned(admin, "older_shop", "older_backup")
  let new = process_with(w, ["billing", "loyalty"])
  let import_past = fn(store) {
    event.import_past(store, w.selling.placed, "loyalty", shop.past(10))
  }
  let assert Ok(Imported(1, 0)) = import_past(new)
  place(w, "b", 1)
  let assert [] = work(new)
  let assert [#("a", 1), #("b", 1)] = heard(w, "loyalty")
  // The backup takes its place. Order `b` is lost there, and placed again, and
  // another customer gets the number that `c` had.
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(new, "c", w.selling.place, Order("c", 7))
  let assert [] = work(new)
  let store = installed.open(w.selling.definition, backup)
  let w = World(..w, pool: backup, store:)
  let assert Ok([Announced(subscribers: [_], ..)]) = event.overview(store)
  let new = process_with(w, ["billing", "loyalty"])
  let assert Ok(Imported(1, 0)) = import_past(new)
  place(w, "b", 1)
  place(w, "c", 8)
  let failed = work(new)
  let assert [error.Unacknowledged(error.Rejected("reused id")), ..] = failed
  let assert True = list.all(failed, fn(f) { Ok(f) == list.first(failed) })
  let assert [#("a", 1), #("b", 1), #("c", 1)] = heard(w, "loyalty")
  let assert [#("a", 1), #("b", 1), #("c", 1)] = heard(w, "billing")
  io.println(
    "postgres: a sender restored to before a subscription took it up at the next start and repeated nothing; an order that got the key of a lost one was rejected, not taken for it",
  )
}

/// What an operator asks: each look and check is right with events waiting,
/// copied, delivered and unheard, also for a subscriber without a link here.
fn checked(w: World) -> Nil {
  place(w, "alone", 1)
  let assert [] = work(w.store)
  let _ = process_with(w, ["billing", "loyalty"])
  let s = process_with(w, ["billing"])
  place(w, "a", 5)
  let assert [] = work(s)
  place(w, "b", 5)
  let of = fn(queue) {
    rows(
      w.pool,
      "SELECT id, 0 FROM shop.folio_journal WHERE machine = '"
        <> queue
        <> "' ORDER BY moment",
    )
    |> list.map(fn(row) { row.0 })
  }
  let assert [unheard, copying] = of("order_placed")
  let assert [delivered] = of("order_placed/billing")
  let audited = fn(id) {
    let assert Ok(Some(audit)) = runtime.audit_delivery(s, id)
    audit.recorded
  }
  let assert runtime.Recorded("order_placed", Accepted("unheard")) =
    audited(unheard)
  let assert runtime.Recorded(
    "order_placed",
    Accepted("heard by billing, loyalty"),
  ) = audited(copying)
  let assert runtime.Recorded("order_placed/billing", Accepted(_)) =
    audited(delivered)
  list.each([unheard, copying, delivered], fn(id) {
    let assert Ok(runtime.Reproduced) = runtime.replay_delivery(s, id)
  })
  // An event and a copy for a subscriber without a link here wait.
  let assert [#("order_placed", 1), #("order_placed/loyalty", 1)] = waits(w)
  let assert Ok(runtime.Comparison([], decided)) =
    runtime.compare(w.selling.definition, w.pool, turns: 100)
  // Two copyings and a delivery. The shop's port keeps no evidence.
  let assert 3 = decided
  // A release without the event cannot read either.
  let without = shop.silent(shop.orders_postgres())
  let assert Ok(runtime.Comparison(differences, _)) =
    runtime.compare(without, w.pool, turns: 100)
  let assert ["order_placed", "order_placed/loyalty"] =
    list.filter_map(differences, fn(difference) {
      case difference {
        runtime.Unread(workflow:, ..) -> Ok(workflow)
        _ -> Error(Nil)
      }
    })
    |> list.sort(string.compare)
  // The next revision takes over what waits.
  installed.release(w.pool, "shop", 2, [])
  let next = shop.at(shop.orders_postgres(), revision: 2)
  let w =
    World(..w, selling: next, store: installed.open(next.definition, w.pool))
  let s = process_with(w, ["billing", "loyalty"])
  let assert [] = work(s)
  let assert [#("a", 1), #("b", 1)] = heard(w, "loyalty")
  let assert [#("a", 1), #("b", 1)] = heard(w, "billing")
  io.println(
    "postgres: audit, replay and a comparison read events and copies, a release without the event was told apart, and the next revision delivered what waited",
  )
}

/// The rights of the application's role and of the operator's.
fn granted(admin: Pool, w: World) -> Nil {
  let run = installed.execute(w.pool, _)
  list.each(
    ["CREATE ROLE seller LOGIN", "CREATE ROLE operator LOGIN IN ROLE seller"],
    installed.execute(admin, _),
  )
  list.each(
    [
      "GRANT USAGE ON SCHEMA shop TO seller",
      "GRANT SELECT ON shop.folio_engine_1, shop.folio_revision_1, shop.folio_erased TO seller",
      "GRANT SELECT, INSERT ON shop.folio_journal, shop.folio_deployment, shop.orders TO seller",
      "GRANT SELECT, INSERT, UPDATE ON shop.folio_instances, shop.folio_formats, shop.folio_obligations TO seller",
      "GRANT SELECT, INSERT, UPDATE, DELETE ON shop.folio_pending TO seller",
    ],
    run,
  )
  let placed = w.selling.placed
  let assert Ok(#(_, there, other)) = list.key_find(w.listeners, "billing")
  let opened = fn(role) {
    installed.connect("granted_shop", fn(config) {
      config |> pog.user(role) |> pog.pool_size(2)
    })
    |> installed.open(w.selling.definition, _)
  }
  let seller = opened("seller")
  let link = fn(store) {
    runtime.link(store, shop.heard_by(w.selling, "billing", there), to: other)
  }
  let denied = error.Storage("42501")
  // A turn that announces needs no right on the subscriptions.
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(seller, "a", w.selling.place, Order("a", 1))
  let assert Ok([ticket]) = runtime.ready(seller, 10)
  let assert True =
    runtime.deliver(seller, ticket) |> result.replace(Nil) == Error(denied)
  let assert True = link(seller) |> result.replace(Nil) == Error(denied)
  run("GRANT SELECT ON shop.folio_links TO seller")
  let assert True = link(seller) |> result.replace(Nil) == Error(denied)
  run("GRANT INSERT ON shop.folio_links TO seller")
  let assert Ok(s) = link(seller)
  let assert [] = work(s)
  let assert [#("a", 1)] = heard(w, "billing")
  let assert Ok(Imported(0, 1)) =
    event.import_past(s, placed, "billing", shop.past(10))
  let assert Ok([_]) = event.overview(s)
  // Nothing that changes a subscription is the application's.
  let changes = fn(s) {
    [
      event.unsubscribe(s, placed, "billing"),
      event.resubscribe(s, placed, "billing"),
      event.retarget(s, shop.heard_by(w.selling, "billing", there), to: other),
    ]
  }
  let assert True = event.unsubscribe(s, placed, "billing") == Error(denied)
  let link = shop.heard_by(w.selling, "billing", there)
  let assert True = event.retarget(s, link, to: other) == Error(denied)
  run("GRANT UPDATE ON shop.folio_links TO operator")
  let operator = opened("operator")
  let assert Ok(Nil) = event.unsubscribe(operator, placed, "billing")
  let assert Error(error.Storage("42501")) = event.discard(s, placed, "billing")
  let assert Ok(0) = event.discard(operator, placed, "billing")
  let assert Ok(Nil) = event.resubscribe(operator, placed, "billing")
  let assert [Ok(Nil), Ok(Nil), Ok(Nil)] = changes(operator)
  // An erasure waits for imports by a lock that needs `UPDATE` too.
  run(
    "GRANT DELETE ON shop.folio_journal, shop.folio_instances, shop.folio_obligations TO seller",
  )
  run("GRANT INSERT ON shop.folio_erased TO seller")
  let assert True =
    runtime.erase(s, about) |> result.replace(Nil) == Error(denied)
  let assert Ok(Erasure(0, [], [])) = runtime.erase(operator, about)
  io.println(
    "postgres: the application's role subscribed, copied and imported with two rights on the subscriptions, and could not end, move, discard or erase, which the operator's did",
  )
}

/// The same event on memory and on PostgreSQL.
fn compared(_: Pool, w: World) -> Nil {
  let _ = process_with(w, ["billing", "loyalty"])
  let steps = fn(place) {
    [
      call("one", place, Order("1", 5)),
      conformance.deliver(duration.milliseconds(1000)),
      call("two", place, Order("1", 5)),
      call("three", place, Order("2", 7)),
      conformance.deliver(duration.milliseconds(1000)),
    ]
  }
  let in_memory = shop.shop(shop.orders_memory())
  let run = fn(store) {
    conformance.run(
      postgres: conformance.side(
        store,
        fn(_) {
          rows(w.pool, "SELECT id, total FROM shop.orders") |> dict.from_list
        },
        steps(w.selling.place),
      ),
      memory: conformance.side(
        runtime.memory(in_memory.definition, dict.new()),
        runtime.data,
        steps(in_memory.place),
      ),
    )
  }
  let assert Ok([
    "accepted Nil",
    "heard by billing, loyalty",
    "refused \"placed before\"",
    "accepted Nil",
    "heard by billing, loyalty",
  ]) = run(w.store)
  let assert [#("order_placed/billing", 2), #("order_placed/loyalty", 2)] =
    waits(w)
  io.println(
    "postgres: memory and PostgreSQL queued the same events and the same copies, for the subscribers that the database had",
  )
}

/// One key twice, in one turn or in two, before the first was copied and after:
/// both stores give the same answers, and the same text leaves nothing behind.
fn paired(admin: Pool, _: World) -> Nil {
  installed.create(admin, "paired_feed")
  let pool = installed.connect("paired_feed", pog.pool_size(_, 2))
  installed.new(pool, "feed", 1, [feed.table])
  let ours = feed.feed(feed.on_postgres())
  let theirs = feed.feed(feed.in_memory())
  let store = runtime.checked(installed.open(ours.definition, pool))
  let count = installed.number(pool, _)
  let empty = fn() {
    installed.execute(
      pool,
      "TRUNCATE feed.posts, feed.folio_pending, feed.folio_journal, feed.folio_instances CASCADE",
    )
  }
  let compare = fn(steps) {
    empty()
    let steps = fn(post) {
      use #(id, items) <- list.map(steps)
      case items {
        [] -> conformance.deliver(duration.milliseconds(1000))
        _ -> call(id, post, Post(id, items, 0))
      }
    }
    let ended =
      conformance.run(
        postgres: conformance.side(
          store,
          fn(_) {
            rows(pool, "SELECT id, times FROM feed.posts") |> dict.from_list
          },
          steps(ours.post),
        ),
        memory: conformance.side(
          runtime.memory(theirs.definition, dict.new()),
          runtime.data,
          steps(theirs.post),
        ),
      )
    #(ended, count("SELECT count(*) FROM feed.folio_pending"))
  }
  let item = #("k", "text")
  let other = #("k", "another")
  let copying = #("", [])
  let posted = "accepted 1"
  let unheard = "unheard"
  let reused = "failed ReusedId"
  let assert #(Ok([a, b]), 0) = compare([#("a", [item, item]), copying])
  let assert True = [a, b] == [posted, unheard]
  let assert #(Ok([a]), 0) = compare([#("a", [item, other])])
  let assert True = a == reused
  let waiting = fn(second) {
    compare([#("a", [item]), #("b", [second]), copying])
  }
  let assert #(Ok([a, b, c]), 0) = waiting(item)
  let assert True = [a, b, c] == [posted, posted, unheard]
  let assert #(Ok([a, b, c]), 0) = waiting(other)
  let assert True = [a, b, c] == [posted, reused, unheard]
  let copied = fn(second) {
    compare([#("a", [item]), copying, #("b", [second]), copying])
  }
  let assert #(Ok([a, b, c, d]), 0) = copied(item)
  let assert True = [a, b, c, d] == [posted, unheard, posted, unheard]
  // The second one can never be copied, so it waits for a person.
  let assert #(Ok([a, b, c, d]), 1) = copied(other)
  let assert True = [a, b, c, d] == [posted, unheard, posted, reused]
  empty()
  let assert [#("k", "another")] = feed.used_again(store, ours)
  io.println(
    "postgres: one key twice, in a turn or in two, came to the same as in memory, and what was the same event left nothing in the queue",
  )
}

fn until(what: String, holds: fn() -> Bool) -> Nil {
  until_loop(what, holds, 500)
}

fn until_loop(what: String, holds: fn() -> Bool, left: Int) -> Nil {
  use <- bool.guard(holds(), Nil)
  let assert True = left > 0 as { "waited for " <> what }
  process.sleep(20)
  until_loop(what, holds, left - 1)
}
