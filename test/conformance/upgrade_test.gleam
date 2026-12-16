//// Changing a message's format with no version: an inbox has one command
//// type and a topic one fact type, and their codecs own compatibility. A
//// codec that reads every format ever written and writes the latest takes
//// the lines already in flight with nothing drained first; a reader whose
//// codec cannot read a body writes nothing, and the same line is applied
//// once a reader that can read it takes it.
////
//// A command's identity is its value, not its text: a command sent again
//// under its id, and a timer armed or disarmed, are matched by what the
//// codec reads (of commands, or of signals), so a format that writes an
//// existing value anew changes neither.

import canton.{Accept, Decider, Reaction, Undecodable}
import canton/backend.{type Backend}
import canton/contract.{type Codec, type Inbox, type Topic, Codec, DecodeError}
import canton/memory
import canton/storage.{type Storage}
import canton/system.{type Context, type System, Retrying, Settled}
import canton/work.{Deliver, LineId}
import canton/workflow
import conformance/support/codecs
import conformance/support/listing
import conformance/support/origin.{type Origin}
import conformance/support/reads
import gleam/int
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import rig.{type Rig}

/// The formats a copy's codecs read and write.
type Format {
  /// Reads and writes the old format only.
  Old
  /// Reads the old format and the new one, and writes the new one.
  Both
}

/// What the receiver is told: to add, to arm a timer (`Arm`) and to disarm
/// it (`Stop`).
type Command {
  Add(n: Int)
  Arm(n: Int)
  Stop(n: Int)
}

/// The receiver's own: a fact it hears, and its timer firing (`Ring`).
type Signal {
  Heard(n: Int)
  Ring(n: Int)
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
  words(format, [#("add", Add), #("arm", Arm), #("stop", Stop)], fn(command) {
    case command {
      Add(n) -> #("add", n)
      Arm(n) -> #("arm", n)
      Stop(n) -> #("stop", n)
    }
  })
}

fn signals(format: Format) -> Codec(Signal) {
  words(format, [#("heard", Heard), #("ring", Ring)], fn(signal) {
    case signal {
      Heard(n) -> #("heard", n)
      Ring(n) -> #("ring", n)
    }
  })
}

