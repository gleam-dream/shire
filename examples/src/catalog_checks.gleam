//// `open` refuses a database whose Folio tables were changed by hand, while
//// extra indexes, other tables and any change to the application's own stay
//// accepted. Every case is a schema of its own, installed from Folio's file.

import check
import folio/codec
import folio/context
import folio/error
import folio/port.{type Postgres}
import folio/runtime
import folio/workflow
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/string
import pog
import releases
import timing

/// `count` sends itself one less, down to zero, and keeps nothing.
fn counter(
  schema: String,
) -> #(context.Definition(Postgres), workflow.Address(Int, Nil, Nil)) {
  let #(ctx, count) =
    context.new(schema)
    |> workflow.apart(
      "count",
      identity: codec.integer,
      command: codec.integer,
      key: fn(n) { n },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let counting =
    workflow.define(
      count,
      port.none(),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(s, _) {
        case s.command > 0 {
          True -> [workflow.send(count, s.command - 1)]
          False -> []
        }
      },
    )
  let assert Ok(definition) = ctx |> context.workflow(counting) |> context.build
  #(definition, count)
}

/// Install a schema, open it, and apply the changes. `$s` stands for its name.
fn changed(
  pool: process.Name(pog.Message),
  label: String,
  statements: List(String),
) -> #(context.Definition(Postgres), workflow.Address(Int, Nil, Nil)) {
  let db = pog.named_connection(pool)
  let schema = "catalog_" <> label
  releases.install(db, schema, ["CREATE TABLE $s.own (id text PRIMARY KEY)"])
  let app = counter(schema)
  let assert Ok(_) = runtime.open(app.0, pool)
  list.each(statements, fn(statement) {
    releases.execute(db, string.replace(statement, "$s", schema))
  })
  app
}

