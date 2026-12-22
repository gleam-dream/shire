//// A context of two workflows over ports, on either backend: `add`
//// changes an account's tally unless the shared rules are frozen, and `note`
//// counts a note and sends an `add`. An addition of 10 arms another of 1 on
//// the same account.

import folio/codec
import folio/context
import folio/port.{
  type Db, type Memory, type Port, type Postgres, type Reading, type Writing,
}
import folio/runtime.{Accepted, Refused}
import folio/workflow.{type Address}
import gleam/dict.{type Dict}
import gleam/dynamic/decode as d
import gleam/list
import gleam/option
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import pog

/// An account and an amount.
pub type Add =
  #(String, Int)

/// The state is the account's tally; the fact is whether the rules are
/// frozen.
pub type AddPort(mode) =
  Port(mode, Add, Int, Bool, Int)

/// The state is how often the note was made.
pub type NotePort(mode) =
  Port(mode, String, Int, Nil, Nil)

pub type Ported(mode) {
  Ported(
    definition: context.Definition(mode),
    add: Address(Add, Int, String),
    note: Address(String, Nil, Nil),
  )
}

/// What a redeployment may change: a bonus in the answer, the armed work's
/// delay, and a drift in the evolved tally.
pub type Rules {
  Rules(bonus: Int, delay: Int, drift: Int)
}

pub const plain = Rules(0, 0, 0)