/// Values each written as a word and a number, in `format`.
fn words(
  format: Format,
  kinds: List(#(String, fn(Int) -> a)),
  word_of: fn(a) -> #(String, Int),
) -> Codec(a) {
  Codec(
    encode: fn(value) {
      let #(word, n) = word_of(value)
      number(word, format).encode(n)
    },
    decode: fn(text) {
      let read = fn(kind: #(String, fn(Int) -> a)) {
        number(kind.0, format).decode(text) |> result.map(kind.1)
      }
      // Every word fails with the same reason: the first one's.
      let assert [first, ..] = kinds
      case
        list.find_map(kinds, fn(kind) {
          option.from_result(read(kind)) |> option.to_result(Nil)
        })
      {
        Ok(value) -> Ok(value)
        Error(Nil) -> read(first)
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
  contract.inbox(
    of: contract.name("sender"),
    commands: codecs.term(),
    key: fn(_) { contract.partition("s") },
  )
}

/// The sender tells the receiver each number and announces it; the
/// receiver keeps what it was told and what it heard, in order.
fn start(
  rig: Rig,
  backend: Backend,
  format: Format,
  kept: Storage(List(String), Command, String),
) -> #(
  System(Origin),
  Context(Int, Int, Nil, Nil, Nil, Origin),
  Context(List(String), Command, Signal, Nil, Nil, Origin),
) {
  let sender =
    canton.from_decider(
      decider: Decider(
        decide: fn(_, _, n) {
          Accept([n], [
            canton.tell(receiver_inbox(format), Add(n)),
            canton.announce(sent(format), n),
          ])
        },
        react: canton.no_reaction,
        evolve: fn(_, n) { n },
      ),
      storage: rig.storage(rig, 0),
      accepts: sender_inbox(),
      signals: contract.nothing(),
      answer: canton.no_answer,
      hears: [],
    )
  let said = fn(word, n) { [word <> " " <> int.to_string(n)] }
  let receiver =
    canton.from_decider(
      decider: Decider(
        decide: fn(_, at, command) {
          case command {
            Add(n) -> Accept(said("add", n), [])
            Arm(n) ->
              Accept(said("arm", n), [
                canton.arm(
                  at: timestamp.add(at, duration.minutes(1)),
                  signal: Ring(n),
                ),
              ])
            Stop(n) -> Accept(said("stop", n), [canton.disarm(Ring(n))])
          }
        },
        react: fn(_, _, signal) {
          case signal {
            Heard(n) -> Reaction(said("heard", n), [])
            Ring(n) -> Reaction(said("ring", n), [])
          }
        },
        evolve: fn(kept, entry) { list.append(kept, [entry]) },
      ),
      storage: kept,
      accepts: receiver_inbox(format),
      signals: signals(format),
      answer: canton.no_answer,
      hears: [
        canton.on_fact(
          sent(format),
          from: canton.FromBeginning,
          as_signals: fn(heard) {
            let n = heard.fact
            [#(r(), Heard(n))]
          },
        ),
      ],
    )
  let #(plan, sender_handle) =
    system.plan(origins: origin.codec()) |> system.add(sender)
  let #(plan, receiver_handle) = system.add(plan, receiver)
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(sender) = system.get(started, sender_handle)
  let assert Ok(receiver) = system.get(started, receiver_handle)
  #(started, sender, receiver)
}

fn send(sender: Context(Int, Int, Nil, Nil, Nil, Origin), id: String, n: Int) {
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
  list.map(snapshot.lines, fn(one) {
    case { one.0 }.message {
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
  let #(_, before, _) = start(rig, backend, Old, rig.storage(rig, []))
  send(before, "c1", 1)
  send(before, "c2", 2)
  // In flight, in the old format; nothing is drained.
  assert bodies(rig, backend) == ["add 1", "sent 1", "add 2", "sent 2"]
  // The system starts again whose codecs read both formats and write the
  // new one.
  let #(after, sender, receiver) =
    start(rig, backend, Both, rig.storage(rig, []))
  send(sender, "c3", 3)
  assert bodies(rig, backend)
    == ["add 1", "sent 1", "add 2", "sent 2", "add:3;2", "sent:3;2"]
  let _ = listing.settle(after)
  assert reads.state(receiver, contract.partition("r"))
    == Ok(["add 1", "heard 1", "add 2", "heard 2", "add 3", "heard 3"])
  assert listing.parked(after) == []
}

pub fn a_reader_that_cannot_read_a_body_writes_nothing_and_another_applies_it_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(new, sender, can_read) = start(rig, backend, Both, rig.storage(rig, []))
  let #(old, _, cannot_read) = start(rig, backend, Old, rig.storage(rig, []))
  send(sender, "c1", 1)
  let tell =
    Deliver(
      contract.name("receiver"),
      LineId(contract.name("sender"), contract.partition("s"), 1),
    )
  // A copy whose codec reads only the old format meets the new one.
  let assert Retrying(why, _) = listing.perform(old, tell)
  assert why == work.NotWritten(Undecodable("not in the old format: add:1;2"))
  assert reads.state(cannot_read, contract.partition("r")) == Ok([])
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
  assert reads.state(can_read, contract.partition("r"))
    == Ok(["add 1", "heard 1"])
  assert listing.parked(new) == []
}

fn tell(
  receiver: Context(List(String), Command, Signal, Nil, Nil, Origin),
  id: String,
  command: Command,
) -> canton.Answer(Nil, Nil) {
  system.send(receiver, contract.id(id), origin.a_test(), command)
}

fn r() {
  contract.partition("r")
}

/// What the receiver's partition recorded and armed.
fn receiver_written(rig: Rig, backend: Backend) -> memory.Snapshot {
  let assert Ok(written) =
    rig.snapshot(
      rig,
      of: backend,
      context: contract.name("receiver"),
      partition: r(),
    )
  written
}

pub fn a_command_sent_again_under_a_new_format_answers_from_its_record_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let kept = rig.storage(rig, [])
  let #(_, _, before) = start(rig, backend, Old, kept)
  assert tell(before, "c1", Add(1)) == canton.Applied(Nil)
  let #(_, _, after) = start(rig, backend, Both, kept)
  // The same value under the same id, written anew: the same answer, from
  // its record, and nothing run again.
  assert tell(after, "c1", Add(1)) == canton.Applied(Nil)
  assert reads.state(after, r()) == Ok(["add 1"])
  // Another value under that id is still a conflict.
  assert tell(after, "c1", Add(2)) == canton.Conflict
  assert reads.state(after, r()) == Ok(["add 1"])
}

pub fn a_record_the_codec_cannot_read_writes_nothing_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let kept = rig.storage(rig, [])
  let #(_, _, new) = start(rig, backend, Both, kept)
  assert tell(new, "c1", Add(1)) == canton.Applied(Nil)
  let written = receiver_written(rig, backend)
  // A copy whose codec reads only the old format cannot tell whether the
  // command recorded is the one sent again.
  let #(_, _, old) = start(rig, backend, Old, kept)
  assert tell(old, "c1", Add(1))
    == canton.NotWritten(Undecodable("not in the old format: add:1;2"))
  assert receiver_written(rig, backend) == written
  assert reads.state(old, r()) == Ok(["add 1"])
}

pub fn a_timer_armed_in_an_old_format_is_disarmed_by_its_value_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let kept = rig.storage(rig, [])
  let #(_, _, before) = start(rig, backend, Old, kept)
  assert tell(before, "c1", Arm(1)) == canton.Applied(Nil)
  let #(after, _, receiver) = start(rig, backend, Both, kept)
  assert tell(receiver, "c2", Stop(1)) == canton.Applied(Nil)
  assert reads.armed(receiver, r()) == Ok([])
  memory.advance(clock, by: duration.minutes(2))
  assert listing.pending(after) == []
  let _ = listing.settle(after)
  assert reads.state(receiver, r()) == Ok(["arm 1", "stop 1"])
}

pub fn a_timer_armed_in_an_old_format_is_armed_again_as_one_timer_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let kept = rig.storage(rig, [])
  let #(_, _, before) = start(rig, backend, Old, kept)
  assert tell(before, "c1", Arm(1)) == canton.Applied(Nil)
  let #(after, _, receiver) = start(rig, backend, Both, kept)
  memory.advance(clock, by: duration.seconds(30))
  assert tell(receiver, "c2", Arm(1)) == canton.Applied(Nil)
  // One timer, due a minute after the second arming.
  assert reads.armed(receiver, r())
    == Ok([
      system.Armed(Ring(1), timestamp.add(t0(), duration.seconds(90))),
    ])
  memory.advance(clock, by: duration.minutes(2))
  let _ = listing.settle(after)
  assert reads.state(receiver, r()) == Ok(["arm 1", "arm 1", "ring 1"])
  assert listing.parked(after) == []
}

pub fn a_timer_the_codec_cannot_read_writes_nothing_test() {
  use rig <- rig.each()
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let kept = rig.storage(rig, [])
  let #(_, _, new) = start(rig, backend, Both, kept)
  assert tell(new, "c1", Arm(1)) == canton.Applied(Nil)
  let written = receiver_written(rig, backend)
  // A copy whose codec reads only the old format cannot tell whether the
  // timer armed is the one it disarms.
  let #(_, _, old) = start(rig, backend, Old, kept)
  assert tell(old, "c2", Stop(1))
    == canton.NotWritten(Undecodable("not in the old format: ring:1;2"))
  assert receiver_written(rig, backend) == written
  // A turn that arms and disarms nothing is not held back by it.
  assert tell(old, "c3", Add(3)) == canton.Applied(Nil)
}

/// A workflow that waits on `Ring(1)` once told `Arm(n)`, and rests when
/// told anything else: resting, nothing of it is armed.
fn waiting(
  backend: Backend,
  format: Format,
  kept: Storage(workflow.Run(Nil, Signal), Command, workflow.Moved(Nil, Signal)),
) {
  let flow =
    workflow.Workflow(
      initial: Nil,
      decide: fn(_, at, command) {
        case command {
          Arm(_) ->
            Ok(
              workflow.Wait(
                state: Nil,
                until: workflow.deadline(
                  at: timestamp.add(at, duration.minutes(1)),
                  fires: Ring(1),
                ),
                effects: [],
              ),
            )
          _ -> Ok(workflow.Rest(state: Nil, effects: []))
        }
      },
      react: fn(_, _, _) { Ok(workflow.Stay([])) },
    )
  let definition =
    canton.from_decider(
      decider: workflow.decider(flow),
      storage: kept,
      accepts: contract.inbox(
        of: contract.name("flow"),
        commands: commands(format),
        key: fn(_) { r() },
      )
        |> contract.refusing(codecs.term()),
      signals: signals(format),
      answer: canton.no_answer,
      hears: [],
    )
  let #(plan, handle) =
    system.plan(origins: origin.codec()) |> system.add(definition)
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(flow) = system.get(started, handle)
  #(started, flow)
}

pub fn a_wait_entered_in_an_old_format_and_left_in_a_new_one_leaves_no_deadline_test() {
  use rig <- rig.each()
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let kept = rig.storage(rig, workflow.Run(Nil, workflow.Resting))
  let #(_, before) = waiting(backend, Old, kept)
  assert system.send(before, contract.id("c1"), origin.a_test(), Arm(1))
    == canton.Owed
  let #(after, flow) = waiting(backend, Both, kept)
  assert system.send(flow, contract.id("c2"), origin.a_test(), Stop(1))
    == canton.Applied(Nil)
  assert reads.armed(flow, r()) == Ok([])
  memory.advance(clock, by: duration.minutes(2))
  assert listing.pending(after) == []
  let _ = listing.settle(after)
  assert listing.parked(after) == []
}
