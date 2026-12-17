//// Changing a message's format with no version: an inbox has one command
//// type and a topic one fact type, and their codecs own compatibility. A
//// codec that reads every format ever written and writes the latest takes
//// the lines already in flight with nothing drained first; a reader whose
//// codec cannot read a body writes nothing, and the same line is applied
//// once a reader that can read it takes it.
////
//// A command's identity is its value, not its text: a command sent again
//// under its id, and a timer armed or disarmed, are matched by what the
//// codec reads (of commands, or of timers), so a format that writes an
//// existing value anew changes neither.

import canton.{Accept, Reaction, Undecodable}
import canton/backend.{type Backend}
import canton/contract.{type Codec, type Inbox, type Topic, Codec, DecodeError}
import canton/memory
import canton/storage.{type Storage}
import canton/system.{type Context, type System, Retrying, Settled}
import canton/work.{Deliver, LineId}
import canton/workflow
import canton_conformance/rig.{type Rig}
import canton_conformance/scenario
import canton_conformance/support/codecs
import canton_conformance/support/listing
import canton_conformance/support/origin.{type Origin}
import canton_conformance/support/reads
import gleam/int
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(lines_in_an_old_format_are_applied_by_a_codec_that_reads_it),
    scenario.of(
      a_reader_that_cannot_read_a_body_writes_nothing_and_another_applies_it,
    ),
    scenario.of(a_command_sent_again_under_a_new_format_answers_from_its_record),
    scenario.of(a_record_the_codec_cannot_read_writes_nothing),
    scenario.of(a_timer_armed_in_an_old_format_is_disarmed_by_its_value),
    scenario.of(a_timer_armed_in_an_old_format_is_armed_again_as_one_timer),
    scenario.of(a_timer_the_codec_cannot_read_writes_nothing),
    scenario.of(
      a_wait_entered_in_an_old_format_and_left_in_a_new_one_leaves_no_deadline,
    ),
  ]
}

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

