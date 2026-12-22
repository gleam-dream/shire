//// The bank, installed by its migration files, under an application role
//// with the least grants; then a release that only adds, beside running old
//// code. A release that raises the revision, and its down, are in
//// `upgrade_safety`.

import bank
import check
import folio/codec
import folio/context
import folio/error.{type Fault}
import folio/port.{type Postgres}
import folio/runtime
import folio/workflow.{type Address}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/result
import installed
import pog
import releases
import timing

type Name =
  process.Name(pog.Message)

pub fn main() -> Nil {
  let admin = check.connect()
  let db = pog.named_connection(admin)
  let assert Ok(app) = bank.new(bank.postgres())
  // The cluster's first database has no bank.
  let assert Error(error.SchemaChanged) =
    runtime.open(app.program, check.database("postgres"))
  releases.execute(db, "CREATE ROLE bank_app LOGIN")
  list.each(grants, grant(db, _))
  let role = application()
  additive(db, role, app)
  engine(db, role, app)
  least(admin, role, app)
}

/// The application role's own pool.
fn application() -> Name {
  let name = process.new_name("bank_app")
  let assert Ok(actor.Started(_, _)) =
    pog.default_config(name)
    |> pog.host(check.socket())
    |> pog.user("bank_app")
    |> pog.database(check.own_database())
    |> pog.pool_size(6)
    |> pog.start
  name
}

// --- the role --------------------------------------------------------------

/// A privilege, and what it is on.
type Grant =
  #(String, String)

const grants = [
  #("USAGE", "SCHEMA bank"),
  #("SELECT", "bank.folio_engine_4"),
  #("SELECT", "bank.folio_revision_1"),
  #("SELECT", "bank.folio_erased"),
  #("SELECT", "bank.folio_journal"),
  #("INSERT", "bank.folio_journal"),
  #("SELECT", "bank.folio_instances"),
  #("INSERT", "bank.folio_instances"),
  #("UPDATE", "bank.folio_instances"),
  #("SELECT", "bank.folio_deployment"),
  #("INSERT", "bank.folio_deployment"),
  #("SELECT", "bank.folio_formats"),
  #("INSERT", "bank.folio_formats"),
  #("UPDATE", "bank.folio_formats"),
  #("SELECT", "bank.folio_pending"),
  #("INSERT", "bank.folio_pending"),
  #("UPDATE", "bank.folio_pending"),
  #("DELETE", "bank.folio_pending"),
  #("SELECT", "bank.accounts"),
  #("INSERT", "bank.accounts"),
  #("UPDATE", "bank.accounts"),
  #("SELECT", "bank.aliases"),
  #("INSERT", "bank.aliases"),
]

/// What the additive release's own table needs.
const added = [
  #("SELECT", "bank.statements"),
  #("INSERT", "bank.statements"),
  #("UPDATE", "bank.statements"),
]

fn grant(db: pog.Connection, grant: Grant) -> Nil {
  releases.execute(
    db,
    "GRANT " <> grant.0 <> " ON " <> grant.1 <> " TO bank_app",
  )
}

/// With every grant the whole bank is served, and without any one of them it
/// is not.
fn least(admin: Name, role: Name, app: bank.Bank(Postgres)) -> Nil {
  let db = pog.named_connection(admin)
  installed.emptied(admin, "bank")
  let assert Ok(Nil) = served(db, role, app, "all")
  list.append(grants, added)
  |> list.index_map(fn(needed, i) {
    releases.execute(
      db,
      "REVOKE " <> needed.0 <> " ON " <> needed.1 <> " FROM bank_app",
    )
    let answer = served(db, role, app, "without-" <> int.to_string(i))
    let assert True = answer == Error(error.Storage("42501"))
      as { needed.0 <> " ON " <> needed.1 }
    grant(db, needed)
  })
  let assert Ok(Nil) = served(db, role, app, "again")
  let assert Ok(runtime.Comparison([], decided)) =
    runtime.compare(app.program, role, turns: 1000)
  let assert True = decided > 0
  io.println(
    "The bank opened, served, delivered and compared under a role with 25 grants, and not without any one of them",
  )
}

