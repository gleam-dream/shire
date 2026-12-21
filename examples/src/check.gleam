import bank
import billing
import booking
import folio/runtime
import folio_examples
import gleam/erlang/process
import gleam/io
import gleam/otp/actor
import installed
import links
import payout
import pog
import timing

@external(erlang, "check_ffi", "socket")
pub fn socket() -> String

/// The database this example runs in: its own copy of the examples'
/// template, which `example` in `scripts/cluster` makes and names.
@external(erlang, "check_ffi", "database")
pub fn own_database() -> String

pub fn connect() -> process.Name(pog.Message) {
  database(own_database())
}

pub fn database(database: String) -> process.Name(pog.Message) {
  let assert True = socket() != "" && database != ""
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
  installed.emptied(pool, "billing")
  let assert Ok(b) = billing.new(billing.postgres())
  let db = billing.scenario(installed.open(b.program, pool), b)
  let assert Ok(memory) = billing.new(billing.memory())
  let reference =
    billing.scenario(runtime.memory(memory.program, billing.no_books()), memory)
  let assert True = billing.stored(pool) == runtime.data(reference)
  let assert True =
    timing.untimed(runtime.audit(db, "first"))
    == timing.untimed(runtime.audit(reference, "first"))
  let assert True =
    timing.untimed(runtime.audit(db, "payment"))
    == timing.untimed(runtime.audit(reference, "payment"))
  let assert Ok(again) = billing.new(billing.postgres())
  let db = installed.open(again.program, pool)
  let assert Ok(runtime.Reproduced) = runtime.replay(db, "payment")
  io.println("PostgreSQL billing rows, audits and replay matched after reopen")
  billing.agreement(pool)
  billing.totals(pool)
  links.check(pool)
  io.println(
    "Links refused a missing owner and an owner's removal on both stores and under concurrency",
  )
  payout.postgres(pool)
  installed.emptied(pool, "bank")
  io.println(
    "Two contexts recovered a lost acknowledgement without repeating the payout",
  )
  let app = booking.app(booking.postgres())
  let actual =
    folio_examples.scenario(
      installed.open(app.program, pool),
      app,
      timing.database(),
      fn(_) { booking.stored(pool) },
    )
  // Nothing is left, due or future: the cancelled hold's expiry was
  // disarmed, not merely not yet due.
  let assert Ok(runtime.Backlog(pending: 0, ..)) = runtime.backlog(actual)
  let memory = booking.app(booking.memory())
  let reference =
    folio_examples.scenario(
      runtime.memory(memory.program, booking.no_rooms()),
      memory,
      timing.memory(),
      runtime.data,
    )
  // PostgreSQL stamps its own time; the audits match relative to it.
  let assert True =
    timing.untimed(runtime.audit(actual, "first"))
    == timing.untimed(runtime.audit(reference, "first"))
  let assert True =
    timing.untimed(runtime.audit(actual, "other"))
    == timing.untimed(runtime.audit(reference, "other"))
  let assert Ok(accounts) = bank.new(bank.postgres())
  let pg = installed.open(accounts.program, pool)
  let actual = bank.scenario(pg, accounts, fn(_) { bank.stored(pool) })
  let assert Ok(memory) = bank.new(bank.memory())
  let reference =
    bank.scenario(
      runtime.memory(memory.program, bank.no_books()),
      memory,
      runtime.data,
    )
  let assert True =
    timing.untimed(runtime.audit(actual, "debit"))
    == timing.untimed(runtime.audit(reference, "debit"))
  io.println(
    "Booking and transfer passed on PostgreSQL and matched memory audit traces",
  )
}
