//// A room can have one live hold. The guest owns the deadline, while
//// availability depends on every guest in the room.

import booking/sql
import folio/codec
import folio/context
import folio/port.{
  type Db, type Failure, type Memory, type Port, type Postgres, type Reading,
}
import folio/workflow.{type Address}
import gleam/dict.{type Dict}
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import pog

pub type Request {
  Hold(room: String, guest: String)
  Release(room: String, guest: String)
}

pub type Refusal {
  Unknown
  Closed
  Busy
  Absent
}

/// The fact: what a hold must know about its room. A release reads none.
pub type Room {
  Unread
  Missing
  Shut
  Vacant
  /// Held by any guest, this one included.
  Held
}

pub type Change {
  New
  Renew
  Vacate
}

/// One port per workflow, all for one backend. A port's type reads: backend,
/// command, state, facts, change.
pub type Ports(mode) {
  Ports(
    /// The state is whether the room is open.
    room: Port(mode, #(String, Bool), Bool, Nil, Bool),
    /// The state is whether the guest holds the room.
    booking: Port(mode, Request, Bool, Room, Change),
    /// The state counts what the guest was sent.
    notice: Port(mode, String, Int, Nil, Int),
  )
}

pub type App(mode) {
  App(
    program: context.Definition(mode),
    room: Address(#(String, Bool), Nil, Nil),
    booking: Address(Request, Nil, Refusal),
    notice: Address(String, Int, Nil),
  )
}

fn request() -> codec.Codec(Request) {
  let fields = codec.pair(codec.text, codec.pair(codec.text, codec.text))
  codec.map(
    fields,
    format: "request-v1",
    into: fn(c: Request) {
      let verb = case c {
        Hold(..) -> "hold"
        Release(..) -> "release"
      }
      #(verb, #(c.room, c.guest))
    },
    from: fn(parts) {
      let #(verb, #(room, guest)) = parts
      case verb {
        "hold" -> Ok(Hold(room, guest))
        "release" -> Ok(Release(room, guest))
        _ -> Error(Nil)
      }
    },
  )
}

fn refusal() -> codec.Codec(Refusal) {
  codec.custom(
    format: "refusal-v1",
    encode: fn(r) {
      case r {
        Unknown -> "unknown"
        Closed -> "closed"
        Busy -> "busy"
        Absent -> "absent"
      }
    },
    decode: fn(s) {
      case s {
        "unknown" -> Ok(Unknown)
        "closed" -> Ok(Closed)
        "busy" -> Ok(Busy)
        "absent" -> Ok(Absent)
        _ -> Error(Nil)
      }
    },
  )
}

/// Holds expire ten ticks after the turn that places or renews them.
pub fn app(ports: Ports(mode)) -> App(mode) {
  holding(ports, 10)
}

/// Holds expire `hold` ticks after the turn: milliseconds on PostgreSQL,
/// where the database stamps each turn.
pub fn holding(ports: Ports(mode), hold: Int) -> App(mode) {
  let ctx = context.rooted("booking", codec.text) |> context.revision(1)
  let #(ctx, room) =
    workflow.at(
      ctx,
      "door",
      key: fn(c: #(String, Bool)) { c.0 },
      command: codec.pair(codec.text, codec.boolean),
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, booking) =
    workflow.under(
      ctx,
      "booking",
      part: codec.text,
      key: fn(c: Request) { #(c.room, c.guest) },
      command: request(),
      answer: codec.unit,
      refusal: refusal(),
    )
  let #(ctx, notice) =
    workflow.apart(
      ctx,
      "notice",
      identity: codec.text,
      key: fn(guest) { guest },
      command: codec.text,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, expiry) =
    workflow.deadline(ctx, "expires", of: booking, to: booking)
  let configure =
    workflow.define(
      room,
      ports.room,
      decide: fn(_, _, c: #(String, Bool), _) { workflow.Accept(Nil, c.1) },
      evolve: fn(_, open) { open },
      react: fn(_, _) { [] },
    )
  let notify =
    workflow.define(
      notice,
      ports.notice |> port.recorded(state: codec.integer, facts: codec.unit),
      decide: fn(n, _, _, _) { workflow.Accept(n + 1, 1) },
      evolve: fn(n, d) { n + d },
      react: fn(_, _) { [] },
    )
  let handle =
    workflow.define(
      booking,
      ports.booking |> port.recorded(state: codec.boolean, facts: facts()),
      decide: decide,
      evolve: fn(_, change) { change != Vacate },
      react: fn(s, now) {
        case s.change {
          Vacate -> [workflow.disarm(expiry)]
          New -> [
            workflow.send(notice, s.command.guest),
            release(
              expiry,
              s.command,
              timestamp.add(now, duration.milliseconds(hold)),
            ),
          ]
          Renew -> [
            release(
              expiry,
              s.command,
              timestamp.add(now, duration.milliseconds(hold)),
            ),
          ]
        }
      },
    )
  let assert Ok(program) =
    ctx
    |> context.workflow(handle)
    |> context.workflow(notify)
    |> context.workflow(configure)
    |> context.build
  App(program, room, booking, notice)
}

fn release(
  expiry: workflow.Deadline(Request, Request),
  request: Request,
  due: Timestamp,
) -> workflow.Effect(Request) {
  workflow.arm(expiry, Release(request.room, request.guest), due:)
}

fn decide(
  mine: Bool,
  room: Room,
  cmd: Request,
  _now: Timestamp,
) -> workflow.Decision(Nil, Change, Refusal) {
  case cmd, mine, room {
    Release(..), True, _ -> workflow.Accept(Nil, Vacate)
    Release(..), False, _ -> workflow.Refuse(Absent)
    Hold(..), _, Missing | Hold(..), _, Unread -> workflow.Refuse(Unknown)
    Hold(..), _, Shut -> workflow.Refuse(Closed)
    Hold(..), True, _ -> workflow.Owe(Renew)
    Hold(..), False, Held -> workflow.Refuse(Busy)
    Hold(..), False, Vacant -> workflow.Owe(New)
  }
}

fn facts() -> codec.Codec(Room) {
  codec.enum([
    #("unread", Unread),
    #("missing", Missing),
    #("shut", Shut),
    #("vacant", Vacant),
    #("held", Held),
  ])
}

// --- memory ----------------------------------------------------------------

pub type Hotel {
  Hotel(
    /// Whether each room is open.
    rooms: Dict(String, Bool),
    /// The guest who holds each room.
    holds: Dict(String, String),
    /// How many notices each guest was sent.
    notices: Dict(String, Int),
  )
}

pub fn no_rooms() -> Hotel {
  Hotel(rooms: dict.new(), holds: dict.new(), notices: dict.new())
}

pub fn memory() -> Ports(Memory(Hotel)) {
  Ports(
    room: port.memory(
      load: fn(db: Hotel, c: #(String, Bool)) {
        #(dict.get(db.rooms, c.0) |> result.unwrap(False), Nil)
      },
      save: fn(db, s) {
        Hotel(..db, rooms: dict.insert(db.rooms, s.command.0, s.after))
      },
    ),
    booking: port.memory(
      load: fn(db: Hotel, c: Request) {
        let holder = dict.get(db.holds, c.room)
        let room = case c, dict.get(db.rooms, c.room), holder {
          Release(..), _, _ -> Unread
          Hold(..), Error(Nil), _ -> Missing
          Hold(..), Ok(False), _ -> Shut
          Hold(..), Ok(True), Error(Nil) -> Vacant
          Hold(..), Ok(True), Ok(_) -> Held
        }
        #(holder == Ok(c.guest), room)
      },
      save: fn(db, s) {
        let holds = case s.after {
          True -> dict.insert(db.holds, s.command.room, s.command.guest)
          False -> dict.delete(db.holds, s.command.room)
        }
        Hotel(..db, holds:)
      },
    ),
    notice: port.memory(
      load: fn(db: Hotel, guest) {
        #(dict.get(db.notices, guest) |> result.unwrap(0), Nil)
      },
      save: fn(db, s) {
        Hotel(..db, notices: dict.insert(db.notices, s.command, s.after))
      },
    ),
  )
}

// --- PostgreSQL ------------------------------------------------------------

pub fn postgres() -> Ports(Postgres) {
  Ports(
    room: port.postgres(
      load: fn(db, c: #(String, Bool)) {
        use row <- result.map(port.optional(db, sql.room(_, c.0)))
        #(row == Some(sql.RoomRow(open: True)), Nil)
      },
      save: fn(db, s) {
        port.wrote(db, sql.put_room(_, s.command.0, s.after), rows: 1)
      },
    ),
    booking: port.postgres(
      load: fn(db, c: Request) {
        use holder <- result.try(port.optional(db, sql.holder(_, c.room)))
        use room <- result.map(case c {
          Release(..) -> Ok(Unread)
          Hold(..) -> vacancy(db, c.room, holder != None)
        })
        #(holder == Some(sql.HolderRow(c.guest)), room)
      },
      save: fn(db, s) {
        let #(room, guest) = #(s.command.room, s.command.guest)
        case s.before, s.after {
          False, True -> port.wrote(db, sql.hold(_, room, guest), rows: 1)
          True, False -> port.wrote(db, sql.release(_, room, guest), rows: 1)
          True, True | False, False -> Ok(Nil)
        }
      },
    ),
    notice: port.postgres(
      load: fn(db, guest) {
        use row <- result.map(port.optional(db, sql.sent(_, guest)))
        #(option.map(row, fn(r) { r.sent }) |> option.unwrap(0), Nil)
      },
      save: fn(db, s) {
        port.wrote(db, sql.put_sent(_, s.command, s.after), rows: 1)
      },
    ),
  )
}

/// The room, which stays as it was read until the turn commits.
fn vacancy(db: Db(Reading), room: String, held: Bool) -> Result(Room, Failure) {
  use row <- result.map(
    port.optional(port.locking(db), sql.pinned_room(_, room)),
  )
  case row, held {
    None, _ -> Missing
    Some(sql.PinnedRoomRow(open: False)), _ -> Shut
    Some(sql.PinnedRoomRow(open: True)), False -> Vacant
    Some(sql.PinnedRoomRow(open: True)), True -> Held
  }
}

/// Everything the tables hold, outside any turn.
pub fn stored(pool: process.Name(pog.Message)) -> Hotel {
  let db = pog.named_connection(pool)
  let assert Ok(rooms) = sql.rooms(db)
  let assert Ok(holds) = sql.holds(db)
  let assert Ok(notices) = sql.notices(db)
  Hotel(
    rooms: dict.from_list(list.map(rooms.rows, fn(r) { #(r.name, r.open) })),
    holds: dict.from_list(list.map(holds.rows, fn(r) { #(r.room, r.guest) })),
    notices: dict.from_list(
      list.map(notices.rows, fn(r) { #(r.guest, r.sent) }),
    ),
  )
}
