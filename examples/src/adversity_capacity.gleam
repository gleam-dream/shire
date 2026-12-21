//// Many keys share one capacity, and many submitters share one key.
////
//// A capacity is observed through a count over rows that do not exist yet.
//// Every guest has its own instance, so only serializable predicate
//// tracking makes the turns agree on it. Contention must surface as a
//// transient fault, never as a recorded refusal: exactly `capacity` guests
//// must win, with the serial answers 1..capacity. The table's constraints
//// state the rule too, but only behind the decision: a turn that broke one
//// would end with the fault `Constraint`, which no caller here accepts.

import adversity_capacity/sql
import adversity_support as s
import bank
import check
import folio/codec
import folio/context
import folio/error
import folio/port.{type Port, type Postgres}
import folio/runtime
import folio/workflow
import gleam/dict
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, Some}
import gleam/result
import gleam/string
import installed
import pog

/// The table's `CHECK` names it too.
pub const capacity = 7

const events = 4

const guests = 40

/// An event and a guest.
type Claim =
  #(String, String)

pub type Seats(mode) {
  Seats(
    program: context.Definition(mode),
    seat: workflow.Address(#(String, String), Int, String),
  )
}

/// The state is the guest's place; the fact is how many are taken.
pub fn seats(port: Port(mode, #(String, String), Option(Int), Int, Int)) {
  let ctx = context.rooted("seats", codec.text) |> context.revision(1)
  let #(ctx, seat) =
    workflow.under(
      ctx,
      "seat",
      part: codec.text,
      key: fn(c: Claim) { c },
      command: codec.pair(codec.text, codec.text),
      answer: codec.integer,
      refusal: codec.text,
    )
  let machine =
    workflow.define(
      seat,
      port
        |> port.recorded(
          state: codec.option(codec.integer),
          facts: codec.integer,
        ),
      decide: fn(mine, n, _, _) {
        case mine, n >= capacity {
          Some(_), _ -> workflow.Refuse("already")
          _, True -> workflow.Refuse("full")
          _, False -> workflow.Accept(n + 1, n + 1)
        }
      },
      evolve: fn(_, place) { Some(place) },
      react: fn(_, _, _) { [] },
    )
  let assert Ok(program) = ctx |> context.workflow(machine) |> context.build
  Seats(program, seat)
}

pub fn postgres() -> Port(Postgres, #(String, String), Option(Int), Int, Int) {
  port.postgres(
    load: fn(db, c: Claim) {
      use mine <- result.try(port.optional(sql.place(db, c.0, c.1)))
      use all <- result.map(port.one(sql.count_taken(db, c.0)))
      #(option.map(mine, fn(row) { row.place }), all.taken)
    },
    save: fn(db, s) {
      use place <- result.try(port.integer(s.change))
      port.wrote(sql.take(db, s.command.0, s.command.1, place), rows: 1)
    },
  )
}

fn shared_invariant(pool, admin: pog.Connection) -> Nil {
  let app = seats(postgres())
  let store = installed.open(app.program, pool)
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
          s.settle(
            fn() { runtime.submit(store, id(r), app.seat, r) },
            40,
            s.Contention,
          )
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
          Ok(#(_, runtime.Accepted(n))) -> Ok(n)
          _ -> Error(Nil)
        }
      })
    let full =
      list.count(mine, fn(p) {
        case p.1 {
          Ok(#(_, runtime.Refused("full"))) -> True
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
    let assert Ok(pog.Returned(rows: [stored], ..)) =
      sql.count_taken(admin, event)
    s.check(stored.taken == capacity, "stored seats equal capacity")
  })
  // The journal agrees: one receipt per ID, refusals recorded as refusals.
  s.check(
    s.scalar(
      admin,
      "SELECT count(*) FROM seats.folio_journal WHERE machine='seat'",
    )
      == events * guests,
    "one receipt per request",
  )
  s.check(
    s.scalar(
      admin,
      "SELECT count(*) FROM seats.folio_journal WHERE result='no' AND detail='full'",
    )
      == events * { guests - capacity },
    "refusals are durable and only for capacity",
  )
  // Durable refusals: the same IDs return the original refusal and replay.
  list.each(list.take(requests, guests), fn(r) {
    let original = list.key_find(paired, r)
    let assert Ok(again) = runtime.submit(store, id(r), app.seat, r)
    let assert Ok(Ok(first)) = original
    s.check(again.1 == first.1, "resubmission returned the original outcome")
    let assert Ok(runtime.Reproduced) = runtime.replay(store, id(r))
  })
  Nil
}

fn hot_key(pool, admin: pog.Connection) -> Int {
  let assert Ok(app) = bank.new(bank.postgres())
  let store = installed.open(app.program, pool)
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
                fn() { runtime.submit(store, id, app.credit, #("hot", 1)) },
                40,
                s.Contention,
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
        Ok(runtime.Accepted(n)) -> n
        other -> panic as { "unexpected " <> string.inspect(other) }
      }
    })
  s.check(
    list.sort(answers, int.compare) == s.range(1, distinct),
    "answers are the serial balances",
  )
  let assert [#("hot", total)] = dict.to_list(bank.stored(pool).balances)
  s.check(total == distinct, "balance equals distinct IDs")
  s.check(
    s.scalar(admin, "SELECT count(*) FROM bank.folio_journal") == distinct,
    "one receipt per distinct ID",
  )
  let assert Error(error.ReusedId) =
    runtime.submit(store, "shared-0", app.credit, #("hot", 2))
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
  s.report("Adversity capacity")
}
