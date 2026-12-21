//// A room can have one live hold. The guest owns the deadline, while
//// availability depends on every guest in the room.

import folio/codec
import folio/context
import folio/data
import folio/storage
import folio/workflow
import gleam/option.{None, Some}

pub type Request {
  Hold(room: String, guest: String)
  Release(room: String, guest: String)
}

pub type Refusal {
  Closed
  Busy
  Absent
}

pub type App(mode) {
  App(
    program: context.Definition(mode),
    room: workflow.Address(#(String, Int), Nil, Nil),
    booking: workflow.Address(Request, Nil, Refusal),
    notice: workflow.Address(String, Int, Nil),
    counts: storage.Table(storage.Whole(storage.Keyed), String, Int),
    reservations: storage.Groups(String, String, Int),
  )
}

type Change {
  New(Request)
  Renew(Request)
  Vacate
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
        Closed -> "closed"
        Busy -> "busy"
        Absent -> "absent"
      }
    },
    decode: fn(s) {
      case s {
        "closed" -> Ok(Closed)
        "busy" -> Ok(Busy)
        "absent" -> Ok(Absent)
        _ -> Error(Nil)
      }
    },
  )
}

/// Holds expire ten ticks after the turn that places or renews them.
pub fn app(name: String) -> App(mode) {
  holding(name, 10)
}

/// Holds expire `hold` ticks after the turn: milliseconds on PostgreSQL,
/// where the database stamps each turn.
pub fn holding(name: String, hold: Int) -> App(mode) {
  let ctx = context.rooted(name, codec.text)
  let #(ctx, rooms) = storage.table(ctx, "rooms", codec.text, codec.integer)
  let #(ctx, reservations) =
    storage.groups(ctx, "holds", codec.text, codec.text, codec.integer)
  let #(ctx, counts) = storage.table(ctx, "notices", codec.text, codec.integer)
  let #(ctx, room) =
    workflow.at(
      ctx,
      "door",
      key: fn(c: #(String, Int)) { c.0 },
      command: codec.pair(codec.text, codec.integer),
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
  let configure =
    workflow.define(
      room,
      storage.value(rooms, fn(c: #(String, Int)) { c.0 }, 0),
      decide: fn(_, _, c: #(String, Int), _) { workflow.Accept(Nil, c.1) },
      evolve: fn(_, status) { status },
      react: fn(_, _, _) { [] },
    )
  let notify =
    workflow.define(
      notice,
      storage.value(counts, fn(g) { g }, 0),
      decide: fn(n, _, _, _) { workflow.Accept(n + 1, 1) },
      evolve: fn(n, d) { n + d },
      react: fn(_, _, _) { [] },
    )
  let handle =
    workflow.define(
      booking,
      storage.rows(
        load: fn(c: Request) {
          let group = data.within(reservations, c.room)
          use cell <- data.read(data.get(group, c.guest))
          case c {
            Release(..) -> data.yield(#(cell, False, False))
            Hold(..) -> {
              use door <- data.read(data.protect(rooms, c.room))
              use active <- data.read(data.count(group))
              data.yield(#(cell, data.value(door) == Some(1), active > 0))
            }
          }
        },
        project: fn(bundle) {
          #(data.value(bundle.0) != None, #(bundle.1, bundle.2))
        },
        save: fn(bundle, live, _) {
          case live {
            True -> [data.put(bundle.0, 1)]
            False -> [data.remove(bundle.0)]
          }
        },
      ),
      decide: decide,
      evolve: fn(_, change) { change != Vacate },
      react: fn(_, change, now) {
        case change {
          Vacate -> [workflow.disarm("expires")]
          New(c) -> [
            workflow.send(notice, c.guest),
            expiry(booking, c, now + hold),
          ]
          Renew(c) -> [expiry(booking, c, now + hold)]
        }
      },
    )
  let assert Ok(program) =
    ctx
    |> context.workflow(handle)
    |> context.workflow(notify)
    |> context.workflow(configure)
    |> context.build
  App(program, room, booking, notice, counts, reservations)
}

fn expiry(
  ep: workflow.Address(Request, Nil, Refusal),
  request: Request,
  due: Int,
) -> workflow.Effect {
  workflow.arm(
    ep,
    Release(request.room, request.guest),
    slot: "expires",
    due: due,
  )
}

fn decide(
  mine: Bool,
  facts: #(Bool, Bool),
  cmd: Request,
  _now: Int,
) -> workflow.Decision(Nil, Change, Refusal) {
  case cmd, mine, facts {
    Release(..), True, _ -> workflow.Accept(Nil, Vacate)
    Release(..), False, _ -> workflow.Refuse(Absent)
    Hold(..), _, #(False, _) -> workflow.Refuse(Closed)
    Hold(..), True, _ -> workflow.Owe(Renew(cmd))
    Hold(..), False, #(_, True) -> workflow.Refuse(Busy)
    Hold(..), False, _ -> workflow.Owe(New(cmd))
  }
}