/// The receiver's timer (`Ring`). What it hears is the number sent.
type Timer {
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

fn timers(format: Format) -> Codec(Timer) {
  words(format, [#("ring", Ring)], fn(timer) {
    let Ring(n) = timer
    #("ring", n)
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
  Context(Int, Int, canton.NoTimer, Nil, Nil, Origin),
  Context(List(String), Command, Timer, Nil, Nil, Origin),
) {
  let sender =
    canton.context(
      named: contract.name("sender"),
      storage: rig.storage(rig, fn(_) { 0 }),
      evolve: fn(_, n) { n },
    )
    |> canton.accepts(sender_inbox(), decide: fn(_, _, n) {
      Accept([n], [
        canton.tell(receiver_inbox(format), Add(n)),
        canton.announce(sent(format), n),
      ])
    })
  let said = fn(word, n) { [word <> " " <> int.to_string(n)] }
  let receiver =
    canton.context(
      named: contract.name("receiver"),
      storage: kept,
      evolve: fn(kept, entry) { list.append(kept, [entry]) },
    )
    |> canton.accepts(receiver_inbox(format), decide: fn(_, at, command) {
      case command {
        Add(n) -> Accept(said("add", n), [])
        Arm(n) ->
          Accept(said("arm", n), [
            canton.arm(
              at: timestamp.add(at, duration.minutes(1)),
              timer: Ring(n),
            ),
          ])
        Stop(n) -> Accept(said("stop", n), [canton.disarm(Ring(n))])
      }
    })
    |> canton.hears(
      [
        canton.on_fact(
          sent(format),
          from: canton.FromBeginning,
          as_heard: fn(heard) { [#(r(), heard.fact)] },
        ),
      ],
      react: fn(_, _, n) { Reaction(said("heard", n), []) },
    )
    |> canton.timers(codec: timers(format), fire: fn(_, _, timer) {
      let Ring(n) = timer
      Reaction(said("ring", n), [])
    })
  let #(plan, sender_handle) =
    system.plan(origins: origin.codec()) |> system.add(sender)
  let #(plan, receiver_handle) = system.add(plan, receiver)
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(sender) = system.get(started, sender_handle)
  let assert Ok(receiver) = system.get(started, receiver_handle)
  #(started, sender, receiver)
}

fn send(
  sender: Context(Int, Int, canton.NoTimer, Nil, Nil, Origin),
  id: String,
  n: Int,
) {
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

fn lines_in_an_old_format_are_applied_by_a_codec_that_reads_it(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let #(_, before, _) = start(rig, backend, Old, rig.storage(rig, fn(_) { [] }))
  send(before, "c1", 1)
  send(before, "c2", 2)
  // In flight, in the old format; nothing is drained.
  assert bodies(rig, backend) == ["add 1", "sent 1", "add 2", "sent 2"]
  // The system starts again whose codecs read both formats and write the
  // new one.
  let #(after, sender, receiver) =
    start(rig, backend, Both, rig.storage(rig, fn(_) { [] }))
  send(sender, "c3", 3)
  assert bodies(rig, backend)
    == ["add 1", "sent 1", "add 2", "sent 2", "add:3;2", "sent:3;2"]
  let _ = listing.settle(after)
  assert reads.state(receiver, contract.partition("r"))
    == Ok(["add 1", "heard 1", "add 2", "heard 2", "add 3", "heard 3"])
  assert listing.parked(after) == []
}

fn a_reader_that_cannot_read_a_body_writes_nothing_and_another_applies_it(
  rig: Rig,
) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(new, sender, can_read) =
    start(rig, backend, Both, rig.storage(rig, fn(_) { [] }))
  let #(old, _, cannot_read) =
    start(rig, backend, Old, rig.storage(rig, fn(_) { [] }))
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
  receiver: Context(List(String), Command, Timer, Nil, Nil, Origin),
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

fn a_command_sent_again_under_a_new_format_answers_from_its_record(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let kept = rig.storage(rig, fn(_) { [] })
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

fn a_record_the_codec_cannot_read_writes_nothing(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let kept = rig.storage(rig, fn(_) { [] })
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

fn a_timer_armed_in_an_old_format_is_disarmed_by_its_value(rig: Rig) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let kept = rig.storage(rig, fn(_) { [] })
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

fn a_timer_armed_in_an_old_format_is_armed_again_as_one_timer(rig: Rig) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let kept = rig.storage(rig, fn(_) { [] })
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

fn a_timer_the_codec_cannot_read_writes_nothing(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let kept = rig.storage(rig, fn(_) { [] })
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
  kept: Storage(workflow.Run(Nil, Timer), Command, workflow.Moved(Nil, Timer)),
) {
  let definition =
    canton.context(
      named: contract.name("flow"),
      storage: kept,
      evolve: workflow.evolve,
    )
    |> canton.accepts(
      contract.inbox(
        of: contract.name("flow"),
        commands: commands(format),
        key: fn(_) { r() },
      )
        |> contract.refusing(codecs.term()),
      decide: workflow.deciding(fn(_, at, command) {
        case command {
          Arm(_) ->
            Ok(
              workflow.AnswerAtRest(
                workflow.Wait(
                  state: Nil,
                  until: workflow.deadline(
                    at: timestamp.add(at, duration.minutes(1)),
                    fires: Ring(1),
                  ),
                  effects: [],
                ),
              ),
            )
          _ -> Ok(workflow.AnswerAtRest(workflow.Rest(state: Nil, effects: [])))
        }
      }),
    )
    |> canton.timers(
      codec: timers(format),
      fire: workflow.reacting(fn(state, _, _) { Ok(workflow.Keep(state, [])) }),
    )
  let #(plan, handle) =
    system.plan(origins: origin.codec()) |> system.add(definition)
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(flow) = system.get(started, handle)
  #(started, flow)
}

fn a_wait_entered_in_an_old_format_and_left_in_a_new_one_leaves_no_deadline(
  rig: Rig,
) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let kept = rig.storage(rig, fn(_) { workflow.Run(Nil, workflow.Resting) })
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
