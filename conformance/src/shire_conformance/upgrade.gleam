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

import gleam/int
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import shire.{Accept, Reaction, Undecodable}
import shire/backend.{type Backend}
import shire/contract.{type Codec, type Inbox, type Topic, Codec, DecodeError}
import shire/memory
import shire/storage.{type Storage}
import shire/system.{type StateMachine, type System, Retrying, Settled}
import shire/work.{Deliver, LineId}
import shire/workflow
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/codecs
import shire_conformance/support/listing
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/reads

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
    scenario.of(a_timer_the_codec_cannot_read_holds_back_only_what_may_name_it),
    scenario.of(a_timer_the_codec_cannot_read_holds_back_no_move_of_a_workflow),
    scenario.of(
      a_spent_deadline_the_codec_cannot_read_holds_back_only_a_wait_on_its_instant,
    ),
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
  StateMachine(Int, Int, shire.NoTimer, Nil, Nil, Origin),
  StateMachine(List(String), Command, Timer, Nil, Nil, Origin),
) {
  let sender =
    shire.state_machine(
      named: contract.name("sender"),
      storage: rig.storage(rig, fn(_) { 0 }),
      evolve: fn(_, n) { n },
    )
    |> shire.accepts(sender_inbox(), decide: fn(_, _, n) {
      Accept([n], [
        shire.tell(receiver_inbox(format), Add(n)),
        shire.announce(sent(format), n),
      ])
    })
  let said = fn(word, n) { [word <> " " <> int.to_string(n)] }
  let receiver =
    shire.state_machine(
      named: contract.name("receiver"),
      storage: kept,
      evolve: fn(kept, entry) { list.append(kept, [entry]) },
    )
    |> shire.accepts(receiver_inbox(format), decide: fn(_, at, command) {
      case command {
        Add(n) -> Accept(said("add", n), [])
        Arm(n) ->
          Accept(said("arm", n), [
            shire.arm(
              at: timestamp.add(at, duration.minutes(1)),
              timer: Ring(n),
            ),
          ])
        Stop(n) -> Accept(said("stop", n), [shire.disarm(Ring(n))])
      }
    })
    |> shire.hears(
      [
        shire.on_fact(
          sent(format),
          from: shire.FromBeginning,
          as_heard: fn(heard) { [#(r(), heard.fact)] },
        ),
      ],
      react: fn(_, _, n) { Reaction(said("heard", n), []) },
    )
    |> shire.timers(codec: timers(format), fire: fn(_, _, timer) {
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
  sender: StateMachine(Int, Int, shire.NoTimer, Nil, Nil, Origin),
  id: String,
  n: Int,
) {
  assert system.send(sender, contract.id(id), origin.a_test(), n)
    == shire.Applied(Nil)
}

/// The bodies of the sender's lines, in the order they were written.
fn bodies(rig: Rig, backend: Backend) -> List(String) {
  let assert Ok(snapshot) =
    rig.snapshot(
      rig,
      of: backend,
      state_machine: contract.name("sender"),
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
      state_machine: contract.name("receiver"),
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
  receiver: StateMachine(List(String), Command, Timer, Nil, Nil, Origin),
  id: String,
  command: Command,
) -> shire.Answer(Nil, Nil) {
  system.send(receiver, contract.id(id), origin.a_test(), command)
}

fn r() {
  contract.partition("r")
}

/// What the receiver's partition recorded and armed.
fn receiver_written(rig: Rig, backend: Backend) -> memory.Snapshot {
  receiver_written_of(rig, backend, "receiver")
}

fn a_command_sent_again_under_a_new_format_answers_from_its_record(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let kept = rig.storage(rig, fn(_) { [] })
  let #(_, _, before) = start(rig, backend, Old, kept)
  assert tell(before, "c1", Add(1)) == shire.Applied(Nil)
  let #(_, _, after) = start(rig, backend, Both, kept)
  // The same value under the same id, written anew: the same answer, from
  // its record, and nothing run again.
  assert tell(after, "c1", Add(1)) == shire.Applied(Nil)
  assert reads.state(after, r()) == Ok(["add 1"])
  // Another value under that id is still a conflict.
  assert tell(after, "c1", Add(2)) == shire.Conflict
  assert reads.state(after, r()) == Ok(["add 1"])
}

fn a_record_the_codec_cannot_read_writes_nothing(rig: Rig) {
  let backend = rig.backend(rig, memory.clock(at: t0()))
  let kept = rig.storage(rig, fn(_) { [] })
  let #(_, _, new) = start(rig, backend, Both, kept)
  assert tell(new, "c1", Add(1)) == shire.Applied(Nil)
  let written = receiver_written(rig, backend)
  // A copy whose codec reads only the old format cannot tell whether the
  // command recorded is the one sent again.
  let #(_, _, old) = start(rig, backend, Old, kept)
  assert tell(old, "c1", Add(1))
    == shire.NotWritten(Undecodable("not in the old format: add:1;2"))
  assert receiver_written(rig, backend) == written
  assert reads.state(old, r()) == Ok(["add 1"])
}

fn a_timer_armed_in_an_old_format_is_disarmed_by_its_value(rig: Rig) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let kept = rig.storage(rig, fn(_) { [] })
  let #(_, _, before) = start(rig, backend, Old, kept)
  assert tell(before, "c1", Arm(1)) == shire.Applied(Nil)
  let #(after, _, receiver) = start(rig, backend, Both, kept)
  assert tell(receiver, "c2", Stop(1)) == shire.Applied(Nil)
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
  assert tell(before, "c1", Arm(1)) == shire.Applied(Nil)
  let #(after, _, receiver) = start(rig, backend, Both, kept)
  memory.advance(clock, by: duration.seconds(30))
  assert tell(receiver, "c2", Arm(1)) == shire.Applied(Nil)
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

/// The reason a turn that names a timer by its value writes nothing,
/// when a row of the partition does not read with today's codec.
fn row_unread(reason: String) -> shire.NotWritten {
  Undecodable("a timer row that may be the one named does not read: " <> reason)
}

/// Perform `work` as a driver would, each time after its pause, until it
/// parks or settles, at most ten times: what it came to.
fn performed(
  system: System(Origin),
  clock: memory.Clock,
  work: work.Work,
  tries: Int,
) -> system.Done {
  memory.advance(clock, by: duration.minutes(10))
  case listing.perform(system, work) {
    Retrying(..) | system.Stale if tries > 1 ->
      performed(system, clock, work, tries - 1)
    done -> done
  }
}

/// The firing of the receiver's timer row `signal`, its first instance.
fn firing(of: String, signal: String) -> work.Work {
  work.Fire(work.TimerId(contract.name(of), r(), signal, 1))
}

/// A partition holds a timer armed in a format its copy cannot read, and
/// one it can. Every turn that names no timer runs; a turn that arms or
/// disarms one writes nothing, since the row it cannot read may be that
/// timer, until the row is spent. The healthy timer fires; the other parks,
/// and once a person skips it the partition arms and disarms again.
fn a_timer_the_codec_cannot_read_holds_back_only_what_may_name_it(rig: Rig) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let kept = rig.storage(rig, fn(_) { [] })
  let #(_, _, old) = start(rig, backend, Old, kept)
  assert tell(old, "c1", Arm(2)) == shire.Applied(Nil)
  let #(_, _, new) = start(rig, backend, Both, kept)
  assert tell(new, "c2", Arm(1)) == shire.Applied(Nil)
  let #(system, sender, old) = start(rig, backend, Old, kept)
  // A command and a delivery that name no timer.
  assert tell(old, "c3", Add(3)) == shire.Applied(Nil)
  send(sender, "c4", 4)
  let _ = listing.settle(system)
  // Arming or disarming any timer writes nothing.
  let written = receiver_written(rig, backend)
  assert tell(old, "c5", Stop(2))
    == shire.NotWritten(row_unread("not in the old format: ring:1;2"))
  assert tell(old, "c6", Arm(5))
    == shire.NotWritten(row_unread("not in the old format: ring:1;2"))
  assert receiver_written(rig, backend) == written
  // A read of the partition cannot say what is armed.
  assert reads.state(old, r())
    == Error(storage.Unreadable("not in the old format: ring:1;2"))
  // Both are due: the healthy one fires, the other parks.
  memory.advance(clock, by: duration.minutes(2))
  let _ = listing.settle(system)
  let bad = firing("receiver", "ring:1;2")
  let assert system.Parked(work.NotWritten(Undecodable(_))) =
    performed(system, clock, bad, 10)
  assert reads.state(new, r())
    == Ok(["arm 2", "arm 1", "add 3", "add 4", "heard 4", "ring 2"])
  let assert [system.ParkedWork(work: parked, ..)] = listing.parked(system)
  assert parked == bad
  let assert Ok(watch) = system.watch(system)
  assert watch.parked == 1
  let assert Ok(report) = system.reconcile(system, duration.minutes(1), [])
  assert report.violations == []
  // Skipped, it is spent: the partition arms again, and reads.
  assert system.skip(system, bad, by: "ana", because: "unreadable") == Ok(Nil)
  assert tell(old, "c6", Arm(5)) == shire.Applied(Nil)
  let assert Ok([system.Armed(Ring(5), _)]) = reads.armed(old, r())
  let assert Ok(report) = system.reconcile(system, duration.minutes(1), [])
  assert report.violations == []
}

/// A workflow that waits on a deadline for each number it was told to arm
/// (`Arm(n)`, the instant `n` minutes after `t0`), drops one when told to
/// stop it (`Stop(n)`), rests when it waits on none, and keeps its timers
/// as they stand when told anything else or when it hears a number. Its
/// state: the numbers it waits on, and those that rang.
fn deadlines(
  rig: Rig,
  backend: Backend,
  format: Format,
  kept: Storage(#(List(Int), List(Int)), Command, #(List(Int), List(Int))),
) {
  let sender =
    shire.state_machine(
      named: contract.name("sender"),
      storage: rig.storage(rig, fn(_) { 0 }),
      evolve: fn(_, n) { n },
    )
    |> shire.accepts(sender_inbox(), decide: fn(_, _, n) {
      Accept([n], [shire.announce(sent(format), n)])
    })
  let moved = fn(waits, rang) {
    case waits {
      [] -> workflow.Rest(state: #([], rang), effects: [])
      [first, ..rest] ->
        workflow.Wait(
          state: #(waits, rang),
          until: list.fold(rest, at(first), fn(until, n) {
            workflow.also(until, at: minutes(n), fires: Ring(n))
          }),
          effects: [],
        )
    }
  }
  let definition =
    shire.state_machine(
      named: contract.name("deadlines"),
      storage: kept,
      evolve: workflow.evolve,
    )
    |> shire.accepts(
      contract.inbox(
        of: contract.name("deadlines"),
        commands: commands(format),
        key: fn(_) { r() },
      )
        |> contract.refusing(codecs.term()),
      decide: workflow.deciding(fn(state, _, command) {
        let #(waits, rang) = state
        case command {
          Arm(n) -> Ok(workflow.AnswerNow(moved(list.append(waits, [n]), rang)))
          Stop(n) ->
            Ok(
              workflow.AnswerNow(moved(
                list.filter(waits, fn(one) { one != n }),
                rang,
              )),
            )
          Add(_) -> Ok(workflow.AnswerNow(workflow.Keep(state, [])))
        }
      }),
    )
    |> shire.hears(
      [
        shire.on_fact(
          sent(format),
          from: shire.FromBeginning,
          as_heard: fn(heard) { [#(r(), heard.fact)] },
        ),
      ],
      react: workflow.reacting(fn(state, _, _) { Ok(workflow.Keep(state, [])) }),
    )
    |> shire.timers(
      codec: timers(format),
      fire: workflow.reacting(fn(state, _, timer) {
        let #(waits, rang) = state
        let Ring(n) = timer
        Ok(workflow.Keep(#(waits, list.append(rang, [n])), []))
      }),
    )
  let #(plan, sender_handle) =
    system.plan(origins: origin.codec()) |> system.add(sender)
  let #(plan, handle) = system.add(plan, definition)
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(sender) = system.get(started, sender_handle)
  let assert Ok(flow) = system.get(started, handle)
  #(started, sender, flow)
}

fn minutes(n: Int) -> timestamp.Timestamp {
  timestamp.add(t0(), duration.minutes(n))
}

fn at(n: Int) -> workflow.Deadlines(Timer) {
  workflow.deadline(at: minutes(n), fires: Ring(n))
}

fn order(
  flow: StateMachine(#(List(Int), List(Int)), Command, Timer, Nil, Nil, Origin),
  id: String,
  command: Command,
) -> shire.Answer(Nil, Nil) {
  system.send(flow, contract.id(id), origin.a_test(), command)
}

/// A workflow run waits on a deadline armed in a format its copy cannot
/// read, and on one it can. A move that keeps its timers, a delivery, and
/// the healthy deadline's firing all run; the other deadline parks. A wait
/// declared again replaces the row it cannot read with the deadline as
/// written today, so each deadline fires once.
fn a_timer_the_codec_cannot_read_holds_back_no_move_of_a_workflow(rig: Rig) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let kept = rig.storage(rig, fn(_) { #([], []) })
  let #(_, _, old) = deadlines(rig, backend, Old, kept)
  assert order(old, "c1", Arm(2)) == shire.Applied(Nil)
  let #(_, _, new) = deadlines(rig, backend, Both, kept)
  assert order(new, "c2", Arm(1)) == shire.Applied(Nil)
  let #(system, sender, old) = deadlines(rig, backend, Old, kept)
  // A move that keeps the run's timers, by a command and by a delivery.
  assert order(old, "c3", Add(3)) == shire.Applied(Nil)
  send(sender, "c4", 4)
  let _ = listing.settle(system)
  assert listing.parked(system) == []
  // Both are due: the healthy one fires, the other parks.
  memory.advance(clock, by: duration.minutes(3))
  let _ = listing.settle(system)
  let bad = firing("deadlines", "ring:1;2")
  let assert system.Parked(work.NotWritten(Undecodable(_))) =
    performed(system, clock, bad, 10)
  assert reads.state(new, r()) == Ok(#([2, 1], [2]))
  let assert [system.ParkedWork(work: parked, ..)] = listing.parked(system)
  assert parked == bad
  let assert Ok(watch) = system.watch(system)
  assert watch.parked == 1
  let assert Ok(report) = system.reconcile(system, duration.minutes(1), [])
  assert report.violations == []
  assert reads.state(old, r())
    == Error(storage.Unreadable("not in the old format: ring:1;2"))
  // The wait declared again, with one more deadline: the deadline that did
  // not read is disarmed by its row, its parked firing with it, and armed
  // as written today; the one that fired stays spent.
  assert order(old, "c5", Arm(3)) == shire.Applied(Nil)
  assert listing.parked(system) == []
  let _ = listing.settle(system)
  assert reads.state(old, r()) == Ok(#([2, 1, 3], [2, 1, 3]))
  assert listing.parked(system) == []
  let assert Ok(report) = system.reconcile(system, duration.minutes(1), [])
  assert report.violations == []
}

/// A deadline that fired, its row in a format the copy cannot read: a wait
/// on another deadline at that instant may be the same one, spent, or
/// another, so it writes nothing; every other move runs, and a move that
/// drops the deadline forgets the row.
fn a_spent_deadline_the_codec_cannot_read_holds_back_only_a_wait_on_its_instant(
  rig: Rig,
) {
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let kept = rig.storage(rig, fn(_) { #([], []) })
  let #(first, _, new) = deadlines(rig, backend, Both, kept)
  assert order(new, "c1", Arm(1)) == shire.Applied(Nil)
  memory.advance(clock, by: duration.minutes(2))
  let _ = listing.settle(first)
  assert reads.state(new, r()) == Ok(#([1], [1]))
  let #(system, _, old) = deadlines(rig, backend, Old, kept)
  assert order(old, "c2", Add(0)) == shire.Applied(Nil)
  let written = receiver_written_of(rig, backend, "deadlines")
  assert order(old, "c3", Arm(2))
    == shire.NotWritten(row_unread("not in the old format: ring:1;2"))
  assert receiver_written_of(rig, backend, "deadlines") == written
  // Dropped, the deadline is forgotten; the run waits on the other.
  assert order(old, "c4", Stop(1)) == shire.Applied(Nil)
  assert order(old, "c5", Arm(2)) == shire.Applied(Nil)
  let _ = listing.settle(system)
  assert reads.state(old, r()) == Ok(#([2], [1, 2]))
  assert listing.parked(system) == []
}

/// What a partition `r` of `of` recorded and armed.
fn receiver_written_of(
  rig: Rig,
  backend: Backend,
  of: String,
) -> memory.Snapshot {
  let assert Ok(written) =
    rig.snapshot(
      rig,
      of: backend,
      state_machine: contract.name(of),
      partition: r(),
    )
  written
}

/// A workflow that waits on `Ring(1)` once told `Arm(n)`, and rests when
/// told anything else: resting, nothing of it is armed.
fn waiting(backend: Backend, format: Format, kept: Storage(Nil, Command, Nil)) {
  let definition =
    shire.state_machine(
      named: contract.name("flow"),
      storage: kept,
      evolve: workflow.evolve,
    )
    |> shire.accepts(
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
    |> shire.timers(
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
  let kept = rig.storage(rig, fn(_) { Nil })
  let #(_, before) = waiting(backend, Old, kept)
  assert system.send(before, contract.id("c1"), origin.a_test(), Arm(1))
    == shire.Owed
  let #(after, flow) = waiting(backend, Both, kept)
  assert system.send(flow, contract.id("c2"), origin.a_test(), Stop(1))
    == shire.Applied(Nil)
  assert reads.armed(flow, r()) == Ok([])
  memory.advance(clock, by: duration.minutes(2))
  assert listing.pending(after) == []
  let _ = listing.settle(after)
  assert listing.parked(after) == []
}
