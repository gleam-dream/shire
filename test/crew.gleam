//// A shared fixture for a rule over many rows: a shift takes no more people
//// than its capacity. On PostgreSQL the shift's row counts its people, so a
//// turn decides from one row, and a `CHECK` stands behind the rule. In memory
//// the port counts them.

import folio/codec
import folio/context
import folio/port.{type Failure, type Memory, type Port, type Postgres}
import folio/workflow.{type Address, Accept, Refuse}
import gleam/dict.{type Dict}
import gleam/dynamic/decode as d
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/set.{type Set}
import gleam/string
import pog

/// A shift and a capacity.
pub type Open =
  #(String, Int)

/// A shift and a person.
pub type Place =
  #(String, String)

/// A person, the shift they leave and the one they join.
pub type Move =
  #(String, #(String, String))

/// A shift's capacity and how many people it has.
pub type Shift {
  Shift(cap: Int, taken: Int)
}

pub type Crew(mode) {
  Crew(
    definition: context.Definition(mode),
    /// Open a shift, or change its capacity.
    open: Address(Open, Nil, String),
    /// Put a person on a shift. Each person is an instance of their own.
    join: Address(Place, Nil, String),
    /// Take a person off a shift.
    leave: Address(Place, Nil, String),
    /// Move a person between two shifts: an apart workflow keyed by the
    /// person, writing rows under two roots.
    move: Address(Move, Nil, String),
    /// Ask for a join later, through queued work.
    invite: Address(Place, Nil, String),
    /// What an accepted join sends.
    note: Address(Place, Nil, String),
  )
}