pub fn new(
  revision: Int,
  port: AddPort(mode),
  notes: NotePort(mode),
  rules: fn() -> Rules,
) -> Ported(mode) {
  let ctx = context.new("ported") |> context.revision(revision)
  let #(ctx, add) =
    workflow.apart(
      ctx,
      "add",
      identity: codec.text,
      key: fn(c: Add) { c.0 },
      command: codec.pair(codec.text, codec.integer),
      answer: codec.integer,
      refusal: codec.text,
    )
  let #(ctx, note) =
    workflow.apart(
      ctx,
      "note",
      identity: codec.text,
      key: fn(c) { c },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, more) = workflow.deadline(ctx, "more", of: add, to: add)
  let adding =
    workflow.define(
      add,
      port,
      decide: fn(tally, frozen, c: Add, _) {
        case frozen, c.1 {
          True, _ -> workflow.Refuse("frozen")
          _, 0 -> workflow.Refuse("nothing")
          _, n -> workflow.Accept(tally + n + rules().bonus, n)
        }
      },
      evolve: fn(tally, n) { tally + n + rules().drift },
      react: fn(s, now) {
        case s.change {
          10 -> [
            workflow.arm(
              more,
              #("a", 1),
              due: timestamp.add(now, duration.milliseconds(rules().delay)),
            ),
          ]
          _ -> []
        }
      },
    )
  let noting =
    workflow.define(
      note,
      notes,
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(n, _) { n + 1 },
      react: fn(s, _) { [workflow.send(add, #(s.command, 1))] },
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(adding)
    |> context.workflow(noting)
    |> context.build
  Ported(definition, add, note)
}

pub fn recorded(port: AddPort(mode)) -> AddPort(mode) {
  port.recorded(port, state: codec.integer, facts: codec.boolean)
}

// --- memory ----------------------------------------------------------------

pub type Tallies {
  Tallies(counts: Dict(String, Int), notes: Dict(String, Int), frozen: Bool)
}

pub fn none() -> Tallies {
  Tallies(dict.new(), dict.new(), False)
}

pub fn memory() -> AddPort(Memory(Tallies)) {
  port.memory(
    load: fn(all: Tallies, c: Add) {
      #(dict.get(all.counts, c.0) |> result.unwrap(0), all.frozen)
    },
    save: fn(all, s) {
      Tallies(..all, counts: dict.insert(all.counts, s.command.0, s.after))
    },
  )
}

pub fn memory_notes() -> NotePort(Memory(Tallies)) {
  port.memory(
    load: fn(all: Tallies, c) {
      #(dict.get(all.notes, c) |> result.unwrap(0), Nil)
    },
    save: fn(all, s) {
      Tallies(..all, notes: dict.insert(all.notes, s.command, s.after))
    },
  )
}

// --- PostgreSQL ------------------------------------------------------------

/// The application's own tables.
pub const tables = [
  "CREATE TABLE ported.tallies (
    id text COLLATE \"C\" PRIMARY KEY,
    n bigint NOT NULL CONSTRAINT tally_kept CHECK (n >= 0))",
  "CREATE TABLE ported.marks (
    tally text NOT NULL CONSTRAINT mark_tally
      REFERENCES ported.tallies (id) DEFERRABLE INITIALLY DEFERRED)",
  "CREATE TABLE ported.freezes (at text PRIMARY KEY)",
  "CREATE TABLE ported.notes (id text PRIMARY KEY, n bigint NOT NULL)",
]

pub fn load(db: Db(Reading), c: Add) -> Result(#(Int, Bool), port.Failure) {
  use tally <- result.try(
    port.optional(db, fn(db) {
      pog.query("SELECT n FROM ported.tallies WHERE id = $1")
      |> pog.parameter(pog.text(c.0))
      |> pog.returning(d.at([0], d.int))
      |> pog.execute(db)
    }),
  )
  use freezes <- result.map(
    port.rows(db, fn(db) {
      pog.query("SELECT at FROM ported.freezes")
      |> pog.returning(d.at([0], d.string))
      |> pog.execute(db)
    }),
  )
  #(option.unwrap(tally, 0), !list.is_empty(freezes))
}

/// Set a tally.
pub fn put(id: String, n: Int) -> port.Query(Nil) {
  fn(db) {
    pog.query(
      "INSERT INTO ported.tallies (id, n) VALUES ($1, $2) ON CONFLICT (id) DO UPDATE SET n = excluded.n",
    )
    |> pog.parameter(pog.text(id))
    |> pog.parameter(pog.int(n))
    |> pog.execute(db)
  }
}

pub fn save(
  db: Db(Writing),
  s: port.Step(Add, Int, Int),
) -> Result(Nil, port.Failure) {
  port.wrote(db, put(s.command.0, s.after), rows: 1)
}

pub fn postgres() -> AddPort(Postgres) {
  port.postgres(load:, save:)
}

pub fn postgres_notes() -> NotePort(Postgres) {
  port.postgres(
    load: fn(db, c) {
      use n <- result.map(
        port.optional(db, fn(db) {
          pog.query("SELECT n FROM ported.notes WHERE id = $1")
          |> pog.parameter(pog.text(c))
          |> pog.returning(d.at([0], d.int))
          |> pog.execute(db)
        }),
      )
      #(option.unwrap(n, 0), Nil)
    },
    save: fn(db, s) {
      use db <- port.wrote(db, rows: 1)
      pog.query(
        "INSERT INTO ported.notes (id, n) VALUES ($1, $2) ON CONFLICT (id) DO UPDATE SET n = excluded.n",
      )
      |> pog.parameter(pog.text(s.command))
      |> pog.parameter(pog.int(s.after))
      |> pog.execute(db)
    },
  )
}

// --- scenarios for both backends -------------------------------------------

@external(erlang, "folio_test_ffi", "raises")
pub fn raises(work: fn() -> a) -> Bool

/// Turns of both workflows in one definition, an armed follow-up and a
/// duplicate. The store is checked, so each save must load again.
pub fn scenario(
  start: runtime.Store(m),
  app: Ported(m),
  ready: fn(runtime.Store(m), Int) -> List(runtime.Ticket),
) -> runtime.Store(m) {
  let s = runtime.checked(start)
  let assert Ok(#(s, Accepted(5))) =
    runtime.submit(s, "five", app.add, #("a", 5))
  let assert Ok(#(s, Refused("nothing"))) =
    runtime.submit(s, "zero", app.add, #("a", 0))
  let assert Ok(#(s, Accepted(15))) =
    runtime.submit(s, "ten", app.add, #("a", 10))
  let assert [more] = ready(s, 1)
  let assert Ok(#(s, runtime.Recorded("add", Accepted("16")))) =
    runtime.deliver(s, more)
  // A redelivery answers from the receipt.
  let assert Ok(#(s, runtime.Recorded("add", Accepted("16")))) =
    runtime.deliver(s, more)
  // The effect of one workflow is a turn of the other.
  let assert Ok(#(s, Accepted(Nil))) = runtime.submit(s, "note", app.note, "b")
  let assert [sent] = ready(s, 1)
  let assert Ok(#(s, runtime.Recorded("add", Accepted("1")))) =
    runtime.deliver(s, sent)
  let assert Ok(#(s, Accepted(5))) =
    runtime.submit(s, "five", app.add, #("a", 5))
  let assert Ok([]) = runtime.ready(s, 1)
  s
}

/// Turns of a recorded port reproduce under their own rules and diverge
/// under others, in their answer, in their effects alone and in their
/// evolved state alone. `use_rules` changes the rules the store decides by.
pub fn replays(
  s: runtime.Store(m),
  app: Ported(m),
  use_rules: fn(Rules) -> Nil,
) -> runtime.Store(m) {
  use_rules(plain)
  let assert Ok(#(s, Accepted(5))) =
    runtime.submit(s, "five", app.add, #("r", 5))
  let assert Ok(#(s, Accepted(15))) =
    runtime.submit(s, "ten", app.add, #("r", 10))
  let assert Ok(#(s, Refused("nothing"))) =
    runtime.submit(s, "zero", app.add, #("r", 0))
  // Later turns change the live tally; replay reads the recorded one.
  let assert Ok(#(s, Accepted(16))) =
    runtime.submit(s, "one", app.add, #("r", 1))
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "five")
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "ten")
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "zero")
  use_rules(Rules(..plain, bonus: 1))
  let assert Ok(runtime.Diverged) = runtime.replay(s, "five")
  // A refusal has no answer or effects to change.
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "zero")
  use_rules(Rules(..plain, delay: 1))
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "five")
  let assert Ok(runtime.Diverged) = runtime.replay(s, "ten")
  use_rules(Rules(..plain, drift: 1))
  let assert Ok(runtime.Diverged) = runtime.replay(s, "five")
  use_rules(plain)
  let assert Ok(runtime.NotRecorded) = runtime.replay(s, "never")
  s
}
