//// One deadline slot under replacement, cancellation and delivery at once,
//// plus late, out-of-order and stale tickets.
////
//// A lease arms or cancels its "expiry" slot. Each armed version targets a
//// separate fire workflow that counts how often that version fired. A
//// ticket fetched before a replacement or cancellation must become
//// Obsolete without effect, every redelivery of a committed ticket must
//// return its receipt, and a cancelled slot must never come back.

import adversity_support as s
import check
import folio
import folio/codec
import folio/data
import folio/error
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/string
import pog

type Lease {
  Lease(
    program: folio.Program,
    lease: folio.Endpoint(#(String, Int), String, Nil),
    fire: folio.Endpoint(#(String, Int), Int, Nil),
    history: data.Table(String, String),
    fired: data.Groups(String, Int, Int),
  )
}

fn app(name: String) -> Lease {
  let ctx = folio.rooted(name, codec.text)
  let space = folio.space(ctx)
  let history = data.table(space, "lease", codec.text, codec.text)
  let fired =
    data.groups(space, "fired", codec.text, codec.integer, codec.integer)
  let command = codec.pair(codec.text, codec.integer)
  let lease =
    folio.at(
      ctx,
      "lease",
      fn(c: #(String, Int)) { c.0 },
      command,
      codec.text,
      codec.unit,
    )
  let fire =
    folio.at(
      ctx,
      "fire",
      fn(c: #(String, Int)) { c.0 },
      command,
      codec.integer,
      codec.unit,
    )
  // Version zero cancels. Any other version replaces the slot.
  let leasing =
    folio.single(
      lease,
      fn(c) { data.get(history, c.0) },
      "",
      folio.rule(
        fn(past, _, c: #(String, Int), _) {
          let tag = case c.1 {
            0 -> "c"
            v -> "a" <> int.to_string(v)
          }
          let next = case past {
            "" -> tag
            _ -> past <> "," <> tag
          }
          folio.Accept(next, #(c, next))
        },
        fn(_, change) { change.1 },
        fn(_, change, now) {
          let #(c, _) = change
          case c.1 {
            0 -> [folio.disarm("expiry")]
            _ -> [folio.arm("expiry", now, fire, c)]
          }
        },
      ),
    )
  let firing =
    folio.machine(
      fire,
      fn(c: #(String, Int)) { data.get(data.within(fired, c.0), c.1) },
      fn(cell) { #(option.unwrap(data.value(cell), 0), Nil) },
      folio.rule(
        fn(n, _, _, _) { folio.Accept(n + 1, n + 1) },
        fn(_, n) { n },
        fn(_, _, _) { [] },
      ),
      fn(cell, n, _) { [data.put(cell, n)] },
    )
  let assert Ok(program) =
    folio.build(ctx, [data.define(history), data.grouped(fired)], [
      leasing,
      firing,
    ])
  Lease(program, lease, fire, history, fired)
}

@external(erlang, "folio_ffi", "child_id")
fn child_id(parent: String, index: Int) -> String

fn work_of(id: String) -> String {
  child_id("input:" <> id, 0)
}

fn ticket(store: folio.Store(m), id: String) -> folio.Ticket {
  let work = work_of(id)
  let assert Ok(tickets) = folio.ready(store, 1_000_000, 1000)
  case list.find(tickets, fn(t) { folio.work_id(t) == work }) {
    Ok(t) -> t
    Error(_) -> panic as { "no pending ticket for " <> id }
  }
}

fn fired(store, app: Lease, key: String) -> List(#(Int, Int)) {
  let assert Ok(rows) =
    folio.inspect(store, data.all(data.within(app.fired, key)))
  rows
}

fn lease(store, app: Lease, id: String, key: String, version: Int, now: Int) {
  let assert Ok(#(_, folio.Accepted(history))) =
    s.settle(
      fn() { folio.submit(store, id, now, app.lease, #(key, version)) },
      40,
    )
  history
}

fn pending(admin: pog.Connection, schema: String, ids: List(String)) -> Int {
  s.scalar(
    admin,
    "SELECT count(*) FROM "
      <> schema
      <> ".folio_pending WHERE id IN ('"
      <> string.join(list.map(ids, work_of), "','")
      <> "')",
  )
}

fn deterministic(pool, admin: pog.Connection) -> Nil {
  let app = app("adv_slots")
  let assert Ok(store) = folio.postgres(app.program, pool)
  let k = "det"
  let _ = lease(store, app, "v1", k, 1, 10)
  let t1 = ticket(store, "v1")
  // Delivered before due: refused without effect.
  let assert Error(error.TooEarly) = folio.deliver(store, t1, 9)
  // Replaced before delivery: the fetched ticket is now stale.
  let _ = lease(store, app, "v2", k, 2, 11)
  let assert Error(error.Obsolete) = folio.deliver(store, t1, 20)
  s.check(pending(admin, "adv_slots", ["v1", "v2"]) == 1, "one item per slot")
  let t2 = ticket(store, "v2")
  let assert Ok(_) = folio.deliver(store, t2, 20)
  let assert Ok(_) = folio.deliver(store, t2, 21)
  // Delivering the replacement does not revive the stale ticket.
  let assert Error(error.Obsolete) = folio.deliver(store, t1, 22)
  s.check(fired(store, app, k) == [#(2, 1)], "only v2 fired, once")
  // Cancelled before delivery.
  let _ = lease(store, app, "v3", k, 3, 30)
  let t3 = ticket(store, "v3")
  let _ = lease(store, app, "cancel3", k, 0, 31)
  let assert Error(error.Obsolete) = folio.deliver(store, t3, 40)
  s.check(pending(admin, "adv_slots", ["v3"]) == 0, "cancelled slot is gone")
  // Out of order: a later arm, a late duplicate cancel with a new ID that
  // finds nothing to cancel, and the old ticket arriving last.
  let _ = lease(store, app, "v4", k, 4, 50)
  let t4 = ticket(store, "v4")
  let assert Ok(_) = folio.deliver(store, t4, 50)
  let assert "a1,a2,a3,c,a4,c" = lease(store, app, "cancel4", k, 0, 51)
  let assert Error(error.Obsolete) = folio.deliver(store, t3, 52)
  let assert Ok(_) = folio.deliver(store, t4, 53)
  s.check(fired(store, app, k) == [#(2, 1), #(4, 1)], "v2 and v4 fired once")
  // A ticket is tied to the store that fetched it.
  let assert Ok(reopened) = folio.postgres(app.program, pool)
  let assert Error(error.Mismatch(_)) = folio.deliver(reopened, t4, 60)
  let assert Ok(folio.Reproduced) = folio.replay_delivery(store, t4)
  let assert Ok([]) = folio.ready(store, 1_000_000, 10)
  Nil
}

type Round {
  Round(
    key: String,
    deliveries: List(Result(Nil, error.Fault)),
    replaced: String,
    cancelled: String,
  )
}

type Reply {
  Delivery(Result(Nil, error.Fault))
  Replaced(String)
  Cancelled(String)
}

fn race(pool, admin: pog.Connection, rounds: Int) -> #(Int, Int, Int) {
  let app = app("adv_race")
  let assert Ok(store) = folio.postgres(app.program, pool)
  let keys = s.repeat(rounds, fn(i) { "k" <> int.to_string(i) })
  // Arm version one everywhere and fetch every ticket before racing.
  list.each(keys, fn(k) {
    let _ = lease(store, app, "a1-" <> k, k, 1, 1)
    Nil
  })
  let tickets = list.map(keys, fn(k) { #(k, ticket(store, "a1-" <> k)) })
  let jobs =
    list.map(tickets, fn(pair) {
      let #(k, t1) = pair
      fn() {
        let deliver = fn() {
          s.settle(fn() { folio.deliver(store, t1, 5) }, 40)
          |> result_nil
        }
        let replies =
          s.concurrent(
            [
              fn() { Delivery(deliver()) },
              fn() { Delivery(deliver()) },
              fn() { Delivery(deliver()) },
              fn() { Replaced(lease(store, app, "a2-" <> k, k, 2, 2)) },
              fn() { Cancelled(lease(store, app, "c-" <> k, k, 0, 3)) },
            ],
            30_000,
          )
        let assert [Replaced(replaced)] =
          list.filter(replies, fn(r) {
            case r {
              Replaced(_) -> True
              _ -> False
            }
          })
        let assert [Cancelled(cancelled)] =
          list.filter(replies, fn(r) {
            case r {
              Cancelled(_) -> True
              _ -> False
            }
          })
        let deliveries =
          list.filter_map(replies, fn(r) {
            case r {
              Delivery(d) -> Ok(d)
              _ -> Error(Nil)
            }
          })
        Round(k, deliveries, replaced, cancelled)
      }
    })
  let results = s.concurrent(jobs, 60_000)
  let counts =
    list.fold(results, #(0, 0, 0), fn(acc, round) {
      let k = round.key
      let assert Ok(t1) = list.key_find(tickets, k)
      // All three deliveries agree: either the ticket committed once and
      // every redelivery returned its receipt, or it was superseded.
      let delivered = case list.unique(round.deliveries) {
        [Ok(Nil)] -> True
        [Error(error.Obsolete)] -> False
        other -> panic as { "deliveries disagreed: " <> string.inspect(other) }
      }
      let fires = fired(store, app, k)
      case delivered {
        True -> s.check(fires == [#(1, 1)], "v1 fired exactly once")
        False -> s.check(fires == [], "a superseded ticket had no effect")
      }
      // The final history orders the replacement and the cancellation.
      let last = case round.replaced, round.cancelled {
        "a1,a2", "a1,a2,c" -> "c"
        "a1,c,a2", "a1,c" -> "a2"
        r, c ->
          panic as {
            "replace and cancel did not serialize: " <> r <> " / " <> c
          }
      }
      let assert Ok(Some(final)) =
        folio.inspect(store, data.reader(app.history)(k))
      s.check(
        string.ends_with(final, "," <> last),
        "final history ends with the later turn",
      )
      s.check(
        pending(admin, "adv_race", ["a1-" <> k]) == 0,
        "v1 never stays pending",
      )
      // A cancelled slot is not resurrected by the late replacement.
      case last {
        "c" ->
          s.check(
            pending(admin, "adv_race", ["a2-" <> k]) == 0,
            "cancelled last: no pending",
          )
        _ ->
          s.check(
            pending(admin, "adv_race", ["a2-" <> k]) == 1,
            "replaced last: v2 pending",
          )
      }
      // The stale ticket keeps its verdict.
      let again = folio.deliver(store, t1, 6) |> result_nil
      case delivered {
        True -> s.check(again == Ok(Nil), "redelivery returned the receipt")
        False -> s.check(again == Error(error.Obsolete), "still obsolete")
      }
      case delivered, last {
        True, "c" -> #(acc.0 + 1, acc.1, acc.2 + 1)
        True, _ -> #(acc.0 + 1, acc.1, acc.2)
        False, "c" -> #(acc.0, acc.1 + 1, acc.2 + 1)
        False, _ -> #(acc.0, acc.1 + 1, acc.2)
      }
    })
  // Drain what remains: only replacements armed last, each fires once.
  let assert Ok(left) = folio.ready(store, 1_000_000, 1000)
  s.check(
    list.length(left) == rounds - counts.2,
    "one pending per slot replaced last",
  )
  list.each(left, fn(t) {
    let assert Ok(_) = folio.deliver(store, t, 1_000_000)
    let assert Ok(_) = folio.deliver(store, t, 1_000_001)
  })
  list.each(keys, fn(k) {
    s.check(
      list.all(fired(store, app, k), fn(row) { row.1 == 1 }),
      "no version fired twice",
    )
  })
  let assert Ok([]) = folio.ready(store, 2_000_000, 10)
  counts
}

fn result_nil(r: Result(a, error.Fault)) -> Result(Nil, error.Fault) {
  case r {
    Ok(_) -> Ok(Nil)
    Error(e) -> Error(e)
  }
}

pub fn main() -> Nil {
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  deterministic(pool, admin)
  let rounds = 32
  let #(delivered, superseded, cancelled) = race(pool, admin, rounds)
  io.println(
    "Deadline slot: stale, early, cancelled and out-of-order tickets had no effect; "
    <> int.to_string(rounds)
    <> " races of 3 deliveries vs replace vs cancel gave "
    <> int.to_string(delivered)
    <> " delivered once, "
    <> int.to_string(superseded)
    <> " obsolete, "
    <> int.to_string(cancelled)
    <> " ending cancelled with nothing pending and no version firing twice",
  )
}
