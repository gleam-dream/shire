//// What a context announces without knowing who listens.
////
//// The context declares an event with a key, and announces it once. Each
//// listener subscribes under a name, where the application connects its
//// contexts, and gets a copy of its own, with its own queue, retries,
//// quarantine and receipt:
////
////     // in the context
////     let #(shop, placed) =
////       event.declare(shop, "order_placed", command: order(), key: fn(o) { o.id })
////     react: fn(step, _) { [event.announce(placed, step.change)] }
////
////     // where the contexts are connected
////     runtime.link(shop, event.subscribe(placed, "billing", to: bill, command: Bill), to: billing)
////
//// **From when on.** The first `runtime.link` that names a subscriber writes
//// the subscription into the sender's database. Every event whose copying begins
//// after that commit reaches it, whichever process copies, also one of an older
//// release. So every event that is announced after it does, and one that was
//// announced before and still waits to be copied. For what was copied before, or
//// was being copied just then, there is `import_past`.
////
//// **Not promised.** Copies come in any order. A listener outside Folio may be
//// called twice. Nothing is kept for one who subscribes later.
////
//// For a request to one context, declare a `workflow.outlet`.

import folio/codec.{type Codec}
import folio/context.{type Builder}
import folio/error.{type Fault}
import folio/internal/engine
import folio/internal/moment
import folio/internal/postgres as pg
import folio/internal/queries/sql as queries
import folio/internal/sql
import folio/internal/subscription.{type Subscription, Subscription}
import folio/link.{type Link}
import folio/port.{type Postgres}
import folio/runtime.{type Queued, type Store, Queued}
import folio/workflow.{type Address, type Effect}
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/timestamp.{type Timestamp}

pub type Event(c) =
  engine.Event(c)

/// Declare an event of this context, and register it. `key` says which
/// occurrence it is, for ever: the order's ID for "order placed", the address's
/// ID and version for "address changed". An event has its message ID from the
/// key, so one that is announced and imported is one.
///
/// Two events with one key are a mistake. While the first waits to be copied,
/// the second fails its turn with `ReusedId`. After that its copying is
/// quarantined as `invalid`. The same event again is no second one.
pub fn declare(
  builder: Builder(r, mode),
  name: String,
  command command: Codec(c),
  key key: fn(c) -> String,
) -> #(Builder(r, mode), Event(c)) {
  engine.event(builder, name, command, key)
}

/// Tell every subscriber, once the turn commits. The turn costs the same
/// whatever their number, because a worker makes the copies. If there is none,
/// the event ends with a receipt that says `unheard`, and with
/// `telemetry.Unheard`.
pub fn announce(event: Event(c), command: c) -> Effect(by) {
  engine.announce(event, command)
}

/// A subscription, for `runtime.link` and `simulation.new`. A refusal by the
/// listener is recorded there and ends the delivery, whose receipt here says
/// that it was refused, and not why.
///
/// The name is the subscription's for ever, so it needs no change when the
/// address gets another one. A new name for a listener that hears the event
/// already is refused with `Invalid`, because it would hear each event twice.
/// `rename` goes on under it, and `subscribe_again` says that twice is meant.
pub fn subscribe(
  event: Event(c),
  subscriber: String,
  to address: Address(d, a, r),
  command command: fn(c) -> d,
) -> Link {
  engine.listening(event, subscriber, [], address, command)
}

/// A second subscription of a listener that hears the event as `beside`
/// already: for two commands that one event means to it. Each has its own copies
/// under its own IDs, so the listener takes both.
pub fn subscribe_again(
  event: Event(c),
  subscriber: String,
  beside others: List(String),
  to address: Address(d, a, r),
  command command: fn(c) -> d,
) -> Link {
  engine.listening(event, subscriber, others, address, command)
}

/// An event of a definition with its subscribers. If the list is empty, nobody
/// hears it. `queued` is what waits to be copied.
pub type Announced {
  Announced(event: String, queued: Queued, subscribers: List(Subscriber))
}

/// A subscription as the sender's database has it.
pub type Subscriber {
  Subscriber(
    name: String,
    /// Its names before `rename`, the last one first.
    former: List(String),
    /// The listener's address when it began, `billing.bill`.
    listener: String,
    /// By the database's clock, like `ended`.
    since: Timestamp,
    /// It gets no new copies since then.
    ended: Option(Timestamp),
    /// Whether this process has its link. Another one may have it. If none has,
    /// `queued.untaken` says since when a copy waits for one.
    linked: Bool,
    queued: Queued,
  )
}

/// Every event that the definition declares, with who gets it and how far
/// behind each one is, as `runtime.queues` counts it.
pub fn overview(store: Store(Postgres)) -> Result(List(Announced), Fault) {
  let events = engine.events(store)
  use queues <- result.try(runtime.queues(store))
  use all <- result.map({
    use tx <- engine.aside(store)
    pg.subscriptions(tx, events)
  })
  let of = fn(queue) {
    list.find(queues, fn(queued: Queued) { queued.queue == queue })
    |> result.unwrap(Queued(queue, 0, 0, 0, 0, None, "", None))
  }
  use event <- list.map(events)
  let subscribers = {
    use one <- list.map(list.filter(all, fn(one) { one.event == event }))
    let queue = subscription.queue(one)
    let linked = engine.has_link(store, queue)
    let queued = case linked {
      True -> of(runtime.Subscriber(event, one.subscriber))
      False -> of(runtime.Unserved(queue))
    }
    Subscriber(
      name: subscription.name(one),
      former: list.drop(one.names, 1),
      listener: one.listener,
      since: moment.timestamp(one.since),
      ended: option.map(one.ended, moment.timestamp),
      linked:,
      queued:,
    )
  }
  Announced(event:, queued: of(runtime.Event(event)), subscribers:)
}

