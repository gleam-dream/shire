//// What the engine and its two backends say to each other.

import folio/error.{type Fault}
import gleam/option.{type Option}
import gleam/string

pub type Envelope {
  Envelope(target: String, body: String)
}

pub type Dispatch {
  Dispatch(id: String, owner: String, command: Envelope, source: Option(Work))
}

pub type Work {
  Work(id: String, due: Int, message: Envelope, slot: Option(String))
}

pub type Action {
  Queue(Work)
  Cancel(String)
}

pub type Reply {
  Yes(String)
  Later
  No(String)
  BrokenReference(String)
  /// A context invariant, by name, failed on the turn's post-write image.
  Breached(String)
}

/// `receipt` gives the turn already recorded for this dispatch, or claims the
/// instance for a new one. `data` is what a port is given: the turn's own
/// connection, or the application's value in memory. `now` is the turn's time
/// as the backend's clock gives it: PostgreSQL stamps it in the transaction;
/// memory uses the store's explicit clock.
pub type Session(mode) {
  Session(
    data: mode,
    receipt: fn() -> Result(Option(Saved), Fault),
    take: fn(Work) -> Result(Nil, Fault),
    now: Int,
  )
}

pub type Attempt(mode) {
  Replay(Saved)
  /// The receipt to write, the outgoing work, and the session's data after
  /// the port's save.
  Commit(receipt: Saved, actions: List(Action), data: mode)
}

pub type Run(mode) =
  fn(Session(mode)) -> Result(Attempt(mode), Fault)

/// `contracts` are the formats of each workflow, by its name.
pub type Schema {
  Schema(name: String, contracts: List(#(String, String)), revision: Int)
}

/// A receipt.
pub type Saved {
  Saved(
    id: String,
    owner: String,
    message: Envelope,
    time: Int,
    reply: Reply,
    trace: String,
  )
}

pub fn bounded(s: String) -> Bool {
  !string.contains(s, "\u{0000}") && string.code_unit_size(s) <= 512
}

pub fn time_ok(t: Int) -> Bool {
  t >= 0 && t <= 9_223_372_036_854_775_807
}
