import bank
import billing
import booking
import faults
import folio
import folio_examples
import gleam/erlang/process
import gleam/io
import gleam/otp/actor
import links
import payout
import pog
import stress
import timing

@external(erlang, "check_ffi", "socket")
pub fn socket() -> String

pub fn connect() -> process.Name(pog.Message) {
  database("postgres")
}

pub fn database(database: String) -> process.Name(pog.Message) {
  let assert True = socket() != ""
  let name = process.new_name("folio_tests")
  let assert Ok(actor.Started(_, _)) =
    pog.default_config(name)
    |> pog.user("folio_test")
    |> pog.database(database)
    |> pog.host(socket())
    |> pog.port(5432)
    |> pog.pool_size(16)
    |> pog.start
  name
}

pub fn main() -> Nil {
  let pool = connect()
  stress.restarted(pool)
  stress.run(pool)
  faults.run(pool)
  let docs = billing.app("billing_docs")
  let assert Ok(doc_store) = folio.postgres(docs.documents, pool)
  let _ = billing.scenario(doc_store, docs)
  let b = billing.app("billing")
  let assert Ok(db) = folio.postgres(b.program, pool)
  let db = billing.scenario(db, b)
  let reference = billing.scenario(folio.memory(b.program), b)
  let assert True =
    timing.untimed(folio.audit(db, "first"))
    == timing.untimed(folio.audit(reference, "first"))
  let assert True =
    timing.untimed(folio.audit(db, "payment"))
    == timing.untimed(folio.audit(reference, "payment"))
  let again = billing.app("billing")
  let assert Ok(db) = folio.postgres(again.program, pool)
  let assert Ok(folio.Reproduced) = folio.replay(db, "payment")
  io.println(
    "PostgreSQL billing mapped columns, snapshots and replay matched after reopen",
  )
  links.check(pool)
  io.println("Deferred links and delivery refusals matched on both stores")
  payout.postgres(pool)
  io.println(
    "Two contexts recovered a lost acknowledgement without repeating the payout",
  )
  let app = booking.app("conference")
  let assert Ok(pg) = folio.postgres(app.program, pool)
  let actual = folio_examples.scenario(pg, app, timing.database())
  let reference =
    folio_examples.scenario(folio.memory(app.program), app, timing.memory())
  // PostgreSQL stamps its own time; the audits match relative to it.
  let assert True =
    timing.untimed(folio.audit(actual, "first"))
    == timing.untimed(folio.audit(reference, "first"))
  let assert True =
    timing.untimed(folio.audit(actual, "other"))
    == timing.untimed(folio.audit(reference, "other"))
  let accounts = bank.bank("accounts")
  let assert Ok(pg) = folio.postgres(accounts.program, pool)
  let actual = bank.scenario(pg, accounts)
  let reference = bank.scenario(folio.memory(accounts.program), accounts)
  let assert True =
    timing.untimed(folio.audit(actual, "debit"))
    == timing.untimed(folio.audit(reference, "debit"))
  io.println(
    "Booking and transfer passed on PostgreSQL and matched memory audit traces",
  )
}