/// Everything the application does, once: open both releases for the first
/// time, credit, move, name an account, and write its statement.
fn served(
  db: pog.Connection,
  role: Name,
  app: bank.Bank(Postgres),
  pass: String,
) -> Result(Nil, Fault) {
  releases.execute(db, "DELETE FROM bank.folio_formats")
  let id = fn(step) { step <> "-" <> pass }
  use s <- result.try(runtime.open(app.program, role))
  use _ <- result.try(runtime.submit(s, id("a"), app.credit, #("a", 10)))
  use _ <- result.try(
    runtime.submit(s, id("move"), app.move, #("a", #("b", 1))),
  )
  use _ <- result.try(runtime.submit(s, id("name"), app.assign, #(pass, "a")))
  let next = statements()
  use s <- result.try(runtime.open(next.program, role))
  use _ <- result.try(runtime.submit(s, id("close"), next.close, "a"))
  use due <- result.try(runtime.ready(s, 10))
  use _ <- result.try(list.try_each(due, runtime.deliver(s, _)))
  // The comparison needs no other right: it reads the pending work and the
  // receipts of the application's workflows.
  use _ <- result.try(runtime.compare(app.program, role, turns: 100))
  case runtime.resume(s, "work:none") {
    Error(error.Obsolete) -> Ok(Nil)
    other -> other
  }
}

// --- a release that only adds ----------------------------------------------

type Statements {
  Statements(
    program: context.Definition(Postgres),
    close: Address(String, Int, String),
  )
}

/// What the next release adds to the bank, at the same revision. `close`
/// queues the account's statement, and `write` keeps it. The release also
/// has the workflows of `bank.new`; `open` compares only what a definition
/// declares, so these stand alone here. Its table is created in this module,
/// where Squirrel cannot see it, so the queries are written out.
fn statements() -> Statements {
  let ctx = context.new("bank") |> context.revision(1)
  let #(ctx, close) =
    workflow.apart(
      ctx,
      "close",
      identity: codec.text,
      key: fn(id) { id },
      command: codec.text,
      answer: codec.integer,
      refusal: codec.text,
    )
  let #(ctx, write) =
    workflow.apart(
      ctx,
      "write",
      identity: codec.text,
      key: fn(c: #(String, Int)) { c.0 },
      command: codec.pair(codec.text, codec.integer),
      answer: codec.unit,
      refusal: codec.unit,
    )
  let number = fn(db, query, id) {
    use db <- port.optional(db)
    pog.query(query)
    |> pog.parameter(pog.text(id))
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(db)
  }
  let closing =
    workflow.define(
      close,
      port.postgres(
        load: fn(db, id) {
          use balance <- result.map(number(
            db,
            "SELECT balance FROM bank.accounts WHERE id = $1",
            id,
          ))
          #(Nil, balance)
        },
        save: fn(_, _) { Ok(Nil) },
      ),
      decide: fn(_, balance, _, _) {
        case balance {
          Some(balance) -> workflow.Accept(balance, balance)
          None -> workflow.Refuse("unknown account")
        }
      },
      evolve: fn(_, _) { Nil },
      react: fn(s, _) { [workflow.send(write, #(s.command, s.change))] },
    )
  let writing =
    workflow.define(
      write,
      port.postgres(
        load: fn(db, c: #(String, Int)) {
          use balance <- result.map(number(
            db,
            "SELECT balance FROM bank.statements WHERE account = $1",
            c.0,
          ))
          #(balance, Nil)
        },
        save: fn(db, s) {
          let #(id, balance) = s.command
          use db <- port.wrote(db, rows: 1)
          pog.query(
            "INSERT INTO bank.statements (account, balance) VALUES ($1, $2)
             ON CONFLICT (account) DO UPDATE SET balance = excluded.balance",
          )
          |> pog.parameter(pog.text(id))
          |> pog.parameter(pog.int(balance))
          |> pog.execute(db)
        },
      ),
      decide: fn(_, _, c: #(String, Int), _) { workflow.Accept(Nil, c.1) },
      evolve: fn(_, balance) { Some(balance) },
      react: fn(_, _) { [] },
    )
  let assert Ok(program) =
    ctx
    |> context.workflow(closing)
    |> context.workflow(writing)
    |> context.build
  Statements(program, close)
}

/// The old code keeps its open handle, opens again, and leaves the new
/// workflows' work alone. The new code keeps a ticket across the migration.
fn additive(db: pog.Connection, role: Name, app: bank.Bank(Postgres)) -> Nil {
  let assert Ok(old) = runtime.open(app.program, role)
  let assert Ok(#(_, runtime.Accepted(100))) =
    runtime.submit(old, "credit", app.credit, #("a", 100))
  // `open` does not know the application's tables. A release started before
  // its migration fails at the first turn that needs one, and loses nothing.
  let next = statements()
  let assert Ok(new) = runtime.open(next.program, role)
  let assert Ok(#(_, runtime.Accepted(100))) =
    runtime.submit(new, "close", next.close, "a")
  let assert [ticket] = timing.ready(new, 1, 10)
  let assert Error(error.Storage("42P01")) = runtime.deliver(new, ticket)
  releases.execute(
    db,
    "CREATE TABLE bank.statements (
      account text PRIMARY KEY REFERENCES bank.accounts (id),
      balance bigint NOT NULL)",
  )
  list.each(added, grant(db, _))
  // The old handle, and the old code started again, serve what they declare
  // and never fetch the new workflow's work, which their backlog counts.
  let assert Ok(older) = runtime.open(app.program, role)
  list.each([#("held", old), #("fresh", older)], fn(handle) {
    let assert Ok(#(_, runtime.Accepted(_))) =
      runtime.submit(handle.1, handle.0, app.move, #("a", #("b", 10)))
    let assert Ok([]) = runtime.ready(handle.1, 10)
    let assert Ok(runtime.Backlog(pending: 1, due: 1, paused: 0, oldest_due: _)) =
      runtime.backlog(handle.1)
  })
  let assert Ok(#(_, runtime.Recorded("write", runtime.Accepted(_)))) =
    runtime.deliver(new, ticket)
  let assert 100 =
    releases.number(db, "SELECT balance FROM bank.statements WHERE account='a'")
  let assert Ok(runtime.Reproduced) = runtime.replay(old, "held")
  let assert Ok(#(_, runtime.Accepted(80))) =
    runtime.submit(new, "after", next.close, "a")
  io.println(
    "An additive migration left the old code's handles serving, and the new code delivered the ticket it had kept",
  )
}

// --- a newer engine --------------------------------------------------------

/// A newer engine fences every handle built for this one, and the fenced
/// message ID stays unused.
fn engine(db: pog.Connection, role: Name, app: bank.Bank(Postgres)) -> Nil {
  let assert Ok(s) = runtime.open(app.program, role)
  releases.execute(
    db,
    "ALTER VIEW bank.folio_engine_4 RENAME TO folio_engine_5",
  )
  let assert Error(error.SchemaChanged) =
    runtime.submit(s, "fenced", app.credit, #("c", 1))
  let assert Error(error.SchemaChanged) = runtime.ready(s, 10)
  let assert Error(error.SchemaChanged) = runtime.open(app.program, role)
  releases.execute(
    db,
    "ALTER VIEW bank.folio_engine_5 RENAME TO folio_engine_4",
  )
  let assert Ok(#(_, runtime.Accepted(2))) =
    runtime.submit(s, "fenced", app.credit, #("c", 2))
  io.println("A newer engine fenced open handles without consuming message IDs")
}
