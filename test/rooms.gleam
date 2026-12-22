//// A context whose rules the data keeps: a room has a number of places, and a
//// seat is taken once. The decision looks at neither. It names the two
//// constraints, or what its `named` says, with a refusal for each, which says
//// how many seats the turn had loaded.

import folio/codec
import folio/context
import folio/port.{
  type Db, type Memory, type Port, type Postgres, type Reading, type Writing,
}
import folio/runtime
import folio/workflow.{type Address}
import gleam/dict.{type Dict}
import gleam/dynamic/decode as d
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import pog

/// A room and a seat. A seat whose name starts with "later" is owed, and one
/// with "ghost" breaks a deferred constraint.
pub type Take =
  #(String, String)

/// The state is the room's seats, and the fact is whether the house is open.
pub type TakePort(mode) =
  Port(mode, Take, List(String), Bool, String)

pub type Rooms(mode) {
  Rooms(
    definition: context.Definition(mode),
    take: Address(Take, Int, String),
    /// Sends the command to `take`.
    ask: Address(Take, Nil, Nil),
  )
}

/// A constraint that the decision names, and its refusal.
pub type Named =
  #(String, String)

pub const both = [#("room_not_full", "full"), #("seat_free", "taken")]

/// What `use_named` said last in this process. With `refuse` the decision itself
/// refuses, for that reason, and names the others all the same.
@external(erlang, "replay_test_ffi", "writer")
pub fn named() -> List(Named)

@external(erlang, "replay_test_ffi", "use_writer")
pub fn use_named(named: List(Named)) -> Nil

fn takes(ctx, name, answer, refusal) {
  workflow.apart(
    ctx,
    name,
    identity: codec.pair(codec.text, codec.text),
    key: fn(c: Take) { c },
    command: codec.pair(codec.text, codec.text),
    answer:,
    refusal:,
  )
}

pub fn new(port: TakePort(mode), named: fn() -> List(Named)) -> Rooms(mode) {
  let ctx = context.new("hotel") |> context.revision(1)
  let #(ctx, take) = takes(ctx, "take", codec.integer, codec.text)
  let #(ctx, ask) = takes(ctx, "ask", codec.unit, codec.unit)
  let #(ctx, another) = workflow.deadline(ctx, "x", of: take, to: take)
  let taking =
    workflow.define(
      take,
      port,
      decide: fn(seats, open, c: Take, _) {
        let loaded = " of " <> int.to_string(list.length(seats))
        let seated = case list.key_find(named(), "refuse"), c.1 {
          Ok(reason), _ -> workflow.Refuse(reason)
          _, "later" <> _ -> workflow.Owe(c.1)
          _, _ -> workflow.Accept(list.length(seats) + 1, c.1)
        }
        case open {
          False -> workflow.Refuse("closed")
          True ->
            list.fold(named(), seated, fn(decision, name) {
              decision
              |> workflow.Unless(constraint: name.0, refusal: name.1 <> loaded)
            })
        }
      },
      evolve: fn(seats, seat) { list.sort([seat, ..seats], string.compare) },
      // Another seat, so that a refusal has work not to send.
      react: fn(s, now) {
        case s.command.1 {
          "pair" -> [
            workflow.arm(another, #(s.command.0, "x"), due: now),
          ]
          _ -> []
        }
      },
    )
  let asking =
    workflow.define(
      ask,
      port.none(),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(s, _) { [workflow.send(take, s.command)] },
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(taking)
    |> context.workflow(asking)
    |> context.build
  Rooms(definition:, take:, ask:)
}

pub fn recorded(port: TakePort(mode)) -> TakePort(mode) {
  port.recorded(port, state: codec.list(codec.text), facts: codec.boolean)
}

// --- memory ----------------------------------------------------------------

/// Each room's places and seats.
pub type House =
  Dict(String, #(Int, List(String)))

pub const places = [#("small", 1), #("large", 3)]

pub fn house() -> House {
  use house, room <- list.fold(places, dict.new())
  dict.insert(house, room.0, #(room.1, []))
}

/// Without the constraints.
pub fn unkept() -> TakePort(Memory(House)) {
  port.memory(
    load: fn(house, c: Take) { #(seats(house, c.0), True) },
    save: fn(house, s) {
      use room <- dict.upsert(house, s.command.0)
      let assert Some(#(places, seats)) = room
      #(places, list.sort([s.change, ..seats], string.compare))
    },
  )
}

pub fn seats(house: House, room: String) -> List(String) {
  let assert Ok(#(_, seats)) = dict.get(house, room)
  seats
}

pub fn memory() -> TakePort(Memory(House)) {
  port.constrained(unkept(), by: broken)
}

/// PostgreSQL meets the seat's key before the room's count, as `save` writes
/// them.
pub fn broken(house: House) -> Result(Nil, String) {
  use _, #(places, seats) <- list.try_fold(dict.values(house), Nil)
  case list.unique(seats) == seats, list.length(seats) <= places {
    False, _ -> Error("seat_free")
    _, False -> Error("room_not_full")
    _, _ -> Ok(Nil)
  }
}

// --- PostgreSQL ------------------------------------------------------------

pub const tables = [
  "CREATE TABLE hotel.house (open boolean NOT NULL)",
  "CREATE TABLE hotel.rooms (
    id text PRIMARY KEY,
    places integer NOT NULL,
    taken integer NOT NULL DEFAULT 0,
    CONSTRAINT room_not_full CHECK (taken <= places))",
  "CREATE TABLE hotel.seats (
    room text NOT NULL REFERENCES hotel.rooms (id),
    seat text COLLATE \"C\" NOT NULL,
    guest text CONSTRAINT guest_known
      REFERENCES hotel.rooms (id) DEFERRABLE INITIALLY DEFERRED,
    CONSTRAINT seat_free PRIMARY KEY (room, seat))",
]

/// The queries that make every room empty and the house open.
pub fn emptied() -> List(String) {
  let rooms =
    list.map(places, fn(room) {
      "('" <> room.0 <> "'," <> int.to_string(room.1) <> ")"
    })
  [
    "TRUNCATE hotel.house, hotel.rooms, hotel.seats, hotel.folio_instances, hotel.folio_pending, hotel.folio_journal",
    "INSERT INTO hotel.house VALUES (true)",
    "INSERT INTO hotel.rooms (id, places) VALUES " <> string.join(rooms, ","),
  ]
}

pub fn postgres() -> TakePort(Postgres) {
  port.postgres(load:, save:)
}

pub fn load(
  db: Db(Reading),
  c: Take,
) -> Result(#(List(String), Bool), port.Failure) {
  use seats <- result.try(port.rows(db, seated(_, c.0)))
  use open <- result.map(open(db))
  #(seats, open)
}

pub fn open(db: Db(Reading)) -> Result(Bool, port.Failure) {
  use db <- port.one(db)
  pog.query("SELECT open FROM hotel.house")
  |> pog.returning(d.at([0], d.bool))
  |> pog.execute(db)
}

pub fn seated(
  db: pog.Connection,
  room: String,
) -> Result(pog.Returned(String), pog.QueryError) {
  pog.query("SELECT seat FROM hotel.seats WHERE room = $1 ORDER BY seat")
  |> pog.parameter(pog.text(room))
  |> pog.returning(d.at([0], d.string))
  |> pog.execute(db)
}

/// Nothing in the types says that a writer of a seat counts it. Here it does.
pub fn save(
  db: Db(Writing),
  s: port.Step(Take, List(String), String),
) -> Result(Nil, port.Failure) {
  use _ <- result.try(port.wrote(db, seat(_, s.command.0, s.change), rows: 1))
  use db <- port.wrote(db, rows: 1)
  pog.query("UPDATE hotel.rooms SET taken = taken + 1 WHERE id = $1")
  |> pog.parameter(pog.text(s.command.0))
  |> pog.execute(db)
}

pub fn seat(
  db: pog.Connection,
  room: String,
  seat: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let guest: Option(String) = case seat {
    "ghost" <> _ -> Some(seat)
    _ -> None
  }
  pog.query("INSERT INTO hotel.seats (room, seat, guest) VALUES ($1, $2, $3)")
  |> pog.parameter(pog.text(room))
  |> pog.parameter(pog.text(seat))
  |> pog.parameter(pog.nullable(pog.text, guest))
  |> pog.execute(db)
}

// --- a scenario for both backends ------------------------------------------

/// One place, asked for by each kind of decision. What is left at the end is
/// the first seat.
pub fn scenario(s: runtime.Store(m), app: Rooms(m)) -> runtime.Store(m) {
  use_named(both)
  let assert Ok(#(s, runtime.Accepted(1))) =
    runtime.submit(s, "one", app.take, #("small", "a"))
  let assert Ok(#(s, runtime.Refused("full of 1"))) =
    runtime.submit(s, "two", app.take, #("small", "b"))
  let assert Ok(#(s, runtime.Refused("taken of 1"))) =
    runtime.submit(s, "again", app.take, #("small", "a"))
  let assert Ok(#(s, runtime.Refused("full of 1"))) =
    runtime.submit(s, "owed", app.take, #("small", "later"))
  // A refusal sends nothing.
  let assert Ok(#(s, runtime.Refused("full of 1"))) =
    runtime.submit(s, "pair", app.take, #("small", "pair"))
  let assert Ok([]) = runtime.ready(s, 10)
  // The same ID has the same answer, also if the decision names nothing.
  use_named([])
  let assert Ok(#(s, runtime.Refused("full of 1"))) =
    runtime.submit(s, "two", app.take, #("small", "b"))
  use_named(both)
  s
}

/// The record of a broken constraint is reproduced while the rules give that
/// constraint that refusal.
pub fn replays(s: runtime.Store(m)) -> Nil {
  let check = fn(names, id, expected) {
    use_named(names)
    let assert True = runtime.replay(s, id) == Ok(expected)
      as string.inspect(#(names, id))
  }
  check(both, "one", runtime.Reproduced)
  check(both, "two", runtime.Reproduced)
  check(both, "again", runtime.Reproduced)
  check(both, "owed", runtime.Reproduced)
  // The other constraint only.
  let assert [full, taken] = both
  check([full], "two", runtime.Reproduced)
  check([taken], "two", runtime.Diverged)
  check([full], "again", runtime.Diverged)
  // Another refusal for it, one of another name, and none.
  check([#("room_not_full", "no place")], "two", runtime.Diverged)
  check([#("room_full", "full")], "two", runtime.Diverged)
  check([], "two", runtime.Diverged)
  // Rules that refuse by themselves save nothing, so nothing breaks. That
  // differs from the record, also with the same words.
  check([#("refuse", "shut"), ..both], "two", runtime.Diverged)
  check([#("refuse", "full of 1"), ..both], "two", runtime.Diverged)
  // An accepted turn broke nothing, so it does not depend on the names.
  check([], "one", runtime.Reproduced)
  use_named(both)
}
