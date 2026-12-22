//// Many keys share one capacity, and many submitters share one key.
////
//// A capacity is observed through a count over rows that do not exist yet.
//// Every guest has its own instance, so only serializable predicate
//// tracking makes the turns agree on it. Contention must surface as a
//// transient fault, never as a recorded refusal: exactly `capacity` guests
//// must win, with the serial answers 1..capacity. The table's constraints
//// state the rule too, but only behind the decision: a turn that broke one
//// would end with the fault `Constraint`, which no caller here accepts.
////
//// The crowd of guests shows the answers under contention. It does not show
//// that the count must be read in the turn: with the count read on another
//// connection it passes too, because the guests meet on the same few index
//// pages and PostgreSQL refuses them for that. `race` shows it, with two
//// claims on the last place, no constraints, and a control that counts on
//// another connection and lets both in.

import adversity_capacity/sql
import adversity_support as s
import bank
import check
import folio/codec
import folio/context
import folio/error
import folio/port.{type Db, type Failure, type Port, type Postgres, type Reading}
import folio/runtime
import folio/workflow
import gleam/dict
import gleam/erlang/process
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
      react: fn(_, _) { [] },
    )
  let assert Ok(program) = ctx |> context.workflow(machine) |> context.build
  Seats(program, seat)
}

pub fn postgres() -> Port(Postgres, #(String, String), Option(Int), Int, Int) {
  counting(taken)
}

/// How many places of an event are taken.
fn taken(db: Db(access), event: String) -> Result(Int, Failure) {
  use all <- result.map(port.one(db, sql.count_taken(_, event)))
  all.taken
}

/// The port with another way to count, which only the race needs. It looks
/// for the guest's own row last. The race holds a claim after the count, so
/// that lookup comes after the rival's commit. Before it, the lookup would
/// lock the index page that the rival's row goes to, and PostgreSQL would
/// refuse the claim whatever it counted.
fn counting(
  taken: fn(Db(Reading), String) -> Result(Int, Failure),
) -> Port(Postgres, #(String, String), Option(Int), Int, Int) {
  port.postgres(
    load: fn(db, c: Claim) {
      use taken <- result.try(taken(db, c.0))
      use mine <- result.map(port.optional(db, sql.place(_, c.0, c.1)))
      #(option.map(mine, fn(row) { row.place }), taken)
    },
    save: fn(db, s) {
      port.wrote(db, sql.take(_, s.command.0, s.command.1, s.change), rows: 1)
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

/// A claim on the last place, overtaken after it counted by another guest's
/// claim, which commits. Returns the counts that its loads saw, its outcome,
/// and how many guests have a place at the end. The store is not checked,
/// because a check loads again.
fn overtaken(
  pool: process.Name(pog.Message),
  taken: fn(Db(Reading), String) -> Result(Int, Failure),
) -> #(List(Int), runtime.Outcome(Int, String), Int) {
  installed.emptied(pool, "seats")
  installed.spread(pool, "seats")
  let app = seats(counting(taken))
  let store = installed.open(app.program, pool)
  let claim = fn(guest) {
    let assert Ok(#(_, runtime.Accepted(_))) =
      s.settle(
        fn() { runtime.submit(store, guest, app.seat, #("e", guest)) },
        40,
        s.Contention,
      )
    Nil
  }
  list.each(s.range(1, capacity - 1), fn(i) { claim("g" <> int.to_string(i)) })
  let seen = process.new_subject()
  let slow =
    seats(
      counting(fn(db, event) {
        use n <- result.map(taken(db, event))
        process.send(seen, n)
        // The rival has one message ID, so a second load repeats nothing.
        let assert [Nil] = s.concurrent([fn() { claim("rival") }], 20_000)
        n
      }),
    )
  let assert Ok(#(_, outcome)) =
    s.settle(
      fn() {
        installed.open(slow.program, pool)
        |> runtime.submit("early", slow.seat, #("e", "early"))
      },
      40,
      s.Contention,
    )
  let assert Ok(pog.Returned(_, [all])) =
    sql.count_taken(pog.named_connection(pool), "e")
  #(drain(seen), outcome, all.taken)
}

fn drain(seen: process.Subject(a)) -> List(a) {
  case process.receive(seen, 0) {
    Ok(value) -> [value, ..drain(seen)]
    Error(Nil) -> []
  }
}

/// Without the constraints only the count holds the rule.
fn race(pool: process.Name(pog.Message), admin: pog.Connection) -> Nil {
  s.sql(
    admin,
    "ALTER TABLE seats.taken DROP CONSTRAINT taken_place_check, DROP CONSTRAINT taken_event_place_key",
  )
  // The claim counted one free place, was not committed, and counted again.
  let assert #([6, 7, ..], runtime.Refused("full"), 7) = overtaken(pool, taken)
  // Control: counted on another connection, the same claim commits.
  let outside = fn(db, event) {
    use all <- result.map(port.one(db, fn(_) { sql.count_taken(admin, event) }))
    all.taken
  }
  let assert #([6], runtime.Accepted(7), 8) = overtaken(pool, outside)
  io.println(
    "A claim overtaken after its count ran again and was refused; counted outside its turn, it let an eighth guest in",
  )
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
  race(pool, admin)
  s.report("Adversity capacity")
}
