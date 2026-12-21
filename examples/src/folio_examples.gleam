import bank
import booking
import folio
import folio/data
import folio/error
import gleam/io
import gleam/option.{None, Some}
import payout
import roster
import timing

pub fn main() -> Nil {
  roster.sweep()
  payout.memory()
  let ledger = bank.bank("payments")
  let _ = bank.scenario(folio.memory(ledger.program), ledger)
  io.println("Transfer and foreign key conformance passed in memory")
  let app = booking.app("rooms")
  let _ = scenario(folio.memory(app.program), app, timing.memory())
  too_early(app)
  io.println("Booking conformance passed in memory")
}

/// The booking on any store. `clock` reaches each logical time: memory
/// moves its clock, PostgreSQL waits for its own clock to pass the deadline.
pub fn scenario(
  start: folio.Store(mode),
  app: booking.App,
  clock: timing.Clock(mode),
) -> folio.Store(mode) {
  let reserve = booking.Hold("blue", "a")
  let assert Error(error.MissingGuard("rooms")) =
    folio.submit(start, "first", app.booking, reserve)
  let start = clock.set(start, 1)
  let assert Ok(#(s, folio.Accepted(Nil))) =
    folio.submit(start, "enable", app.room, #("blue", 1))
  let s = clock.set(s, 2)
  let assert Ok(#(s, folio.Owed)) =
    folio.submit(s, "first", app.booking, reserve)
  let s = clock.set(s, 3)
  let assert Ok(#(s, folio.Refused(booking.Busy))) =
    folio.submit(s, "other", app.booking, booking.Hold("blue", "b"))
  // The notice is due at once, the hold expires ten ticks after the turn.
  let s = clock.set(s, 12)
  let assert [notice, old] = clock.ready(s, 2, 10)
  let assert Ok(#(s, _)) = folio.deliver(s, notice)
  let assert Ok(#(s, _)) = folio.deliver(s, notice)
  let assert Ok(#(s, folio.Owed)) =
    folio.submit(s, "renew", app.booking, reserve)
  let assert Error(error.Obsolete) = folio.deliver(s, old)
  let s = clock.set(s, 22)
  let assert [fresh] = clock.ready(s, 1, 10)
  let assert Ok(#(s, _)) = folio.deliver(s, fresh)
  let s = clock.set(s, 99)
  let assert Ok([]) = folio.ready(s, 10)
  let assert Ok(#(s, folio.Refused(booking.Busy))) =
    folio.submit(s, "other", app.booking, booking.Hold("blue", "b"))
  let assert Ok(#(s, folio.Owed)) =
    folio.submit(s, "try_again", app.booking, booking.Hold("blue", "b"))
  let assert Ok(#(s, folio.Accepted(Nil))) =
    folio.submit(s, "cancel", app.booking, booking.Release("blue", "b"))
  let s = clock.set(s, 100)
  let assert Ok([notice]) = folio.ready(s, 10)
  let assert Ok(#(s, _)) = folio.deliver(s, notice)
  let assert Ok([#("a", 1), #("b", 1)]) = folio.inspect(s, data.all(app.counts))
  let assert Ok(folio.Reproduced) = folio.replay(s, "first")
  let assert Ok(folio.Reproduced) = folio.replay(s, "other")
  let assert Ok(Some(_)) = folio.audit(s, "cancel")
  let assert Ok(None) = folio.audit(s, "not_sent")
  s
}

/// Delivering before the due time is refused. Only memory can hold a
/// ticket before its due time: take it from a later snapshot.
pub fn too_early(app: booking.App) -> Nil {
  let s = timing.at(folio.memory(app.program), 1)
  let assert Ok(#(s, _)) = folio.submit(s, "enable", app.room, #("blue", 1))
  let s = timing.at(s, 2)
  let assert Ok(#(s, folio.Owed)) =
    folio.submit(s, "first", app.booking, booking.Hold("blue", "a"))
  let assert Ok([_, expiry]) = folio.ready(timing.at(s, 12), 10)
  let assert Error(error.TooEarly) = folio.deliver(timing.at(s, 11), expiry)
  let assert Ok(#(_, folio.Delivered("booking", folio.Accepted(_)))) =
    folio.deliver(timing.at(s, 12), expiry)
  Nil
}
