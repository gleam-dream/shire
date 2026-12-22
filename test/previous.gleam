//// Backward compatibility fixture: the contract of 0.1, the pinned
//// pre-production baseline, over ports of its own. The baseline declares the
//// same contract with its own API in `scripts/previous.gleam`, and
//// `scripts/previous_seed.gleam` seeds it; `adoption` serves what the
//// baseline wrote with these definitions.

import folio/codec
import folio/context
import folio/port.{type Postgres}
import folio/workflow.{type Address}
import gleam/dynamic/decode as d
import gleam/option.{Some}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import pog

/// The application's own table, filled from the baseline's text table.
pub const sums =
  "CREATE TABLE legacy.sums (id text PRIMARY KEY, sum bigint NOT NULL)"

pub const copy_sums =
  "INSERT INTO legacy.sums (id, sum) SELECT item, value::bigint FROM legacy.totals"

pub fn definition() -> #(
  context.Definition(Postgres),
  Address(#(String, Int), Int, String),
) {
  let ctx = context.rooted("legacy", codec.text) |> context.revision(1)
  let #(ctx, step) =
    workflow.at(
      ctx,
      "step",
      key: fn(c: #(String, Int)) { c.0 },
      command: codec.pair(codec.text, codec.integer),
      answer: codec.integer,
      refusal: codec.text,
    )
  let summing =
    port.postgres(
      load: fn(db, c: #(String, Int)) {
        use sum <- result.map(
          port.optional(db, fn(db) {
            pog.query("SELECT sum FROM legacy.sums WHERE id = $1")
            |> pog.parameter(pog.text(c.0))
            |> pog.returning(d.at([0], d.int))
            |> pog.execute(db)
          }),
        )
        #(option.unwrap(sum, 0), Nil)
      },
      save: fn(db, s) {
        use db <- port.wrote(db, rows: 1)
        pog.query(
          "INSERT INTO legacy.sums (id, sum) VALUES ($1, $2) ON CONFLICT (id) DO UPDATE SET sum = excluded.sum",
        )
        |> pog.parameter(pog.text(s.command.0))
        |> pog.parameter(pog.int(s.after))
        |> pog.execute(db)
      },
    )
  let #(ctx, next) = workflow.deadline(ctx, "next", of: step, to: step)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        step,
        port.recorded(summing, state: codec.integer, facts: codec.unit),
        decide: fn(n, _, c: #(String, Int), _) {
          case c.1 < 0 {
            True -> workflow.Refuse("negative")
            False -> workflow.Accept(n + 1, Nil)
          }
        },
        evolve: fn(n, _) { n + 1 },
        react: fn(s, t) {
          let c: #(String, Int) = s.command
          case c.1 {
            0 -> []
            _ -> [
              workflow.arm(
                next,
                #(c.0, c.1 - 1),
                due: timestamp.add(t, duration.milliseconds(1)),
              ),
            ]
          }
        },
      ),
    )
    |> context.build
  #(definition, step)
}

/// The trace the baseline recorded for its broken reference.
pub const broken_reference_trace =
  "{\"reads\":[{\"table\":\"aliases\",\"group\":\"\",\"key\":\"x\",\"guard\":false,\"rows\":[]}],\"writes\":[],\"effects\":[]}"

/// The release that replaces the baseline's two text tables. Their names
/// are free once the old ones are renamed.
pub const links = [
  "ALTER TABLE legacy_links.owners RENAME TO old_owners",
  "ALTER TABLE legacy_links.aliases RENAME TO old_aliases",
  "CREATE TABLE legacy_links.owners (id text PRIMARY KEY)",
  "CREATE TABLE legacy_links.aliases (id text PRIMARY KEY,
    owner text NOT NULL REFERENCES legacy_links.owners (id))",
  "INSERT INTO legacy_links.owners SELECT item FROM legacy_links.old_owners",
  "INSERT INTO legacy_links.aliases SELECT item, value FROM legacy_links.old_aliases",
  "DROP TABLE legacy_links.old_aliases, legacy_links.old_owners",
]

/// The baseline's second context, whose seeded turn broke a reference that
/// the engine checked. Now the owner is a fact, and the turn a refusal.
pub fn linked() -> #(
  context.Definition(Postgres),
  Address(#(String, String), Nil, String),
) {
  let ctx = context.rooted("legacy_links", codec.text) |> context.revision(1)
  let #(ctx, assign) =
    workflow.at(
      ctx,
      "assign",
      key: fn(c: #(String, String)) { c.0 },
      command: codec.pair(codec.text, codec.text),
      answer: codec.unit,
      refusal: codec.text,
    )
  let assigning =
    port.postgres(
      load: fn(db, c: #(String, String)) {
        use owner <- result.try(
          port.optional(db, fn(db) {
            pog.query("SELECT owner FROM legacy_links.aliases WHERE id = $1")
            |> pog.parameter(pog.text(c.0))
            |> pog.returning(d.at([0], d.string))
            |> pog.execute(db)
          }),
        )
        use exists <- result.map(
          port.one(db, fn(db) {
            pog.query(
              "SELECT EXISTS (SELECT FROM legacy_links.owners WHERE id = $1)",
            )
            |> pog.parameter(pog.text(c.1))
            |> pog.returning(d.at([0], d.bool))
            |> pog.execute(db)
          }),
        )
        #(owner, exists)
      },
      save: fn(db, s) {
        use db <- port.wrote(db, rows: 1)
        pog.query(
          "INSERT INTO legacy_links.aliases (id, owner) VALUES ($1, $2) ON CONFLICT (id) DO UPDATE SET owner = excluded.owner",
        )
        |> pog.parameter(pog.text(s.command.0))
        |> pog.parameter(pog.text(s.command.1))
        |> pog.execute(db)
      },
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        assign,
        port.recorded(
          assigning,
          state: codec.option(codec.text),
          facts: codec.boolean,
        ),
        decide: fn(_, exists, c: #(String, String), _) {
          case exists {
            True -> workflow.Accept(Nil, c.1)
            False -> workflow.Refuse("no owner")
          }
        },
        evolve: fn(_, owner) { Some(owner) },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  #(definition, assign)
}