pub type Ports(mode) {
  Ports(
    /// The state is the capacity; the fact is how many people are on.
    open: Port(mode, Open, Option(Int), Int, Int),
    /// The state is whether the person is on the shift.
    join: Port(mode, Place, Bool, Option(Shift), Nil),
    leave: Port(mode, Place, Bool, Nil, Nil),
    /// The state is whether the person is on each shift; the fact is the
    /// shift they join.
    move: Port(mode, Move, #(Bool, Bool), Option(Shift), Nil),
    nothing: Port(mode, Place, Nil, Nil, Nil),
  )
}

fn quiet(_, _) {
  []
}

/// Whether one more person fits.
fn room(shift: Option(Shift)) -> Result(Nil, String) {
  case shift {
    None -> Error("no shift")
    Some(Shift(cap:, taken:)) if taken >= cap -> Error("full")
    Some(_) -> Ok(Nil)
  }
}

pub fn new(ports: Ports(mode)) -> Crew(mode) {
  let ctx = context.rooted("crew", codec.text) |> context.revision(1)
  let place = codec.pair(codec.text, codec.text)
  let #(ctx, open) =
    workflow.at(
      ctx,
      "open",
      key: fn(c: Open) { c.0 },
      command: codec.pair(codec.text, codec.integer),
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, join) =
    workflow.under(
      ctx,
      "join",
      part: codec.text,
      key: fn(c) { c },
      command: place,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, leave) =
    workflow.under(
      ctx,
      "leave",
      part: codec.text,
      key: fn(c) { c },
      command: place,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, move) =
    workflow.apart(
      ctx,
      "move",
      identity: codec.text,
      key: fn(c: Move) { c.0 },
      command: codec.pair(codec.text, place),
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, invite) =
    workflow.apart(
      ctx,
      "invite",
      identity: place,
      key: fn(c) { c },
      command: place,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, note) =
    workflow.apart(
      ctx,
      "note",
      identity: codec.text,
      key: fn(c: Place) { c.0 },
      command: place,
      answer: codec.unit,
      refusal: codec.text,
    )
  let shift =
    codec.map(
      codec.pair(codec.integer, codec.integer),
      format: "shift",
      into: fn(shift: Shift) { #(shift.cap, shift.taken) },
      from: fn(pair: #(Int, Int)) { Ok(Shift(pair.0, pair.1)) },
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(workflow.define(
      open,
      port.recorded(
        ports.open,
        state: codec.option(codec.integer),
        facts: codec.integer,
      ),
      decide: fn(_, taken, c: Open, _) {
        case c.1 < 0, c.1 < taken {
          True, _ -> Refuse("capacity")
          _, True -> Refuse("staffed")
          _, _ -> Accept(Nil, c.1)
        }
      },
      evolve: fn(_, cap) { Some(cap) },
      react: quiet,
    ))
    |> context.workflow(workflow.define(
      join,
      port.recorded(
        ports.join,
        state: codec.boolean,
        facts: codec.option(shift),
      ),
      decide: fn(on, shift, _, _) {
        case on, room(shift) {
          True, _ -> Refuse("already on shift")
          _, Error(reason) -> Refuse(reason)
          _, Ok(Nil) -> Accept(Nil, Nil)
        }
      },
      evolve: fn(_, _) { True },
      // An effect a refusal never has.
      react: fn(_, _) { [workflow.send(note, #("joined", "yes"))] },
    ))
    |> context.workflow(workflow.define(
      leave,
      port.recorded(ports.leave, state: codec.boolean, facts: codec.unit),
      decide: fn(on, _, _, _) {
        case on {
          True -> Accept(Nil, Nil)
          False -> Refuse("not on shift")
        }
      },
      evolve: fn(_, _) { False },
      react: quiet,
    ))
    |> context.workflow(workflow.define(
      move,
      port.recorded(
        ports.move,
        state: codec.pair(codec.boolean, codec.boolean),
        facts: codec.option(shift),
      ),
      decide: fn(on, to, c: Move, _) {
        case c.1.0 == c.1.1, on, room(to) {
          True, _, _ -> Refuse("same shift")
          _, #(False, _), _ -> Refuse("not on shift")
          _, #(_, True), _ -> Refuse("already on shift")
          _, _, Error(reason) -> Refuse(reason)
          _, _, Ok(Nil) -> Accept(Nil, Nil)
        }
      },
      evolve: fn(_, _) { #(False, True) },
      react: quiet,
    ))
    |> context.workflow(
      workflow.define(
        invite,
        ports.nothing,
        decide: fn(_, _, _, _) { Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, _) { [workflow.send(join, s.command)] },
      ),
    )
    |> context.workflow(workflow.define(
      note,
      ports.nothing,
      decide: fn(_, _, _, _) { Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: quiet,
    ))
    |> context.build
  Crew(definition:, open:, join:, leave:, move:, invite:, note:)
}

// --- memory ----------------------------------------------------------------

pub type Rota {
  Rota(caps: Dict(String, Int), on: Set(Place))
}

pub fn empty() -> Rota {
  Rota(dict.new(), set.new())
}

/// How many people a shift has.
pub fn staff(rota: Rota, shift: String) -> Int {
  set.filter(rota.on, fn(place) { place.0 == shift }) |> set.size
}

pub fn memory() -> Ports(Memory(Rota)) {
  let shift = fn(rota: Rota, id) {
    dict.get(rota.caps, id)
    |> result.map(Shift(_, staff(rota, id)))
    |> option.from_result
  }
  let on = fn(rota: Rota, place) { set.contains(rota.on, place) }
  Ports(
    open: port.memory(
      load: fn(rota: Rota, c: Open) {
        #(dict.get(rota.caps, c.0) |> option.from_result, staff(rota, c.0))
      },
      save: fn(rota, s) {
        Rota(..rota, caps: dict.insert(rota.caps, s.command.0, s.change))
      },
    ),
    join: port.memory(
      load: fn(rota, c: Place) { #(on(rota, c), shift(rota, c.0)) },
      save: fn(rota, s) { Rota(..rota, on: set.insert(rota.on, s.command)) },
    ),
    leave: port.memory(
      load: fn(rota, c: Place) { #(on(rota, c), Nil) },
      save: fn(rota, s) { Rota(..rota, on: set.delete(rota.on, s.command)) },
    ),
    move: port.memory(
      load: fn(rota, c: Move) {
        let #(person, #(from, to)) = c
        #(
          #(on(rota, #(from, person)), on(rota, #(to, person))),
          shift(rota, to),
        )
      },
      save: fn(rota, s) {
        let #(person, #(from, to)) = s.command
        let on =
          set.delete(rota.on, #(from, person)) |> set.insert(#(to, person))
        Rota(..rota, on:)
      },
    ),
    nothing: port.memory(load: fn(_, _) { #(Nil, Nil) }, save: fn(rota, _) {
      rota
    }),
  )
}

// --- PostgreSQL ------------------------------------------------------------

pub const tables = [
  "CREATE TABLE crew.shifts (
    id text PRIMARY KEY, cap bigint NOT NULL, taken bigint NOT NULL DEFAULT 0,
    CONSTRAINT within_capacity CHECK (taken >= 0 AND taken <= cap))",
  "CREATE TABLE crew.staff (
    shift text NOT NULL REFERENCES crew.shifts (id), person text NOT NULL,
    PRIMARY KEY (shift, person))",
]

/// The shifts whose counter differs from the people they have: none.
pub const audit =
  "SELECT count(*) FROM crew.shifts s WHERE taken <>
  (SELECT count(*) FROM crew.staff WHERE shift = s.id)"

fn shift(db: pog.Connection, id: String) -> Result(Option(Shift), Failure) {
  pog.query("SELECT cap, taken FROM crew.shifts WHERE id = $1")
  |> pog.parameter(pog.text(id))
  |> pog.returning({
    use cap <- d.field(0, d.int)
    use taken <- d.field(1, d.int)
    d.success(Shift(cap, taken))
  })
  |> pog.execute(db)
  |> port.optional
}

fn on(db: pog.Connection, place: Place) -> Result(Bool, Failure) {
  pog.query(
    "SELECT EXISTS (SELECT FROM crew.staff WHERE shift = $1 AND person = $2)",
  )
  |> pog.parameter(pog.text(place.0))
  |> pog.parameter(pog.text(place.1))
  |> pog.returning(d.at([0], d.bool))
  |> pog.execute(db)
  |> port.one
}

fn arrive(db: pog.Connection, place: Place) -> Result(Nil, Failure) {
  edit(db, "INSERT INTO crew.staff (shift, person) VALUES ($1, $2)", place)
}

fn depart(db: pog.Connection, place: Place) -> Result(Nil, Failure) {
  edit(db, "DELETE FROM crew.staff WHERE shift = $1 AND person = $2", place)
}

fn edit(db: pog.Connection, sql: String, place: Place) -> Result(Nil, Failure) {
  pog.query(sql)
  |> pog.parameter(pog.text(place.0))
  |> pog.parameter(pog.text(place.1))
  |> pog.execute(db)
  |> port.wrote(rows: 1)
}

fn count(db: pog.Connection, shift: String, by: Int) -> Result(Nil, Failure) {
  pog.query("UPDATE crew.shifts SET taken = taken + $2 WHERE id = $1")
  |> pog.parameter(pog.text(shift))
  |> pog.parameter(pog.int(by))
  |> pog.execute(db)
  |> port.wrote(rows: 1)
}

pub fn postgres() -> Ports(Postgres) {
  let join = fn(db, c: Place) {
    use on <- result.try(on(db, c))
    use shift <- result.map(shift(db, c.0))
    #(on, shift)
  }
  joining(join)
}

/// The same ports, but a join reads its shift without counting who is on.
/// Only the `CHECK` is left to keep the rule.
pub fn forgetful() -> Ports(Postgres) {
  joining(fn(db, c: Place) {
    use on <- result.try(on(db, c))
    use shift <- result.map(shift(db, c.0))
    #(on, option.map(shift, fn(shift) { Shift(..shift, taken: 0) }))
  })
}

fn joining(
  join: fn(pog.Connection, Place) -> Result(#(Bool, Option(Shift)), Failure),
) -> Ports(Postgres) {
  Ports(
    open: port.postgres(
      load: fn(db, c: Open) {
        use shift <- result.map(shift(db, c.0))
        case shift {
          Some(Shift(cap:, taken:)) -> #(Some(cap), taken)
          None -> #(None, 0)
        }
      },
      save: fn(db, s) {
        use cap <- result.try(port.bigint(s.change))
        pog.query(
          "INSERT INTO crew.shifts (id, cap) VALUES ($1, $2) ON CONFLICT (id) DO UPDATE SET cap = excluded.cap",
        )
        |> pog.parameter(pog.text(s.command.0))
        |> pog.parameter(pog.int(cap))
        |> pog.execute(db)
        |> port.wrote(rows: 1)
      },
    ),
    join: port.postgres(load: join, save: fn(db, s) {
      use Nil <- result.try(count(db, s.command.0, 1))
      arrive(db, s.command)
    }),
    leave: port.postgres(
      load: fn(db, c: Place) {
        use on <- result.map(on(db, c))
        #(on, Nil)
      },
      save: fn(db, s) {
        use Nil <- result.try(count(db, s.command.0, -1))
        depart(db, s.command)
      },
    ),
    move: port.postgres(
      load: fn(db, c: Move) {
        let #(person, #(from, to)) = c
        use leaving <- result.try(on(db, #(from, person)))
        use arriving <- result.try(on(db, #(to, person)))
        use to <- result.map(shift(db, to))
        #(#(leaving, arriving), to)
      },
      save: fn(db, s) {
        let #(person, #(from, to)) = s.command
        // The shifts in the order of their names: moves that cross would
        // otherwise each hold the row the other waits for.
        let #(first, second) = case string.compare(from, to) {
          order.Gt -> #(#(to, 1), #(from, -1))
          order.Lt | order.Eq -> #(#(from, -1), #(to, 1))
        }
        use Nil <- result.try(count(db, first.0, first.1))
        use Nil <- result.try(count(db, second.0, second.1))
        use Nil <- result.try(depart(db, #(from, person)))
        arrive(db, #(to, person))
      },
    ),
    nothing: port.postgres(load: fn(_, _) { Ok(#(Nil, Nil)) }, save: fn(_, _) {
      Ok(Nil)
    }),
  )
}
