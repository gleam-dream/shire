//// A fixture for replaying turns under changed rules. A level goes up to 10,
//// and an alias names an owner that exists; both write a note and publish
//// it. A test changes what `rules` returns between a turn and its replay, as
//// a redeployment with changed decision code would. Used by `replay_test` in
//// memory and by `replay_check` on PostgreSQL.

import folio/codec
import folio/context
import folio/port.{type Memory, type Port, type Postgres, type Step}
import folio/workflow.{type Address, type Outlet, Accept, Owe, Refuse}
import gleam/dict.{type Dict}
import gleam/dynamic/decode as d
import gleam/option.{type Option, Some}
import gleam/result
import gleam/set.{type Set}
import pog

/// A trace that 125af44 wrote for a turn of a table mapping, which Folio had
/// then: a breach of an invariant that the engine checked. No port can replay
/// it.
pub const breach_before =
  "{\"reads\":[{\"table\":\"levels\",\"group\":\"\",\"key\":\"a\",\"guard\":false,\"rows\":[]}],\"writes\":[],\"effects\":[],\"invariants\":[{\"table\":\"levels\",\"group\":\"\",\"key\":\"a\",\"guard\":false,\"rows\":[[\"a\",\"11\"]]}]}"

pub type Rules {
  Rules(
    /// The level that `set` gives. Above 10 it is refused.
    level: Int,
    /// Why it is refused.
    reason: String,
    /// What an accepted turn sends and publishes.
    note: String,
    /// Owe the answer instead of giving it.
    owes: Bool,
    /// Whether an alias needs an owner that exists.
    strict: Bool,
  )
}

pub const first = Rules(11, "cap", "n", False, True)

/// An alias and its owner.
pub type Alias =
  #(String, String)

pub type Capped(mode) {
  Capped(
    definition: context.Definition(mode),
    /// Set a key's level.
    set: Address(String, Nil, String),
    /// Point an alias at an owner.
    alias: Address(Alias, Nil, String),
    /// Record an owner an alias can name.
    own: Address(String, Nil, String),
    /// Where both publish their note.
    out: Outlet(String),
  )
}

