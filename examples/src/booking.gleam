//// A room can have one live hold. The guest owns the deadline, while
//// availability depends on every guest in the room.

import folio
import folio/codec
import folio/data
import gleam/option.{None, Some}
import gleam/result

pub type Request {
  Hold(room: String, guest: String)
  Release(room: String, guest: String)
}

pub type Refusal {
  Closed
  Busy
  Absent
}

pub type App {
  App(
    program: folio.Program,
    room: folio.Endpoint(#(String, Int), Nil, Nil),
    booking: folio.Endpoint(Request, Nil, Refusal),
    notice: folio.Endpoint(String, Int, Nil),
    counts: data.Table(String, Int),
    reservations: data.Groups(String, String, Int),
  )
}

type Change {
  New(Request)
  Renew(Request)
  Vacate
}

fn request() -> codec.Codec(Request) {
  let fields = codec.pair(codec.text, codec.pair(codec.text, codec.text))
  codec.Codec(
    "request-v1",
    fn(c: Request) {
      let verb = case c {
        Hold(..) -> "hold"
        Release(..) -> "release"
      }
      fields.encode(#(verb, #(c.room, c.guest)))
    },
    fn(s) {
      use #(verb, #(room, guest)) <- result.try(fields.decode(s))
      case verb {
        "hold" -> Ok(Hold(room, guest))
        "release" -> Ok(Release(room, guest))
        _ -> Error(Nil)
      }
    },
  )
}

fn refusal() -> codec.Codec(Refusal) {
  codec.Codec(
    "refusal-v1",
    fn(r) {
      case r {
        Closed -> "closed"
        Busy -> "busy"
        Absent -> "absent"
      }
    },
    fn(s) {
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
pub fn app(name: String) -> App {
  holding(name, 10)
}

/// Holds expire `hold` ticks after the turn: milliseconds on PostgreSQL,
/// where the database stamps each turn.
pub fn holding(name: String, hold: Int) -> App {
  let ctx = folio.rooted(name, codec.text)
  let space = folio.space(ctx)
  let rooms = data.table(space, "rooms", codec.text, codec.integer)
  let reservations =
    data.groups(space, "holds", codec.text, codec.text, codec.integer)
  let counts = data.table(space, "notices", codec.text, codec.integer)
  let room =
    folio.at(
      ctx,
      "door",
      fn(c: #(String, Int)) { c.0 },
      codec.pair(codec.text, codec.integer),
      codec.unit,
      codec.unit,
    )
  let booking =
    folio.under(
      ctx,
      "booking",
      codec.text,
      fn(c: Request) { #(c.room, c.guest) },
      request(),
      codec.unit,
      refusal(),
    )
  let notice =
    folio.apart(
      ctx,
      "notice",
      codec.text,
      fn(guest) { guest },
      codec.text,
      codec.integer,
      codec.unit,
    )
  let configure =
    folio.single(
      room,
      fn(c) { data.get(rooms, c.0) },
      initial: 0,
      rule: folio.rule(
        fn(_, _, c: #(String, Int), _) { folio.Accept(Nil, c.1) },
        fn(_, status) { status },
        fn(_, _, _) { [] },
      ),
    )
  let notify =
    folio.single(
      notice,
      fn(g) { data.get(counts, g) },
      initial: 0,
      rule: folio.rule(
        fn(n, _, _, _) { folio.Accept(n + 1, 1) },
        fn(n, d) { n + d },
        fn(_, _, _) { [] },
      ),
    )
  let handle =
    folio.machine(
      booking,
      load: fn(c) {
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
      rule: folio.rule(
        decide,
        fn(_, change) { change != Vacate },
        fn(_, change, now) {
          case change {
            Vacate -> [folio.disarm("expires")]
            New(c) -> [
              folio.send(notice, c.guest),
              expiry(booking, c, now + hold),
            ]
            Renew(c) -> [expiry(booking, c, now + hold)]
          }
        },
      ),
      persist: fn(bundle, live, _) {
        case live {
          True -> [data.put(bundle.0, 1)]
          False -> [data.remove(bundle.0)]
        }
      },
    )
  let assert Ok(program) =
    folio.build(
      ctx,
      [data.define(rooms), data.grouped(reservations), data.define(counts)],
      [handle, notify, configure],
    )
  App(program, room, booking, notice, counts, reservations)
}

fn expiry(
  ep: folio.Endpoint(Request, Nil, Refusal),
  request: Request,
  due: Int,
) -> folio.Effect {
  folio.arm("expires", due, ep, Release(request.room, request.guest))
}

fn decide(
  mine: Bool,
  facts: #(Bool, Bool),
  cmd: Request,
  _now: Int,
) -> folio.Decision(Change, Nil, Refusal) {
  case cmd, mine, facts {
    Release(..), True, _ -> folio.Accept(Nil, Vacate)
    Release(..), False, _ -> folio.Refuse(Absent)
    Hold(..), _, #(False, _) -> folio.Refuse(Closed)
    Hold(..), True, _ -> folio.Owe(Renew(cmd))
    Hold(..), False, #(_, True) -> folio.Refuse(Busy)
    Hold(..), False, _ -> folio.Owe(New(cmd))
  }
}
