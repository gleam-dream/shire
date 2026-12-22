//// Runs in `scripts/migrations` and in `adoption`, once the installation that
//// `scripts/owed_seed.gleam` made on release 125af44 is adopted: what that
//// release owed is open here, and this one settles it.

import folio/runtime.{Accepted, Owed, Settled}
import gleam/erlang/process
import gleam/io
import gleam/option.{Some}
import installed
import owing.{Approve, Open}
import pog

pub fn main() -> Nil {
  run(installed.connect("postgres", pog.pool_size(_, 4)))
}

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  let app = owing.office(owing.case_postgres(), owing.rule)
  installed.release(pool, "office", 1, [
    owing.case_table,
    "INSERT INTO office.cases SELECT item, value FROM office.status",
    "DROP TABLE office.status",
  ])
  let s = runtime.checked(installed.open(app.definition, pool))
  let submit = fn(id, command) {
    let assert Ok(#(_, outcome)) = runtime.submit(s, id, app.cases, command)
    outcome
  }
  let assert Owed = submit("owed", Open("old", 10))
  let assert Ok(Some(runtime.Open)) = runtime.settlement(s, "owed", app.cases)
  let assert Accepted("approved") = submit("yes", Approve("old"))
  let assert Ok(Some(Settled(Ok("approved")))) =
    runtime.settlement(s, "owed", app.cases)
  let assert Owed = submit("owed", Open("old", 10))
  io.println("This engine settled what 125af44 owed")
}