pub type Ports(mode) {
  Ports(
    set: Port(mode, String, Option(Int), Nil, Rules),
    /// The state is the alias's owner; the fact is whether the owner that the
    /// command names exists.
    alias: Port(mode, Alias, Option(String), Bool, #(String, Rules)),
    own: Port(mode, String, Bool, Nil, Nil),
    note: Port(mode, String, Nil, Nil, Nil),
  )
}

fn gives(rules: Rules, change: d) -> workflow.Decision(Nil, d, String) {
  case rules.owes {
    True -> Owe(change)
    False -> Accept(Nil, change)
  }
}

pub fn new(ports: Ports(mode), rules: fn() -> Rules) -> Capped(mode) {
  let ctx = context.rooted("replays", codec.text) |> context.revision(1)
  let #(ctx, set) =
    workflow.at(
      ctx,
      "set",
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, alias) =
    workflow.apart(
      ctx,
      "alias",
      identity: codec.text,
      key: fn(c: Alias) { c.0 },
      command: codec.pair(codec.text, codec.text),
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, own) =
    workflow.apart(
      ctx,
      "own",
      identity: codec.text,
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, note) =
    workflow.apart(
      ctx,
      "note",
      identity: codec.text,
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, out) = workflow.outlet(ctx, "out", codec.text)
  let tells = fn(rules: Rules) {
    [workflow.send(note, rules.note), workflow.publish(out, rules.note)]
  }
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        set,
        port.recorded(
          ports.set,
          state: codec.option(codec.integer),
          facts: codec.unit,
        ),
        decide: fn(_, _, _, _) {
          let rules = rules()
          case rules.level > 10 {
            True -> Refuse(rules.reason)
            False -> gives(rules, rules)
          }
        },
        evolve: fn(_, rules: Rules) { Some(rules.level) },
        react: fn(_, rules, _) { tells(rules) },
      ),
    )
    |> context.workflow(
      workflow.define(
        alias,
        port.recorded(
          ports.alias,
          state: codec.option(codec.text),
          facts: codec.boolean,
        ),
        decide: fn(_, owned, c: Alias, _) {
          let rules = rules()
          case owned || !rules.strict {
            True -> gives(rules, #(c.1, rules))
            False -> Refuse("no owner")
          }
        },
        evolve: fn(_, change: #(String, Rules)) { Some(change.0) },
        react: fn(_, change: #(String, Rules), _) { tells(change.1) },
      ),
    )
    |> context.workflow(
      workflow.define(
        own,
        ports.own,
        decide: fn(_, _, _, _) { Accept(Nil, Nil) },
        evolve: fn(_, _) { True },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.workflow(
      workflow.define(
        note,
        ports.note,
        decide: fn(_, _, _, _) { Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.build
  Capped(definition:, set:, alias:, own:, out:)
}

// --- memory ----------------------------------------------------------------

pub type Kept {
  Kept(
    levels: Dict(String, Int),
    aliases: Dict(String, String),
    owners: Set(String),
  )
}

pub fn none() -> Kept {
  Kept(dict.new(), dict.new(), set.new())
}

pub fn memory() -> Ports(Memory(Kept)) {
  Ports(
    set: port.memory(
      load: fn(kept: Kept, k) {
        #(dict.get(kept.levels, k) |> option.from_result, Nil)
      },
      save: fn(kept, s: Step(String, Option(Int), Rules)) {
        let levels = dict.insert(kept.levels, s.command, s.change.level)
        Kept(..kept, levels:)
      },
    ),
    alias: port.memory(
      load: fn(kept: Kept, c: Alias) {
        #(
          dict.get(kept.aliases, c.0) |> option.from_result,
          set.contains(kept.owners, c.1),
        )
      },
      save: fn(kept, s) {
        let aliases = dict.insert(kept.aliases, s.command.0, s.command.1)
        Kept(..kept, aliases:)
      },
    ),
    own: port.memory(
      load: fn(kept: Kept, k) { #(set.contains(kept.owners, k), Nil) },
      save: fn(kept, s) {
        Kept(..kept, owners: set.insert(kept.owners, s.command))
      },
    ),
    note: port.memory(load: fn(_, _) { #(Nil, Nil) }, save: fn(kept, _) { kept }),
  )
}

// --- PostgreSQL ------------------------------------------------------------

pub const tables = [
  "CREATE TABLE replays.levels (id text PRIMARY KEY, level bigint NOT NULL)",
  "CREATE TABLE replays.owners (id text PRIMARY KEY)",
  "CREATE TABLE replays.aliases (id text PRIMARY KEY,
    owner text NOT NULL CONSTRAINT alias_owner REFERENCES replays.owners (id))",
]

fn exists(db: pog.Connection, owner: String) -> Result(Bool, port.Failure) {
  pog.query("SELECT EXISTS (SELECT FROM replays.owners WHERE id = $1)")
  |> pog.parameter(pog.text(owner))
  |> pog.returning(d.at([0], d.bool))
  |> pog.execute(db)
  |> port.one
}

pub fn postgres() -> Ports(Postgres) {
  Ports(
    set: port.postgres(
      load: fn(db, k) {
        use level <- result.map(port.optional(
          pog.query("SELECT level FROM replays.levels WHERE id = $1")
          |> pog.parameter(pog.text(k))
          |> pog.returning(d.at([0], d.int))
          |> pog.execute(db),
        ))
        #(level, Nil)
      },
      save: fn(db, s: Step(String, Option(Int), Rules)) {
        use level <- result.try(port.bigint(s.change.level))
        pog.query(
          "INSERT INTO replays.levels (id, level) VALUES ($1, $2) ON CONFLICT (id) DO UPDATE SET level = excluded.level",
        )
        |> pog.parameter(pog.text(s.command))
        |> pog.parameter(pog.int(level))
        |> pog.execute(db)
        |> port.wrote(rows: 1)
      },
    ),
    alias: port.postgres(
      load: fn(db, c: Alias) {
        use owner <- result.try(port.optional(
          pog.query("SELECT owner FROM replays.aliases WHERE id = $1")
          |> pog.parameter(pog.text(c.0))
          |> pog.returning(d.at([0], d.string))
          |> pog.execute(db),
        ))
        use owned <- result.map(exists(db, c.1))
        #(owner, owned)
      },
      save: fn(db, s) {
        pog.query(
          "INSERT INTO replays.aliases (id, owner) VALUES ($1, $2) ON CONFLICT (id) DO UPDATE SET owner = excluded.owner",
        )
        |> pog.parameter(pog.text(s.command.0))
        |> pog.parameter(pog.text(s.command.1))
        |> pog.execute(db)
        |> port.wrote(rows: 1)
      },
    ),
    own: port.postgres(
      load: fn(db, k) {
        use owned <- result.map(exists(db, k))
        #(owned, Nil)
      },
      save: fn(db, s) {
        pog.query("INSERT INTO replays.owners (id) VALUES ($1)")
        |> pog.parameter(pog.text(s.command))
        |> pog.execute(db)
        |> port.wrote(rows: 1)
      },
    ),
    note: port.postgres(load: fn(_, _) { Ok(#(Nil, Nil)) }, save: fn(_, _) {
      Ok(Nil)
    }),
  )
}