fn accepted(pool: process.Name(pog.Message)) -> Nil {
  let #(definition, count) =
    changed(pool, "accepted", [
      "CREATE INDEX pending_by_machine ON $s.folio_pending (machine,due)",
      "CREATE TABLE $s.operator_notes (id bigint PRIMARY KEY, note text UNIQUE)",
      // The application's own table: its type, a constraint and persistence.
      "ALTER TABLE $s.own ADD COLUMN n bigint NOT NULL DEFAULT 0 UNIQUE",
      "ALTER TABLE $s.own RENAME COLUMN id TO name",
      "ALTER TABLE $s.own SET UNLOGGED",
      // Its functions and operators, whatever their names.
      "CREATE FUNCTION $s.statement_timestamp(integer) RETURNS integer LANGUAGE sql AS 'SELECT 1'",
      "CREATE OPERATOR $s.= (LEFTARG=text,RIGHTARG=text,FUNCTION=pg_catalog.textne)",
    ])
  let assert Ok(s) = runtime.open(definition, pool)
  let assert Ok(#(_, runtime.Accepted(Nil))) = runtime.submit(s, "id", count, 1)
  let assert [ticket] = timing.ready(s, 1, 10)
  let assert Ok(_) = runtime.deliver(s, ticket)
  Nil
}

/// Each change made by hand, alone, that `open` refuses.
const refused = [
  // Columns
  #("renamed_column", [
    "ALTER TABLE $s.folio_pending RENAME COLUMN reason TO drift",
  ]),
  #("key_collation", [
    "ALTER TABLE $s.folio_pending ALTER COLUMN id TYPE text COLLATE \"POSIX\"",
  ]),
  #("identity", [
    "ALTER TABLE $s.folio_instances ALTER COLUMN revision ADD GENERATED ALWAYS AS IDENTITY",
  ]),
  #("extra_default", [
    "ALTER TABLE $s.folio_formats ALTER COLUMN shape SET DEFAULT '0'",
  ]),
  #("missing_default", [
    "ALTER TABLE $s.folio_pending ALTER COLUMN failures DROP DEFAULT",
  ]),
  #("changed_default", [
    "ALTER TABLE $s.folio_pending ALTER COLUMN available SET DEFAULT 5",
  ]),
  #("nullable", [
    "ALTER TABLE $s.folio_formats ALTER COLUMN shape DROP NOT NULL",
  ]),
  // The fence's names
  #("missing_engine", ["DROP VIEW $s.folio_engine_1"]),
  #("missing_revision", ["DROP VIEW $s.folio_revision_0"]),
  // Uniqueness
  #("extra_unique", ["CREATE UNIQUE INDEX ON $s.folio_pending (command)"]),
  #("dropped_unique", [
    "ALTER TABLE $s.folio_pending DROP CONSTRAINT folio_pending_slot_key",
  ]),
  #("nulls_not_distinct", [
    "ALTER TABLE $s.folio_pending DROP CONSTRAINT folio_pending_slot_key",
    "ALTER TABLE $s.folio_pending ADD CONSTRAINT folio_pending_slot_key UNIQUE NULLS NOT DISTINCT (slot)",
  ]),
  #("deferrable_unique", [
    "ALTER TABLE $s.folio_pending DROP CONSTRAINT folio_pending_slot_key",
    "ALTER TABLE $s.folio_pending ADD CONSTRAINT folio_pending_slot_key UNIQUE (slot) DEFERRABLE",
  ]),
  #("exclusion", [
    "ALTER TABLE $s.folio_pending ADD EXCLUDE USING btree (command WITH =)",
  ]),
  // Indexes the engine needs
  #("missing_ready", ["DROP INDEX $s.folio_ready"]),
  #("missing_trace_age", ["DROP INDEX $s.folio_trace_age"]),
  #("missing_erased", ["DROP TABLE $s.folio_erased"]),
  #("ready_opclass", [
    "DROP INDEX $s.folio_ready",
    "CREATE INDEX folio_ready ON $s.folio_pending (due,id text_pattern_ops)",
  ]),
  // The number in front of the journal's key. A receipt under another number is
  // not found, and its message would wait for one that is there.
  #("other_number", [
    "ALTER TABLE $s.folio_journal DROP CONSTRAINT folio_journal_pkey, DROP COLUMN shard",
    "ALTER TABLE $s.folio_journal ADD COLUMN shard smallint NOT NULL GENERATED ALWAYS AS (get_byte(sha256(decode(replace(id, '\\'::text, '\\\\'::text), 'escape'::text)), 1)) STORED",
    "ALTER TABLE $s.folio_journal ADD PRIMARY KEY (shard, id)",
  ]),
  #("written_number", [
    "ALTER TABLE $s.folio_journal DROP CONSTRAINT folio_journal_pkey, DROP COLUMN shard",
    "ALTER TABLE $s.folio_journal ADD COLUMN shard smallint NOT NULL DEFAULT 0",
    "ALTER TABLE $s.folio_journal ADD PRIMARY KEY (shard, id)",
  ]),
  #("no_number", [
    "ALTER TABLE $s.folio_journal DROP CONSTRAINT folio_journal_pkey, DROP COLUMN shard",
    "ALTER TABLE $s.folio_journal ADD PRIMARY KEY (id)",
  ]),
  #("key_without_number", [
    "ALTER TABLE $s.folio_journal DROP CONSTRAINT folio_journal_pkey",
    "ALTER TABLE $s.folio_journal ADD PRIMARY KEY (id)",
  ]),
  #("key_turned", [
    "ALTER TABLE $s.folio_journal DROP CONSTRAINT folio_journal_pkey",
    "ALTER TABLE $s.folio_journal ADD PRIMARY KEY (id, shard)",
  ]),
  // Durability and visibility
  #("unlogged", ["ALTER TABLE $s.folio_pending SET UNLOGGED"]),
  #("row_security", [
    "ALTER TABLE $s.folio_pending ENABLE ROW LEVEL SECURITY",
  ]),
  // The check of the claim's receipt at COMMIT
  #("missing_check", [
    "DROP TRIGGER folio_turn_recorded ON $s.folio_instances",
  ]),
  #("disabled_check", [
    "ALTER TABLE $s.folio_instances DISABLE TRIGGER folio_turn_recorded",
  ]),
  #("immediate_check", [
    "DROP TRIGGER folio_turn_recorded ON $s.folio_instances",
    "CREATE CONSTRAINT TRIGGER folio_turn_recorded AFTER INSERT OR UPDATE ON $s.folio_instances DEFERRABLE INITIALLY IMMEDIATE FOR EACH ROW EXECUTE FUNCTION $s.folio_recorded()",
  ]),
  #("check_on_insert", [
    "DROP TRIGGER folio_turn_recorded ON $s.folio_instances",
    "CREATE CONSTRAINT TRIGGER folio_turn_recorded AFTER INSERT ON $s.folio_instances DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION $s.folio_recorded()",
  ]),
  #("idle_check", [
    "CREATE OR REPLACE FUNCTION $s.folio_recorded() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NULL; END'",
  ]),
  #("fk_extra", [
    "ALTER TABLE $s.folio_pending ADD FOREIGN KEY (id) REFERENCES $s.folio_formats (workflow) DEFERRABLE INITIALLY DEFERRED",
  ]),
]

pub fn main() -> Nil {
  let pool = check.connect()
  accepted(pool)
  list.each(refused, fn(change) {
    let #(definition, _) = changed(pool, change.0, change.1)
    let answer = runtime.open(definition, pool)
    let assert Error(error.SchemaChanged) = answer as change.0
  })
  io.println(
    "Startup refused collation, default, identity, uniqueness, index, link and durability drift in Folio's tables, and accepted extra indexes and any change to the application's own",
  )
}
