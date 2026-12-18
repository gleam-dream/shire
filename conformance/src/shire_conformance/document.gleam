//// A document storage keeps a partition's whole state as the text its
//// codec writes, on whichever backend the system starts on; a partition
//// with no document is in the state its storage names for it, knowing
//// its partition.

import gleam/int
import gleam/string
import gleam/time/timestamp
import shire.{Applied, Refused}
import shire/contract.{type Codec, type Partition, Codec, DecodeError}
import shire/memory
import shire/storage
import shire/system
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/origin

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(a_partition_with_no_document_is_born_knowing_its_partition),
    scenario.of(a_document_keeps_what_the_turns_lead_to),
    scenario.of(a_document_is_the_text_its_codec_wrote),
    scenario.of(a_turn_that_changes_nothing_writes_no_document),
  ]
}

/// A tally: the partition it was born in, and what was added to it.
type Tally {
  Tally(born: String, total: Int)
}

/// Add to a partition's tally; a negative amount is refused, and nothing
/// changes for nothing.
type Add {
  Add(partition: String, amount: Int)
}

type Negative {
  Negative
}

fn born(partition: Partition) -> Tally {
  Tally(born: contract.partition_text(partition), total: 0)
}

/// The tally as text: its birth and its total.
fn tallies() -> Codec(Tally) {
  Codec(
    encode: fn(tally: Tally) { tally.born <> "=" <> int.to_string(tally.total) },
    decode: fn(text) {
      case string.split_once(text, "=") {
        Ok(#(born, total)) ->
          case int.parse(total) {
            Ok(total) -> Ok(Tally(born:, total:))
            Error(Nil) -> Error(DecodeError("not a total: " <> total))
          }
        Error(Nil) -> Error(DecodeError("not a tally: " <> text))
      }
    },
  )
}

/// A codec of tallies that reads no text: the one a turn would need to
/// read a document written by `tallies`.
fn unreadable() -> Codec(Tally) {
  Codec(..tallies(), decode: fn(text) {
    Error(DecodeError("cannot read: " <> text))
  })
}

fn inbox() {
  contract.inbox(
    of: contract.name("tallies"),
    commands: Codec(
      encode: fn(add: Add) { add.partition <> "|" <> int.to_string(add.amount) },
      decode: fn(text) {
        case string.split_once(text, "|") {
          Ok(#(partition, amount)) ->
            case int.parse(amount) {
              Ok(amount) -> Ok(Add(partition, amount))
              Error(Nil) -> Error(DecodeError("not an amount: " <> amount))
            }
          Error(Nil) -> Error(DecodeError("not an addition: " <> text))
        }
      },
    ),
    key: fn(add: Add) { contract.partition(add.partition) },
  )
  |> contract.refusing(
    with: Codec(encode: fn(_) { "negative" }, decode: fn(_) { Ok(Negative) }),
  )
}

fn tallying(codec: Codec(Tally)) {
  shire.state_machine(
    named: contract.name("tallies"),
    storage: storage.document(codec:, initial: born),
    evolve: fn(tally: Tally, amount) {
      Tally(..tally, total: tally.total + amount)
    },
  )
  |> shire.accepts(
    inbox(),
    decide: shire.plain(fn(_tally, add: Add) {
      case add.amount {
        0 -> Ok([])
        amount if amount < 0 -> Error(Negative)
        amount -> Ok([amount])
      }
    }),
  )
}

fn started(backend, codec) {
  let #(plan, handle) =
    system.plan(origins: origin.codec()) |> system.add(tallying(codec))
  let assert Ok(running) = system.start(plan, on: backend)
  let assert Ok(tallies) = system.get(running, handle)
  tallies
}

fn clock() {
  memory.clock(at: timestamp.from_unix_seconds(0))
}

fn a_partition_with_no_document_is_born_knowing_its_partition(rig: Rig) {
  let tallies = started(rig.backend(rig, clock()), tallies())
  let assert Ok(read) = system.read(tallies, contract.partition("north"))
  assert read.state == Tally(born: "north", total: 0)
}

fn a_document_keeps_what_the_turns_lead_to(rig: Rig) {
  let tallies = started(rig.backend(rig, clock()), tallies())
  let send = fn(id, add) {
    system.send(tallies, contract.id(id), origin.a_test(), add)
  }
  assert send("a", Add("north", 3)) == Applied(Nil)
  assert send("b", Add("north", 4)) == Applied(Nil)
  assert send("c", Add("north", -1)) == Refused(Negative)
  assert send("d", Add("south", 5)) == Applied(Nil)
  let assert Ok(north) = system.read(tallies, contract.partition("north"))
  assert north.state == Tally(born: "north", total: 7)
  let assert Ok(south) = system.read(tallies, contract.partition("south"))
  assert south.state == Tally(born: "south", total: 5)
}

fn a_document_is_the_text_its_codec_wrote(rig: Rig) {
  let backend = rig.backend(rig, clock())
  let tallies = started(backend, tallies())
  assert system.send(tallies, contract.id("a"), origin.a_test(), Add("n", 2))
    == Applied(Nil)
  // The same state machine, with a codec that reads nothing: what was kept is
  // text, read back with the codec of the day.
  let blind = started(backend, unreadable())
  let assert Error(storage.Unreadable(reason)) =
    system.read(blind, contract.partition("n"))
  assert reason == "cannot read: n=2"
  // A partition with no document needs no reading.
  let assert Ok(empty) = system.read(blind, contract.partition("m"))
  assert empty.state == Tally(born: "m", total: 0)
}

fn a_turn_that_changes_nothing_writes_no_document(rig: Rig) {
  let backend = rig.backend(rig, clock())
  let tallies = started(backend, tallies())
  assert system.send(tallies, contract.id("a"), origin.a_test(), Add("n", 0))
    == Applied(Nil)
  let blind = started(backend, unreadable())
  let assert Ok(read) = system.read(blind, contract.partition("n"))
  assert read.state == Tally(born: "n", total: 0)
}