/// End a subscription. No event is copied for it from then on, and a process
/// that still has its link does not bring it back. What was copied before still
/// waits, and is delivered by such a process: `discard` deletes it.
/// `Obsolete` if there is none of this name, or it has ended.
///
/// This, `resubscribe` and `rename` need the right to `UPDATE`
/// `folio_subscriptions`, which is the operator's and not the application's.
pub fn unsubscribe(
  store: Store(Postgres),
  event: Event(c),
  subscriber: String,
) -> Result(Nil, Fault) {
  use one, now <- change(store, event, subscriber)
  use <- bool.guard(one.ended != None, Error(error.Obsolete))
  Ok(Subscription(..one, ended: Some(now)))
}

/// Begin an ended subscription again, from now on. `import_past` closes the gap.
pub fn resubscribe(
  store: Store(Postgres),
  event: Event(c),
  subscriber: String,
) -> Result(Nil, Fault) {
  use one, now <- change(store, event, subscriber)
  use <- bool.guard(one.ended == None, Error(error.Obsolete))
  Ok(Subscription(..one, since: now, ended: None))
}

fn change(
  store: Store(Postgres),
  event: Event(c),
  subscriber: String,
  to: fn(Subscription, Int) -> Result(Subscription, Fault),
) -> Result(Nil, Fault) {
  use tx, now, all <- engine.subscribed(store, event)
  use one <- result.try(subscription.find(all, subscriber))
  use changed <- result.try(to(one, now))
  pg.resubscribe(tx, changed)
}

/// Go on under another name. Do it before the release that has the new name in
/// its link. Processes with the old name go on serving it meanwhile. The queue
/// and the IDs keep the first name, so nothing is delivered twice, and
/// `runtime.send_again` finds what was delivered under any of them.
pub fn rename(
  store: Store(Postgres),
  event: Event(c),
  from old: String,
  to new: String,
) -> Result(Nil, Fault) {
  use _ <- result.try(engine.subscriber_name(new))
  use tx, _, all <- engine.subscribed(store, event)
  use renamed <- result.try(subscription.rename(all, old, new))
  pg.resubscribe(tx, renamed)
}

/// Delete the copies that wait for a subscriber that was ended, and give how
/// many. A copying that was open when it ended may still queue one: `overview`
/// shows it, and the next call deletes it.
pub fn discard(
  store: Store(Postgres),
  event: Event(c),
  subscriber: String,
) -> Result(Int, Fault) {
  use queue <- result.try({
    use _, _, all <- engine.subscribed(store, event)
    use one <- result.try(subscription.find(all, subscriber))
    use <- bool.guard(one.ended == None, Error(error.Invalid("subscriber")))
    Ok(subscription.queue(one))
  })
  discard_after(store, queue, "", 0)
}

fn discard_after(
  store: Store(Postgres),
  queue: String,
  after: String,
  gone: Int,
) -> Result(Int, Fault) {
  use rows <- result.try({
    use tx <- engine.aside(store)
    sql.rows(tx, queries.discard(_, queue, after))
  })
  case rows {
    [queries.DiscardRow(discarded: n, last: Some(last))] ->
      discard_after(store, queue, last, gone + n)
    _ -> Ok(gone)
  }
}

pub type Imported {
  Imported(
    /// Queued by this call.
    queued: Int,
    /// Copied or imported before, or erased since.
    known: Int,
  )
}

/// Give a subscriber the past, from the application's own tables. `page` reads
/// at most 1000 events that come after the one given, in a fixed order, and
/// returns none at the end:
///
///     event.import_past(shop, placed, "loyalty", page: fn(db, after) {
///       port.rows(db, sql.orders_after(_, id_of(after)))
///     })
///
/// Call it after `runtime.link` has subscribed. It runs beside turns and
/// workers, and may be stopped and called again. An event that came live too is
/// one with the imported one, by its key, even if the text differs by now: the
/// first that was queued counts. `Obsolete` if there is no such subscription, or
/// it has ended.
///
/// `page` must read with the `Db` that it is given, and nothing that was read
/// before. Only then can an erasure of a person rely on it: see
/// `runtime.erase`.
pub fn import_past(
  store: Store(Postgres),
  event: Event(c),
  subscriber: String,
  page page: fn(port.Db(port.Reading), Option(c)) ->
    Result(List(c), port.Failure),
) -> Result(Imported, Fault) {
  import_after(store, event, subscriber, page, None, Imported(0, 0))
}

fn import_after(
  store: Store(Postgres),
  event: Event(c),
  subscriber: String,
  page: fn(port.Db(port.Reading), Option(c)) -> Result(List(c), port.Failure),
  after: Option(c),
  sum: Imported,
) -> Result(Imported, Fault) {
  use #(last, found, new) <- result.try(
    engine.import_page(store, event, subscriber, page(_, after)),
  )
  let sum = Imported(sum.queued + new, sum.known + found - new)
  case last {
    None -> Ok(sum)
    // The page does not look at `after`, and would never end.
    _ if last == after -> Error(error.Invalid("page"))
    _ -> import_after(store, event, subscriber, page, last, sum)
  }
}
