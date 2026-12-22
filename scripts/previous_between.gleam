//// 0.1 at work on a journal that `large_journal.sql` has prepared and whose
//// `adopt` file is still to come: it answers an old ID, decides a new one and
//// finds that again. `scripts/migrations` runs it beside `previous.gleam`.

import folio
import gleam/erlang/process
import gleam/io
import gleam/otp/actor
import pog
import previous

@external(erlang, "folio_test_ffi", "socket")
fn socket() -> String

pub fn main() {
  let name = process.new_name("between")
  let assert Ok(actor.Started(_, _)) =
    pog.default_config(name)
    |> pog.host(socket())
    |> pog.user("folio_test")
    |> pog.database("large")
    |> pog.port(5432)
    |> pog.start
  let #(p, ep, _) = previous.definition()
  let assert Ok(db) = folio.postgres(p, name)
  let assert Ok(#(_, folio.Accepted(1))) =
    folio.submit(db, "start", 5, ep, #("x", 2))
  let assert Ok(#(_, folio.Accepted(1))) =
    folio.submit(db, "order-7", 6, ep, #("y", 0))
  let assert Ok(#(_, folio.Accepted(1))) =
    folio.submit(db, "order-7", 6, ep, #("y", 0))
  io.println(
    "0.1 served its journal between the operator's statements and the file",
  )
}
