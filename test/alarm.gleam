//// A shared fixture for delivery outcomes: setting an alarm arms a ring ten
//// ticks later, and the ring accepts with a count or refuses a muted key.
//// Its ports are written for both backends.

import folio/codec
import folio/context
import folio/port.{type Memory, type Port, type Postgres}
import folio/workflow.{type Address}
import gleam/dict.{type Dict}
import gleam/dynamic/decode as d
import gleam/list
import gleam/option
import gleam/result
import gleam/set.{type Set}
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import pog

pub const muted = "muted"

pub type Alarm(mode) {
  Alarm(
    definition: context.Definition(mode),
    /// Arm a ring for the key, due ten ticks after the turn.
    set: Address(String, Nil, String),
    /// Count a ring, or refuse it for a key that starts with `quiet`.
    ring: Address(String, Int, String),
  )
}

pub type Ports(mode) {
  Ports(
    /// Whether the alarm was ever set.
    set: Port(mode, String, Bool, Nil, Nil),
    /// How often it rang.
    ring: Port(mode, String, Int, Nil, Int),
  )
}

pub fn new(
  name: String,
  ports: Ports(mode),
) -> Result(Alarm(mode), context.Problem) {
  let ctx = context.rooted(name, codec.text) |> context.revision(1)
  let #(ctx, set) =
    workflow.at(
      ctx,
      "set",
      command: codec.text,
      key: fn(k) { k },
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, ring) =
    workflow.at(
      ctx,
      "ring",
      command: codec.text,
      key: fn(k) { k },
      answer: codec.integer,
      refusal: codec.text,
    )
  let #(ctx, later) = workflow.deadline(ctx, "ring", of: set, to: ring)
  let arming =
    workflow.define(
      set,
      ports.set,
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { True },
      react: fn(s, t) {
        [
          workflow.arm(
            later,
            s.command,
            due: timestamp.add(t, duration.milliseconds(10)),
          ),
        ]
      },
    )
  let ringing =
    workflow.define(
      ring,
      ports.ring,
      decide: fn(n, _, k, _) {
        case string.starts_with(k, "quiet") {
          True -> workflow.Refuse(muted)
          False -> workflow.Accept(n + 1, 1)
        }
      },
      evolve: fn(n, d) { n + d },
      react: fn(_, _) { [] },
    )
  let builder =
    ctx
    |> context.workflow(arming)
    |> context.workflow(ringing)
  use definition <- result.map(context.build(builder))
  Alarm(definition, set, ring)
}

pub type Clock {
  Clock(armed: Set(String), rings: Dict(String, Int))
}

pub fn silent() -> Clock {
  Clock(set.new(), dict.new())
}

pub fn memory() -> Ports(Memory(Clock)) {
  Ports(
    set: port.memory(
      load: fn(clock: Clock, k) { #(set.contains(clock.armed, k), Nil) },
      save: fn(clock, s) {
        Clock(..clock, armed: set.insert(clock.armed, s.command))
      },
    ),
    ring: port.memory(
      load: fn(clock: Clock, k) {
        #(dict.get(clock.rings, k) |> result.unwrap(0), Nil)
      },
      save: fn(clock, s) {
        Clock(..clock, rings: dict.insert(clock.rings, s.command, s.after))
      },
    ),
  )
}

/// The tables of the first release, in the schema `name`.
pub fn tables(name: String) -> List(String) {
  [
    "CREATE TABLE " <> name <> ".alarms (id text PRIMARY KEY)",
    "CREATE TABLE " <> name <> ".counts (
      id text PRIMARY KEY, rings bigint NOT NULL CHECK (rings > 0))",
  ]
}

/// The first release over an adopted installation, which kept both states as
/// text: copy them and drop the old tables.
pub fn release(name: String) -> List(String) {
  list.append(tables(name), [
    "INSERT INTO "
      <> name
      <> ".alarms SELECT item FROM "
      <> name
      <> ".armed WHERE value = 'true'",
    "INSERT INTO "
      <> name
      <> ".counts SELECT item, value::bigint FROM "
      <> name
      <> ".rings",
    "DROP TABLE " <> name <> ".armed, " <> name <> ".rings",
  ])
}

pub fn postgres(name: String) -> Ports(Postgres) {
  Ports(
    set: port.postgres(
      load: fn(db, k) {
        use found <- result.map(
          port.one(db, fn(db) {
            pog.query(
              "SELECT EXISTS (SELECT FROM " <> name <> ".alarms WHERE id = $1)",
            )
            |> pog.parameter(pog.text(k))
            |> pog.returning(d.at([0], d.bool))
            |> pog.execute(db)
          }),
        )
        #(found, Nil)
      },
      save: fn(db, s) {
        case s.before {
          True -> Ok(Nil)
          False ->
            port.wrote(
              db,
              fn(db) {
                pog.query("INSERT INTO " <> name <> ".alarms (id) VALUES ($1)")
                |> pog.parameter(pog.text(s.command))
                |> pog.execute(db)
              },
              rows: 1,
            )
        }
      },
    ),
    ring: port.postgres(
      load: fn(db, k) {
        use rings <- result.map(
          port.optional(db, fn(db) {
            pog.query("SELECT rings FROM " <> name <> ".counts WHERE id = $1")
            |> pog.parameter(pog.text(k))
            |> pog.returning(d.at([0], d.int))
            |> pog.execute(db)
          }),
        )
        #(option.unwrap(rings, 0), Nil)
      },
      save: fn(db, s) {
        use db <- port.wrote(db, rows: 1)
        pog.query("INSERT INTO " <> name <> ".counts (id, rings) VALUES ($1, $2)
            ON CONFLICT (id) DO UPDATE SET rings = excluded.rings")
        |> pog.parameter(pog.text(s.command))
        |> pog.parameter(pog.int(s.after))
        |> pog.execute(db)
      },
    ),
  )
}
