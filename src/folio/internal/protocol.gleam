//// What the engine and its two backends say to each other.

import folio/error.{type Fault}
import folio/internal/coding
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Envelope {
  Envelope(target: String, body: String)
}

pub type Dispatch {
  Dispatch(id: String, owner: String, command: Envelope, cause: Cause)
}

/// What a turn comes from.
pub type Cause {
  /// A command from outside, or from another context over a link. `depth` is as
  /// in `Work`.
  Asked(depth: Int, over: Option(Over))
  /// An item of the queue, with what became of it before its turn.
  Item(Work, Handed)
}

/// What a turn over a link knows of its sender: the digest of the message as the
/// sender holds it, by `sent` or `answered`, and the queue of the one who is to
/// hear of a settlement, if anybody is.
pub type Over {
  Over(sent: String, asker: Option(String))
}

/// Who hears of a settlement, and the digest of what they asked.
pub type Asker {
  Asker(queue: String, sent: String)
}

/// The digest of a message that leaves a context, before any link maps it. The
/// name of its outlet or subscriber is part of it: two may have equal texts.
pub fn sent(message: Envelope) -> String {
  digest(coding.pack(message.target, message.body))
}

/// The digest of an answer: of what was asked, by `sent`, and what came of it.
pub fn answered(sent: String, reply: Reply) -> String {
  let #(result, detail) = written(reply)
  digest(coding.pack(sent, coding.pack(result, detail)))
}

pub type Handed {
  /// Its receiver took it, or its turn is what takes it.
  Taken
  /// The workflow at the other end of its link refused it.
  Refused
  /// A receipt was seen for this item of an outlet, so its receiver was not
  /// called. The turn may repeat that receipt, and may not write one.
  Known
}

pub fn source(cause: Cause) -> Option(Work) {
  case cause {
    Asked(..) -> None
    Item(work, _) -> Some(work)
  }
}

pub fn over(cause: Cause) -> Option(Over) {
  case cause {
    Asked(over:, ..) -> over
    Item(..) -> None
  }
}

pub fn asker_of(cause: Cause) -> Option(Asker) {
  use Over(sent:, asker:) <- option.then(over(cause))
  use queue <- option.map(asker)
  Asker(queue:, sent:)
}

pub fn depth(cause: Cause) -> Int {
  case cause {
    Asked(depth:, ..) -> depth
    Item(work, _) -> work.depth
  }
}

pub type Work {
  Work(
    id: String,
    due: Int,
    message: Envelope,
    slot: Option(String),
    line: Option(Line),
    /// How many turns led to it without a wait.
    depth: Int,
  )
}

/// Messages that keep their order: `id` is that of the first, and an item is
/// taken once no other of the line with a lower place is in the queue.
pub type Line {
  Line(id: String, place: Int)
}

/// An item that more turns than this led to is not delivered.
pub const longest_chain = 100

/// Whether an item goes only after others that may still wait.
pub fn follows(work: Work) -> Bool {
  case work.line {
    Some(Line(place:, ..)) -> place > 0
    None -> False
  }
}

/// Whether `work` waits as long as `other` is in the queue.
pub fn waits_for(work: Work, other: Work) -> Bool {
  case work.line, other.line {
    Some(line), Some(before) ->
      before.id == line.id && before.place < line.place
    _, _ -> False
  }
}

