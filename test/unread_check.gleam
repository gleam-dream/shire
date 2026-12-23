//// A decision on a fact its `load` did not read, run by `postgres_check`.
//// A room holds one guest. One port counts the guests in the turn. Two others
//// take the count from outside it: from the command, which carries what the
//// caller saw, and from another connection. Turns one after the other,
//// checked, cannot tell the three apart. Two turns at the same time do.

import folio/codec
import folio/context
import folio/port.{type Db, type Port, type Postgres, type Reading}
import folio/runtime.{type Outcome, Accepted, Refused}
import folio/workflow.{type Address, Accept, Refuse}
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import installed
import pog
import race

@external(erlang, "folio_test_ffi", "count")
fn count(key: String) -> Int

/// A guest, their room, and how many guests the caller saw in it.
type Enter {
  Enter(guest: String, room: String, seen: Int)
}

/// The state is whether the guest is in, the fact how many are.
type RoomPort =
  Port(Postgres, Enter, Bool, Int, Nil)

type Rooms {
  Rooms(
    definition: context.Definition(Postgres),
    enter: Address(Enter, Nil, String),
  )
}

fn rooms(port: RoomPort) -> Rooms {
  let command =
    codec.map(
      codec.pair(codec.text, codec.pair(codec.text, codec.integer)),
      format: "enter",
      into: fn(c: Enter) { #(c.guest, #(c.room, c.seen)) },
      from: fn(c: #(String, #(String, Int))) { Ok(Enter(c.0, c.1.0, c.1.1)) },
    )
  let #(ctx, enter) =
    workflow.apart(
      context.new("rooms") |> context.revision(1),
      "enter",
      identity: codec.text,
      command:,
      key: fn(c) { c.guest },
      answer: codec.unit,
      refusal: codec.text,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        enter,
        port,
        decide: fn(inside, guests, _, _) {
          case inside, guests {
            True, _ -> Refuse("inside")
            False, 0 -> Accept(Nil, Nil)
            False, _ -> Refuse("full")
          }
        },
        evolve: fn(_, _) { True },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  Rooms(definition, enter)
}

/// `hold` runs between a turn's `load` and its writes.
fn entering(
  guests: fn(Db(Reading), Enter) -> Result(Int, port.Failure),
  hold: fn() -> Nil,
) -> RoomPort {
  port.postgres(
    load: fn(db, c: Enter) {
      use inside <- result.try(
        port.one(db, fn(db) {
          pog.query("SELECT EXISTS (SELECT FROM rooms.guests WHERE guest = $1)")
          |> pog.parameter(pog.text(c.guest))
          |> pog.returning(d.at([0], d.bool))
          |> pog.execute(db)
        }),
      )
      use guests <- result.map(guests(db, c))
      #(inside, guests)
    },
    save: fn(db, s) {
      hold()
      use db <- port.wrote(db, rows: 1)
      pog.query("INSERT INTO rooms.guests (guest, room) VALUES ($1, $2)")
      |> pog.parameter(pog.text(s.command.guest))
      |> pog.parameter(pog.text(s.command.room))
      |> pog.execute(db)
    },
  )
}

fn inside(db: pog.Connection, room: String) {
  pog.query("SELECT count(*) FROM rooms.guests WHERE room = $1")
  |> pog.parameter(pog.text(room))
  |> pog.returning(d.at([0], d.int))
  |> pog.execute(db)
}

fn reads(db: Db(access), c: Enter) -> Result(Int, port.Failure) {
  port.one(db, inside(_, c.room))
}

fn believes(_: Db(access), c: Enter) -> Result(Int, port.Failure) {
  Ok(c.seen)
}

/// Two turns wait for each other: each says that it has loaded, and goes on
/// once both have. A turn that runs again does not wait.
fn pair() -> fn() -> Nil {
  let meeting = process.new_subject()
  process.spawn(fn() {
    let here = process.new_subject()
    process.send(meeting, here)
    let assert Ok(first) = process.receive(here, 60_000)
    let assert Ok(second) = process.receive(here, 60_000)
    process.send(first, Nil)
    process.send(second, Nil)
  })
  let assert Ok(here) = process.receive(meeting, 60_000)
  fn() {
    case count("loaded") {
      1 -> {
        let go = process.new_subject()
        process.send(here, go)
        let assert Ok(Nil) = process.receive(go, 60_000)
        Nil
      }
      _ -> Nil
    }
  }
}

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  installed.new(pool, "rooms", 1, [
    "CREATE TABLE rooms.guests (guest text PRIMARY KEY, room text NOT NULL)",
  ])
  let look = pog.named_connection(pool)
  // On nearly empty tables PostgreSQL's conflicts are as coarse as a page,
  // so any two turns at once conflict, and the one that runs again finds
  // the other's guest wherever it looks. These rows keep Ann's and Bob's
  // on pages of their own, as in a table that has been in use.
  list.each(
    [
      "INSERT INTO rooms.guests SELECT 'b' || i, 'filler' FROM generate_series(1, 5000) i",
      "INSERT INTO rooms.folio_journal (id, owner, machine, command, moment, result, detail, trace)
        SELECT 'input:b' || i, 'enter:b' || i, 'enter', '', 0, 'ok', '', 'null' FROM generate_series(1, 5000) i",
      "INSERT INTO rooms.folio_instances (owner, revision, turn) SELECT 'enter:b' || i, 1, 'input:b' || i FROM generate_series(1, 5000) i",
      "ANALYZE rooms.guests, rooms.folio_journal, rooms.folio_instances",
    ],
    installed.execute(pool, _),
  )
  let seen = fn(room) {
    let assert Ok(pog.Returned(_, [n])) = inside(look, room)
    n
  }
  let enter = fn(guests, hold, room, guest, seen) {
    let app = rooms(entering(guests, hold))
    let s = runtime.checked(installed.open(app.definition, pool))
    let guest = guest <> "-" <> room
    use <- race.settled
    use #(_, outcome) <- result.map(runtime.submit(
      s,
      guest,
      app.enter,
      Enter(guest, room, seen),
    ))
    outcome
  }
  // One after the other, each caller counts and then submits.
  let one_by_one = fn(guests, room) -> List(Outcome(Nil, String)) {
    use guest <- list.map(["ann", "bob"])
    let assert Ok(outcome) =
      enter(guests, fn() { Nil }, room, guest, seen(room))
    outcome
  }
  let elsewhere = fn(db, c: Enter) {
    port.one(db, fn(_) { inside(look, c.room) })
  }
  let ports = [
    #("reads", reads, 1),
    #("believes", believes, 2),
    #("elsewhere", elsewhere, 2),
  ]
  list.each(ports, fn(port) {
    let room = "serial-" <> port.0
    let assert [Accepted(Nil), Refused("full")] = one_by_one(port.1, room)
      as room
    let assert 1 = seen(room) as room
  })
  // Both callers count, both submit, and both turns load before either
  // writes.
  let at_once = fn(guests, room) -> Int {
    let hold = pair()
    let before = seen(room)
    let outcomes =
      race.together({
        use guest <- list.map(["ann", "bob"])
        fn() { enter(guests, hold, room, guest, before) }
      })
    let accepted = list.count(outcomes, fn(o) { o == Ok(Accepted(Nil)) })
    let refused = list.count(outcomes, fn(o) { o == Ok(Refused("full")) })
    let assert True = accepted + refused == 2 as string.inspect(outcomes)
    let assert True = seen(room) == accepted
    accepted
  }
  list.each(ports, fn(port) {
    let room = "together-" <> port.0
    let assert True = at_once(port.1, room) == port.2 as room
  })
  io.println(
    "postgres: two ports that decided on a count their turn had not read passed the serial test, checked, and let two concurrent turns overfill a room of one; the port that read it did not",
  )
}
