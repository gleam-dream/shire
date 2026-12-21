//// Many keys share one invariant, and many submitters share one key.
////
//// A capacity is observed through a group count over rows that do not exist
//// yet. Every guest has its own instance, so only serializable predicate
//// tracking can keep the total within capacity. Contention must surface as
//// a transient fault, never as a recorded refusal: exactly `capacity`
//// guests must win, with the serial answers 1..capacity.

import adversity_support as s
import bank
import check
import folio
import folio/codec
import folio/data
import folio/error
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import pog

pub const capacity = 7

const events = 4

const guests = 40

pub type Seats {
  Seats(
    program: folio.Program,
    seat: folio.Endpoint(#(String, String), Int, String),
    taken: data.Groups(String, String, Int),
  )
}

pub fn seats(name: String) -> Seats {
  let ctx = folio.rooted(name, codec.text)
  let space = folio.space(ctx)
  let taken = data.groups(space, "seats", codec.text, codec.text, codec.integer)
  let seat =
    folio.under(
      ctx,
      "seat",
      codec.text,
      fn(c: #(String, String)) { c },
      codec.pair(codec.text, codec.text),
      codec.integer,
      codec.text,
    )
  let machine =
    folio.machine(
      seat,
      fn(c: #(String, String)) {
        let group = data.within(taken, c.0)
        use mine <- data.read(data.get(group, c.1))
        use n <- data.read(data.count(group))
        data.yield(#(mine, n))
      },
      fn(bundle) { #(data.value(bundle.0), bundle.1) },
      folio.rule(
        fn(mine, n, _, _) {
          case mine, n >= capacity {
            Some(_), _ -> folio.Refuse("already")
            _, True -> folio.Refuse("full")
            _, False -> folio.Accept(n + 1, n + 1)
          }
        },
        fn(_, place) { Some(place) },
        fn(_, _, _) { [] },
      ),
      fn(bundle, _, place) { [data.put(bundle.0, place)] },
    )
  let assert Ok(program) = folio.build(ctx, [data.grouped(taken)], [machine])
  Seats(program, seat, taken)
}

fn shared_invariant(pool, admin: pog.Connection) -> Nil {
  let app = seats("adv_capacity")
  let assert Ok(store) = folio.postgres(app.program, pool)
  let requests =
    list.flatten(
      s.repeat(events, fn(e) {
        s.repeat(guests, fn(g) {
          #("e" <> int.to_string(e), "g" <> int.to_string(g))
        })
      }),
    )
  let id = fn(r: #(String, String)) { "seat-" <> r.0 <> "-" <> r.1 }
  let replies =
    s.concurrent(
      list.map(requests, fn(r) {
        fn() {
          s.settle(fn() { folio.submit(store, id(r), 1, app.seat, r) }, 40)
        }
      }),
      60_000,
    )
  let paired = list.zip(requests, replies)
  list.each(s.repeat(events, fn(e) { "e" <> int.to_string(e) }), fn(event) {
    let mine = list.filter(paired, fn(p) { p.0.0 == event })
    let won =
      list.filter_map(mine, fn(p) {
        case p.1 {
          Ok(#(_, folio.Accepted(n))) -> Ok(n)
          _ -> Error(Nil)
        }
      })
    let full =
      list.count(mine, fn(p) {
        case p.1 {
          Ok(#(_, folio.Refused("full"))) -> True
          _ -> False
        }
      })
    s.check(
      list.sort(won, int.compare) == s.range(1, capacity),
      "event "
        <> event
        <> " winners saw a serial order "
        <> string.inspect(list.sort(won, int.compare)),
    )
    s.check(
      full == guests - capacity,
      "every other guest got a durable refusal",
    )
    let assert Ok(rows) =
      folio.inspect(store, data.all(data.within(app.taken, event)))
    s.check(list.length(rows) == capacity, "stored seats equal capacity")
  })
  // The journal agrees: one receipt per ID, refusals recorded as refusals.
  s.check(
    s.scalar(
      admin,
      "SELECT count(*) FROM adv_capacity.folio_journal WHERE machine='seat'",
    )
      == events * guests,
    "one receipt per request",
  )
  s.check(
    s.scalar(
      admin,
      "SELECT count(*) FROM adv_capacity.folio_journal WHERE result='no' AND detail='full'",
    )
      == events * { guests - capacity },
    "refusals are durable and only for capacity",
  )
  // Durable refusals: the same IDs return the original refusal and replay.
  list.each(list.take(requests, guests), fn(r) {
    let original = list.key_find(paired, r)
    let assert Ok(again) = folio.submit(store, id(r), 99, app.seat, r)
    let assert Ok(Ok(first)) = original
    s.check(again.1 == first.1, "resubmission returned the original outcome")
    let assert Ok(folio.Reproduced) = folio.replay(store, id(r))
  })
  Nil
}

fn hot_key(pool, admin: pog.Connection) -> Int {
  let app = bank.bank("adv_hot")
  let assert Ok(store) = folio.postgres(app.program, pool)
  let shared = s.repeat(16, fn(i) { "shared-" <> int.to_string(i) })
  let submitters = 48
  let replies =
    s.concurrent(
      s.repeat(submitters, fn(p) {
        fn() {
          // Each submitter sends the shared IDs in its own rotation, then
          // four IDs of its own.
          let rotated =
            list.append(list.drop(shared, p % 16), list.take(shared, p % 16))
          let own =
            s.repeat(4, fn(i) {
              "own-" <> int.to_string(p) <> "-" <> int.to_string(i)
            })
          list.map(list.append(rotated, own), fn(id) {
            #(
              id,
              s.settle(
                fn() { folio.submit(store, id, 1, app.credit, #("hot", 1)) },
                40,
              )
                |> result.map(fn(pair) { pair.1 }),
            )
          })
        }
      }),
      120_000,
    )
    |> list.flatten
  let distinct = 16 + submitters * 4
  // Every answer for one ID is the same, and the answers over distinct
  // IDs are exactly the serial balances 1..distinct.
  let by_id =
    list.fold(replies, [], fn(acc, pair) {
      case list.key_find(acc, pair.0) {
        Ok(seen) -> {
          s.check(seen == pair.1, "duplicate of " <> pair.0 <> " diverged")
          acc
        }
        Error(_) -> [pair, ..acc]
      }
    })
  s.check(list.length(by_id) == distinct, "distinct IDs")
  let answers =
    list.map(by_id, fn(pair) {
      case pair.1 {
        Ok(folio.Accepted(n)) -> n
        other -> panic as { "unexpected " <> string.inspect(other) }
      }
    })
  s.check(
    list.sort(answers, int.compare) == s.range(1, distinct),
    "answers are the serial balances",
  )
  let assert Ok([#("hot", total)]) =
    folio.inspect(store, data.all(app.balances))
  s.check(total == distinct, "balance equals distinct IDs")
  s.check(
    s.scalar(admin, "SELECT count(*) FROM adv_hot.folio_journal") == distinct,
    "one receipt per distinct ID",
  )
  let assert Error(error.ReusedId) =
    folio.submit(store, "shared-0", 2, app.credit, #("hot", 2))
  list.length(replies)
}

pub fn main() -> Nil {
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  shared_invariant(pool, admin)
  let calls = hot_key(pool, admin)
  io.println(
    "Capacity "
    <> int.to_string(capacity)
    <> " shared by "
    <> int.to_string(guests)
    <> " concurrent guests on each of "
    <> int.to_string(events)
    <> " events admitted exactly answers 1.."
    <> int.to_string(capacity)
    <> " with durable 'full' refusals; "
    <> int.to_string(calls)
    <> " calls from 48 submitters on one key applied 208 distinct IDs once with serial answers",
  )
}