pub type Action {
  Queue(Work)
  /// Queue an event, unless the same one waits.
  Announce(Work)
  /// Queue a copy of the event whose turn this is, unless it ever was.
  Copy(Work)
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

/// The queue's name for the replies that an outlet waits for. It names the
/// deployment that asked, so that no other one takes them. No workflow can
/// have such a name.
pub fn asker(context: String, origin: String, outlet: String) -> String {
  replies <> context <> ":" <> origin <> ":" <> outlet
}

const replies = "folio_reply:"

/// The queue's name for the copies of an event that one subscriber gets.
pub fn copies(event: String, subscriber: String) -> String {
  event <> "/" <> subscriber
}

/// What the name of a queue says. Every other place asks here.
pub type Target {
  /// A workflow, an outlet or an event.
  Declared(name: String)
  Copies(event: String, subscriber: String)
  Replies
}

pub fn target(name: String) -> Target {
  use <- bool.guard(string.starts_with(name, replies), Replies)
  case string.split_once(name, "/") {
    Ok(#(event, subscriber)) -> Copies(event, subscriber)
    Error(Nil) -> Declared(name)
  }
}

/// A name for the workflow of an item that telemetry may hold.
pub fn label(name: String) -> String {
  case target(name) {
    Replies -> "folio_reply"
    Copies(..) | Declared(_) -> name
  }
}

/// The ID of an event, by its key. A turn that announces it and an import of
/// the past make the same one.
pub fn announced(origin: String, event: String, key: String) -> String {
  child_id(origin, "event:" <> event <> ":" <> key, 0)
}

/// The ID of the copy of an event, by the event's.
pub fn copied(event: String, subscriber: String) -> String {
  child_id("", event <> "/" <> subscriber, 0)
}

/// The ID of the work at this position of a turn's effects. Work for an outlet
/// leaves the context, so the deployment that sends it is part of the name:
/// `origin`. For a reply that is the obligation, and it is empty for work that
/// stays.
@external(erlang, "folio_ffi", "child_id")
pub fn child_id(origin: String, parent: String, index: Int) -> String

/// The replies to queue in the turn that settles: one for each asker, after
/// the turn's own effects. Each comes with the obligation that it answers, and
/// holds the digest of the request, so that no other one takes it.
/// `depth` is the turn's.
///
/// The ID names that obligation besides the turn: a turn's ID that was erased and
/// forgotten can settle something else. So an erasure finds a reply by its ID.
pub fn late(
  receipt: Saved,
  effects: Int,
  reply: Reply,
  depth: Int,
  settled: List(#(String, Option(Asker))),
) -> List(#(String, Work)) {
  let #(result, detail) = written(reply)
  settled
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  |> list.filter_map(fn(one) {
    option.to_result(one.1, Nil) |> result.map(fn(asker) { #(one.0, asker) })
  })
  |> list.index_map(fn(one, i) {
    let #(owed, asker) = one
    let Asker(queue:, sent:) = asker
    let body = coding.pack(owed, coding.pack(sent, coding.pack(result, detail)))
    let id = child_id(owed, receipt.id, effects + i)
    #(
      owed,
      Work(id, receipt.time, Envelope(queue, body), None, None, depth + 1),
    )
  })
}

/// A queued reply: the receipt that owed it, the digest of the request, and the
/// settlement.
pub type Late {
  Late(owed: String, sent: String, reply: Reply)
}

pub fn read_late(body: String) -> Result(Late, Fault) {
  let read = {
    use #(owed, rest) <- result.try(coding.unpack(body))
    use #(sent, rest) <- result.try(coding.unpack(rest))
    use #(result, detail) <- result.map(coding.unpack(rest))
    #(owed, sent, result, detail)
  }
  case read {
    Ok(#(owed, sent, result, detail)) -> {
      use reply <- result.map(read_reply(result, detail))
      Late(owed:, sent:, reply:)
    }
    Error(Nil) -> Error(error.Corrupt("reply"))
  }
}

/// `receipt` gives the turn already recorded for this dispatch, or claims the
/// instance for a new one. `data` is what a port is given: the turn's own
/// connection, or the application's value in memory. `now` is the turn's time
/// as the backend's clock gives it: PostgreSQL stamps it in the transaction;
/// memory uses the store's explicit clock. `origin` is the deployment's
/// identity.
///
/// `unwritten` ends the turn if anything was written since the session took its
/// work, apart from this many reads that lock rows.
/// `mark` comes before a save that may break a constraint the decision names,
/// and `undo` after one that did: nothing is saved then, and the turn goes on.
/// Where `undo` does not return, the turn runs again from the start.
/// `subscribers` are those that an event has had, as the turn's snapshot has them,
/// each with whether it gets a copy now.
pub type Session(mode) {
  Session(
    data: mode,
    receipt: fn() -> Result(Option(Saved), Fault),
    take: fn(Work) -> Result(Nil, Fault),
    unwritten: fn(Int) -> Result(Nil, Fault),
    // With the number for `unwritten`, unless that was asked already.
    mark: fn(Option(Int)) -> Result(Nil, Fault),
    undo: fn() -> Result(Nil, Fault),
    // For a store that is checked: how many rows the turn has written so far,
    // and a run whose writes are taken back.
    written: fn() -> Result(Int, Fault),
    trial: fn(fn() -> Result(Nil, Fault)) -> Result(Nil, Fault),
    subscribers: fn(String) -> Result(List(#(String, Bool)), Fault),
    now: Int,
    origin: String,
  )
}

pub const load_wrote =
  error.Port("load wrote, or locked rows without `port.locking`")

pub type Attempt(mode) {
  Replay(Saved)
  /// The receipt to write, the outgoing work, and the session's data after
  /// the port's save. Of a turn that saved nothing also the number for
  /// `unwritten`, unless that was asked already.
  Commit(receipt: Saved, actions: List(Action), data: mode, locked: Option(Int))
}

pub type Run(mode) =
  fn(Session(mode)) -> Result(Attempt(mode), Fault)

/// `contracts` are the formats of each workflow, by its name.
pub type Schema {
  Schema(name: String, contracts: List(#(String, String)), revision: Int)
}

/// A receipt. `result` and `detail` are the reply as the journal keeps it.
/// `sent` is the digest of `Over`, for a turn that came over a link.
pub type Saved {
  Saved(
    id: String,
    owner: String,
    message: Envelope,
    time: Int,
    result: String,
    detail: String,
    trace: String,
    sent: Option(String),
  )
}

/// Whether this dispatch is the message of a receipt that has its ID. Over a
/// link the sender's text says it, whatever address, instance and command the
/// link makes of it today. Without a link on both sides only those can.
pub fn repeats(dispatch: Dispatch, receipt: Saved) -> Bool {
  case over(dispatch.cause), receipt.sent {
    Some(Over(sent:, ..)), Some(before) -> sent == before
    _, _ ->
      receipt.message == dispatch.command && receipt.owner == dispatch.owner
  }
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
  Saved(id, owner, message, time, result, detail, trace, None)
}

pub fn written(reply: Reply) -> #(String, String) {
  case reply {
    Yes(body) -> #("ok", body)
    Later -> #("owe", "")
    No(body) -> #("no", body)
  }
}

/// The receipt as a request over a link hears it when it comes again. If the
/// obligation is settled, it holds the settlement: whoever asks again may have
/// lost the reply that was queued. The journal keeps `Later`.
pub fn heard(receipt: Saved, settled: Option(Reply)) -> Saved {
  case settled {
    None -> receipt
    Some(reply) -> {
      let #(result, detail) = written(reply)
      Saved(..receipt, result:, detail:)
    }
  }
}

pub fn reply(saved: Saved) -> Result(Reply, Fault) {
  read_reply(saved.result, saved.detail)
}

pub fn read_reply(result: String, detail: String) -> Result(Reply, Fault) {
  case result {
    "ok" -> Ok(Yes(detail))
    "owe" -> Ok(Later)
    "no" -> Ok(No(detail))
    _ -> Error(error.Corrupt("receipt"))
  }
}

/// What is invalid in a turn that settles and finds nothing owed.
pub fn unsettled(receipt: Saved) -> String {
  "settlement of " <> receipt.message.target
}

/// SHA-256 in hexadecimal. The digest of its ID is what is kept of an erased
/// receipt, and is looked up beside the ID.
@external(erlang, "folio_ffi", "digest")
pub fn digest(text: String) -> String

pub fn bounded(s: String) -> Bool {
  !string.contains(s, "\u{0000}") && string.code_unit_size(s) <= 512
}

pub fn time_ok(t: Int) -> Bool {
  t >= 0 && t <= 9_223_372_036_854_775_807
}
