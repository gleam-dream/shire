import bank
import booking
import folio/error
import folio/port
import folio/runtime
import gleam/dict
import gleam/io
import gleam/option.{None, Some}
import payout
import roster
import timing

pub fn main() -> Nil {
  roster.sweep()
  payout.memory()
  let assert Ok(ledger) = bank.new(bank.memory())
  let _ =
    bank.scenario(
      runtime.memory(ledger.program, bank.no_books()),
      ledger,
      runtime.data,
    )
  io.println("Transfer and alias conformance passed in memory")
  let app = booking.app(booking.memory())
  let _ =
    scenario(
      runtime.memory(app.program, booking.no_rooms()),
      app,
      timing.memory(),
      runtime.data,
    )
  too_early(app)
  io.println("Booking conformance passed in memory")
}

/// The booking on any store. `clock` reaches each logical time: memory
/// moves its clock, PostgreSQL waits for its own clock to pass the deadline.
/// `hotel` reads what the store's backend holds. The store is checked: each
/// save must load again as the evolved state.
pub fn scenario(
  start: runtime.Store(mode),
  app: booking.App(mode),
  clock: timing.Clock(mode),
  hotel: fn(runtime.Store(mode)) -> booking.Hotel,
) -> runtime.Store(mode) {
  let start = runtime.checked(start)
  let reserve = booking.Hold("blue", "a")
  let assert Ok(#(start, runtime.Refused(booking.Unknown))) =
    runtime.submit(start, "early", app.booking, reserve)
  let assert True = hotel(start) == booking.no_rooms()
  let start = clock.set(start, 1)
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(start, "enable", app.room, #("blue", True))
  let s = clock.set(s, 2)
  let assert Ok(#(s, runtime.Owed)) =
    runtime.submit(s, "first", app.booking, reserve)
  let s = clock.set(s, 3)
  let assert Ok(#(s, runtime.Refused(booking.Busy))) =
    runtime.submit(s, "other", app.booking, booking.Hold("blue", "b"))
  // The notice is due at once, the hold expires ten ticks after the turn.
  let s = clock.set(s, 12)
  let assert [notice, old] = clock.ready(s, 2, 10)
  let assert Ok(#(s, _)) = runtime.deliver(s, notice)
  let assert Ok(#(s, _)) = runtime.deliver(s, notice)
  let assert Ok(#(s, runtime.Owed)) =
    runtime.submit(s, "renew", app.booking, reserve)
  let assert Error(error.Obsolete) = runtime.deliver(s, old)
  let s = clock.set(s, 22)
  let assert [fresh] = clock.ready(s, 1, 10)
  let assert Ok(#(s, _)) = runtime.deliver(s, fresh)
  let s = clock.set(s, 99)
  let assert Ok([]) = runtime.ready(s, 10)
  let assert Ok(#(s, runtime.Refused(booking.Busy))) =
    runtime.submit(s, "other", app.booking, booking.Hold("blue", "b"))
  let assert Ok(#(s, runtime.Owed)) =
    runtime.submit(s, "try_again", app.booking, booking.Hold("blue", "b"))
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "cancel", app.booking, booking.Release("blue", "b"))
  let s = clock.set(s, 100)
  let assert Ok([notice]) = runtime.ready(s, 10)
  let assert Ok(#(s, _)) = runtime.deliver(s, notice)
  // The second hold, taken at 99, would have expired at 109: the cancel
  // disarmed it. PostgreSQL checks its total backlog after the scenario.
  let s = clock.set(s, 110)
  let assert Ok([]) = runtime.ready(s, 10)
  let assert True =
    hotel(s)
    == booking.Hotel(
      rooms: dict.from_list([#("blue", True)]),
      holds: dict.new(),
      notices: dict.from_list([#("a", 1), #("b", 1)]),
    )
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "first")
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "other")
  let assert Ok(Some(_)) = runtime.audit(s, "cancel")
  let assert Ok(None) = runtime.audit(s, "not_sent")
  s
}

/// Delivering before the due time is refused. Only memory can hold a
/// ticket before its due time: take it from a later snapshot.
pub fn too_early(app: booking.App(port.Memory(booking.Hotel))) -> Nil {
  let s = timing.at(runtime.memory(app.program, booking.no_rooms()), 1)
  let assert Ok(#(s, _)) =
    runtime.submit(s, "enable", app.room, #("blue", True))
  let s = timing.at(s, 2)
  let assert Ok(#(s, runtime.Owed)) =
    runtime.submit(s, "first", app.booking, booking.Hold("blue", "a"))
  let assert Ok([_, expiry]) = runtime.ready(timing.at(s, 12), 10)
  let assert Error(error.TooEarly) = runtime.deliver(timing.at(s, 11), expiry)
  let assert Ok(#(_, runtime.Recorded("booking", runtime.Accepted(_)))) =
    runtime.deliver(timing.at(s, 12), expiry)
  Nil
}
