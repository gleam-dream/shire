import bank
import booking
import folio
import folio/data
import folio/error
import gleam/io
import gleam/option.{None, Some}
import payout
import roster

pub fn main() -> Nil {
  roster.sweep()
  payout.memory()
  let ledger = bank.bank("payments")
  let _ = bank.scenario(folio.memory(ledger.program), ledger)
  io.println("Transfer and foreign key conformance passed in memory")
  let app = booking.app("rooms")
  let _ = scenario(folio.memory(app.program), app)
  io.println("Booking conformance passed in memory")
}

pub fn scenario(
  start: folio.Store(mode),
  app: booking.App,
) -> folio.Store(mode) {
  let reserve = booking.Hold("blue", "a")
  let assert Error(error.MissingGuard("rooms")) =
    folio.submit(start, "first", 0, app.booking, reserve)
  let assert Ok(#(s, folio.Accepted(Nil))) =
    folio.submit(start, "enable", 1, app.room, #("blue", 1))
  let assert Ok(#(s, folio.Owed)) =
    folio.submit(s, "first", 2, app.booking, reserve)
  let assert Ok(#(s, folio.Refused(booking.Busy))) =
    folio.submit(s, "other", 3, app.booking, booking.Hold("blue", "b"))
  let assert Ok([notice, old]) = folio.ready(s, 12, 10)
  let assert Error(error.TooEarly) = folio.deliver(s, old, 11)
  let assert Ok(#(s, _)) = folio.deliver(s, notice, 3)
  let assert Ok(#(s, _)) = folio.deliver(s, notice, 4)
  let assert Ok(#(s, folio.Owed)) =
    folio.submit(s, "renew", 4, app.booking, reserve)
  let assert Error(error.Obsolete) = folio.deliver(s, old, 12)
  let assert Ok([fresh]) = folio.ready(s, 14, 10)
  let assert Ok(#(s, _)) = folio.deliver(s, fresh, 14)
  let assert Ok([]) = folio.ready(s, 99, 10)
  let assert Ok(#(s, folio.Refused(booking.Busy))) =
    folio.submit(s, "other", 15, app.booking, booking.Hold("blue", "b"))
  let assert Ok(#(s, folio.Owed)) =
    folio.submit(s, "try_again", 16, app.booking, booking.Hold("blue", "b"))
  let assert Ok(#(s, folio.Accepted(Nil))) =
    folio.submit(s, "cancel", 17, app.booking, booking.Release("blue", "b"))
  let assert Ok([notice]) = folio.ready(s, 100, 10)
  let assert Ok(#(s, _)) = folio.deliver(s, notice, 100)
  let assert Ok([#("a", 1), #("b", 1)]) = folio.inspect(s, data.all(app.counts))
  let assert Ok(folio.Reproduced) = folio.replay(s, "first")
  let assert Ok(folio.Reproduced) = folio.replay(s, "other")
  let assert Ok(Some(_)) = folio.audit(s, "cancel")
  let assert Ok(None) = folio.audit(s, "not_sent")
  s
}
