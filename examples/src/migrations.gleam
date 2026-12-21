//// Migration races: many deployers at once, an older and a newer release
//// racing, and a migration that fails part way through its DDL.

import check
import folio/codec
import folio/context
import folio/error
import folio/runtime
import folio/storage
import folio/workflow
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/io
import gleam/list
import pog

// Release one declares counts. Release two adds an audit table and a
// workflow that writes it, without touching release one's contracts.
fn release(
  name: String,
  second: Bool,
) -> #(context.Definition(mode), workflow.Address(String, Int, Nil)) {
  let ctx = context.rooted(name, codec.text)
  let #(ctx, counts) = storage.table(ctx, "counts", codec.text, codec.integer)
  let #(ctx, bump) =
    workflow.at(
      ctx,
      "bump",
      key: fn(id) { id },
      command: codec.text,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let base =
    ctx
    |> context.workflow(
      workflow.define(
        bump,
        storage.value(counts, fn(id) { id }, 0),
        decide: fn(n, _, _, _) { workflow.Accept(n + 1, 1) },
        evolve: fn(n, d) { n + d },
        react: fn(_, _, _) { [] },
      ),
    )
  // Release two declares its table and workflow on a builder derived from
  // release one's.
  let #(later, audit) = storage.table(base, "audit", codec.text, codec.integer)
  let #(later, note) =
    workflow.at(
      later,
      "note",
      key: fn(id) { id },
      command: codec.text,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let builder = case second {
    False -> base
    True ->
      later
      |> context.workflow(
        workflow.define(
          note,
          storage.value(audit, fn(id) { id }, 0),
          decide: fn(n, _, _, _) { workflow.Accept(n + 1, 1) },
          evolve: fn(n, d) { n + d },
          react: fn(_, _, _) { [] },
        ),
      )
  }
  let assert Ok(definition) = context.build(builder)
  #(definition, bump)
}

fn scalar(pool: pog.Connection, statement: String) -> Int {
  let assert Ok(pog.Returned(_, [n])) =
    pog.query(statement)
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(pool)
  n
}

fn exec(pool: pog.Connection, statement: String) -> Nil {
  let assert Ok(_) = pog.execute(pog.query(statement), pool)
  Nil
}

fn together(jobs: List(fn() -> a)) -> List(a) {
  let reply = process.new_subject()
  list.each(jobs, fn(job) { process.spawn(fn() { process.send(reply, job()) }) })
  list.map(jobs, fn(_) {
    let assert Ok(result) = process.receive(reply, 60_000)
    result
  })
}

pub fn main() {
  let admin = check.connect()
  let pool = pog.named_connection(admin)

  // Twelve deployers apply the same release at once.
  let #(one, bump) = release("race_same", False)
  let results = together(list.repeat(fn() { runtime.migrate(one, admin) }, 12))
  let assert True = list.all(results, fn(r) { r == Ok(Nil) })
  let assert Ok(store) = runtime.open(one, admin)
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(store, "a", bump, "x")
  // One history row per resource: four engine rows, one table, one workflow.
  let assert 6 = scalar(pool, "SELECT count(*) FROM race_same.folio_versions")
  io.println("Twelve concurrent migrations of one release installed it once")

  // An older and a newer release race from an empty database, both ways.
  let #(older, _) = release("race_mixed", False)
  let #(newer, _) = release("race_mixed", True)
  let jobs =
    list.flatten(list.repeat(
      [
        fn() { runtime.migrate(older, admin) },
        fn() { runtime.migrate(newer, admin) },
      ],
      6,
    ))
  let results = together(jobs)
  let assert True = list.all(results, fn(r) { r == Ok(Nil) })
  let assert Ok(_) = runtime.open(older, admin)
  let assert Ok(_) = runtime.open(newer, admin)
  let assert 8 = scalar(pool, "SELECT count(*) FROM race_mixed.folio_versions")
  io.println(
    "Older and newer releases migrating together converged on the newer installation",
  )

  // Release two fails part way: its audit table name is already taken by
  // an unrelated table. Nothing of release two may remain.
  let #(one, bump) = release("halfway", False)
  let #(two, _) = release("halfway", True)
  let assert Ok(Nil) = runtime.migrate(one, admin)
  exec(pool, "CREATE TABLE halfway.audit (unrelated int)")
  let before = scalar(pool, "SELECT count(*) FROM halfway.folio_versions")
  let assert Error(_) = runtime.migrate(two, admin)
  let assert True =
    before == scalar(pool, "SELECT count(*) FROM halfway.folio_versions")
  let assert Error(error.SchemaChanged) = runtime.open(two, admin)
  let assert Ok(still) = runtime.open(one, admin)
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(still, "b", bump, "y")
  exec(pool, "DROP TABLE halfway.audit")
  let assert Ok(Nil) = runtime.migrate(two, admin)
  let assert Ok(_) = runtime.open(two, admin)
  let assert 1 =
    scalar(pool, "SELECT count(*) FROM halfway.counts WHERE item='y'")
  io.println(
    "A migration that failed in its DDL recorded nothing, the older release kept serving, and a retry completed it",
  )
}
