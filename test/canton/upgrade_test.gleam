//// Changing a message's format with no version: an inbox has one command
//// type and a topic one fact type, and their codecs own compatibility. A
//// codec that reads every format ever written and writes the latest takes
//// the lines already in flight with nothing drained first; a reader whose
//// codec cannot read a body writes nothing, and the same line is applied
//// once a reader that can read it takes it.

import canton.{Accept, Decider, Undecodable}
import canton/backend.{type Backend}
import canton/contract.{type Codec, type Inbox, type Topic, Codec, DecodeError}
import canton/memory
import canton/system.{type Context, type System, Retrying, Settled}
import canton/work.{Deliver, LineId}
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import support/listing
import support/origin.{type Origin}
import support/rig.{type Rig}

/// The formats a copy's codecs read and write.
type Format {
  /// Reads and writes the old format only.
  Old
  /// Reads the old format and the new one, and writes the new one.
  Both
}

/// What the receiver is told, or makes of a fact it hears.
type Command {
  Add(n: Int)
  Heard(n: Int)
}

/// A number as written in the old format, or in the new one.
fn number(word: String, format: Format) -> Codec(Int) {
  let old = fn(text) {
    case string.split_once(text, " ") {
      Ok(#(w, n)) if w == word -> int.parse(n)
      _ -> Error(Nil)
    }
  }
  let new = fn(text) {
    case string.split_once(text, ":"), string.ends_with(text, ";2") {
      Ok(#(w, rest)), True if w == word -> int.parse(string.drop_end(rest, 2))
      _, _ -> Error(Nil)
    }
  }
  case format {
    Old ->
      Codec(encode: fn(n) { word <> " " <> int.to_string(n) }, decode: fn(text) {
        case old(text) {
          Ok(n) -> Ok(n)
          Error(Nil) -> Error(DecodeError("not in the old format: " <> text))
        }
      })
    Both ->
      Codec(
        encode: fn(n) { word <> ":" <> int.to_string(n) <> ";2" },
        decode: fn(text) {
          case old(text), new(text) {
            Ok(n), _ | _, Ok(n) -> Ok(n)
            Error(Nil), Error(Nil) ->
              Error(DecodeError("in no format known: " <> text))
          }
        },
      )
  }
}

fn commands(format: Format) -> Codec(Command) {
  let add = number("add", format)
  let heard = number("heard", format)
  Codec(
    encode: fn(command) {
      case command {
        Add(n) -> add.encode(n)
        Heard(n) -> heard.encode(n)
      }
    },
    decode: fn(text) {
      case add.decode(text) {
        Ok(n) -> Ok(Add(n))
        Error(_) -> heard.decode(text) |> result.map(Heard)
      }
    },
  )
}

fn receiver_inbox(format: Format) -> Inbox(Command, Nil, Nil) {
  contract.inbox(
    of: contract.name("receiver"),
    commands: commands(format),
    key: fn(_) { contract.partition("r") },
  )
}

fn sent(format: Format) -> Topic(Int) {
  contract.topic(
    of: contract.name("sender"),
    kind: "sent",
    codec: number("sent", format),
  )
}

fn sender_inbox() -> Inbox(Int, Nil, Nil) {
  contract.inbox(of: contract.name("sender"), commands: rig.term(), key: fn(_) {
    contract.partition("s")
  })
}

/// The sender tells the receiver each number and announces it; the
/// receiver keeps what it was told and what it heard, in order.
fn start(
  rig: Rig,
  backend: Backend,
  format: Format,
) -> #(
  System(Origin),
  Context(Int, Int, Nil, Nil, Origin),
  Context(List(String), Command, Nil, Nil, Origin),
) {
  let sender =
    canton.context(
      decider: Decider(
        decide: fn(_, n) {
          Accept([n], [
            canton.tell(receiver_inbox(format), Add(n)),
            canton.announce(sent(format), n),
          ])
        },
        evolve: fn(_, n) { n },
      ),
      storage: rig.storage(rig, 0),
      accepts: sender_inbox(),
      answer: canton.no_answer,
      hears: [],
    )
  let receiver =
    canton.context(
      decider: Decider(
        decide: fn(_, command) {
          Accept(
            [
              case command {
                Add(n) -> "add " <> int.to_string(n)
                Heard(n) -> "heard " <> int.to_string(n)
              },
            ],
            [],
          )
        },
        evolve: fn(kept, entry) { list.append(kept, [entry]) },
      ),
      storage: rig.storage(rig, []),
      accepts: receiver_inbox(format),
      answer: canton.no_answer,
      hears: [canton.on_fact(sent(format), fn(n) { Some(Heard(n)) })],
    )
  let #(plan, sender_handle) =
    system.plan(origins: origin.codec()) |> system.add(sender)
  let #(plan, receiver_handle) = system.add(plan, receiver)
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(sender) = system.get(started, sender_handle)
  let assert Ok(receiver) = system.get(started, receiver_handle)
  #(started, sender, receiver)
}

fn send(sender: Context(Int, Int, Nil, Nil, Origin), id: String, n: Int) {
  assert system.send(sender, contract.id(id), origin.a_test(), n)
    == canton.Applied(Nil)
}

/// The bodies of the sender's lines, in the order they were written.
fn bodies(rig: Rig, backend: Backend) -> List(String) {
  let assert Ok(snapshot) =
    rig.snapshot(
      rig,
      of: backend,
      context: contract.name("sender"),
      partition: contract.partition("s"),
    )
  list.map(snapshot.lines, fn(line) {
    case line.message {
      backend.Tell(body:, ..) | backend.Fact(body:, ..) -> body
      _ -> panic as "the sender writes only tells and facts"
    }
  })
}

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

pub fn lines_in_an_old_format_are_applied_by_a_codec_that_reads_it_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(_, before, _) = start(rig, backend, Old)
  send(before, "c1", 1)
  send(before, "c2", 2)
  // In flight, in the old format; nothing is drained.
  assert bodies(rig, backend) == ["add 1", "sent 1", "add 2", "sent 2"]
  // The system starts again whose codecs read both formats and write the
  // new one.
  let #(after, sender, receiver) = start(rig, backend, Both)
  send(sender, "c3", 3)
  assert bodies(rig, backend)
    == ["add 1", "sent 1", "add 2", "sent 2", "add:3;2", "sent:3;2"]
  let _ = listing.settle(after)
  assert system.read(receiver, contract.partition("r"))
    == Ok(["add 1", "heard 1", "add 2", "heard 2", "add 3", "heard 3"])
  assert listing.parked(after) == []
}

pub fn a_reader_that_cannot_read_a_body_writes_nothing_and_another_applies_it_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(new, sender, can_read) = start(rig, backend, Both)
  let #(old, _, cannot_read) = start(rig, backend, Old)
  send(sender, "c1", 1)
  let tell =
    Deliver(
      contract.name("receiver"),
      LineId(contract.name("sender"), contract.partition("s"), 1),
    )
  // A copy whose codec reads only the old format meets the new one.
  let assert Retrying(why, _) = listing.perform(old, tell)
  assert why == work.NotWritten(Undecodable("not in the old format: add:1;2"))
  assert system.read(cannot_read, contract.partition("r")) == Ok([])
  let assert Ok(written) =
    rig.snapshot(
      rig,
      of: backend,
      context: contract.name("receiver"),
      partition: contract.partition("r"),
    )
  assert written.recorded == []
  // After the pause, a copy that reads it applies the same line, once.
  memory.advance(clock, by: duration.seconds(1))
  assert listing.perform(new, tell) == Settled
  let _ = listing.settle(new)
  assert system.read(can_read, contract.partition("r"))
    == Ok(["add 1", "heard 1"])
  assert listing.parked(new) == []
}
