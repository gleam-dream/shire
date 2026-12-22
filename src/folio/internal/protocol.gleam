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
  /// Settle what the turn's instance owes.
  Settle(Reply)
}

/// What a turn owed under the receipt `id`, and how it was settled.
pub type Obligation {
  Obligation(id: String, owner: String, settled: Option(Reply))
}

pub type Reply {
  Yes(String)
  Later
  No(String)
}

/// The ID of the work at this position of a turn's effects. Work for an outlet
/// leaves the context, so the deployment that sends it is part of the name:
/// `origin`. It is empty for work that stays.
@external(erlang, "folio_ffi", "child_id")
pub fn child_id(origin: String, parent: String, index: Int) -> String

/// `receipt` gives the turn already recorded for this dispatch, or claims the
/// instance for a new one. `data` is what a port is given: the turn's own
/// connection, or the application's value in memory. `now` is the turn's time
/// as the backend's clock gives it: PostgreSQL stamps it in the transaction;
/// memory uses the store's explicit clock. `origin` is the deployment's
/// identity.
///
/// `mark` comes before a save that may break a constraint the decision names,
/// and `undo` after one that did: nothing is saved then, and the turn goes on.
/// Where `undo` does not return, the turn runs again from the start.
pub type Session(mode) {
  Session(
    data: mode,
    receipt: fn() -> Result(Option(Saved), Fault),
    take: fn(Work) -> Result(Nil, Fault),
    mark: fn() -> Result(Nil, Fault),
    undo: fn() -> Result(Nil, Fault),
    now: Int,
    origin: String,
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

/// A receipt. `result` and `detail` are the reply as the journal keeps it.
pub type Saved {
  Saved(
    id: String,
    owner: String,
    message: Envelope,
    time: Int,
    result: String,
    detail: String,
    trace: String,
  )
}

pub fn receipt(
  id: String,
  owner: String,
  message: Envelope,
  time: Int,
  reply: Reply,
  trace: String,
) -> Saved {
  let #(result, detail) = written(reply)
  Saved(id, owner, message, time, result, detail, trace)
}

pub fn written(reply: Reply) -> #(String, String) {
  case reply {
    Yes(body) -> #("ok", body)
    Later -> #("owe", "")
    No(body) -> #("no", body)
  }
}

/// Older releases recorded results that no turn comes to any more:
/// `reference` with a table and `invariant` with a name.
pub fn reply(saved: Saved) -> Result(Reply, Fault) {
  read_reply(saved.result, saved.detail)
}

pub fn read_reply(result: String, detail: String) -> Result(Reply, Fault) {
  case result {
    "ok" -> Ok(Yes(detail))
    "owe" -> Ok(Later)
    "no" -> Ok(No(detail))
    other -> Error(error.Corrupt(other <> " " <> detail))
  }
}

pub fn bounded(s: String) -> Bool {
  !string.contains(s, "\u{0000}") && string.code_unit_size(s) <= 512
}

pub fn time_ok(t: Int) -> Bool {
  t >= 0 && t <= 9_223_372_036_854_775_807
}
