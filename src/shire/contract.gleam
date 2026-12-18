//// A state machine's contract: the handles others use to talk to it. A
//// contract lives in a package of its own per state machine, depended on by
//// whoever talks to that state machine: the commands it accepts, what it
//// answers and what it refuses with (`Inbox`), the facts it announces
//// (`Topic`), and the outside systems a state machine calls (`Outside`). Each
//// handle carries the `Codec` its messages are written with.
////
//// Functions marked internal read a handle for the library and its
//// backends; of them, an author needs only `inbox_name` and `topic_name`,
//// to name a state machine after the handle others import.

import gleam/bit_array
import gleam/int
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}

/// A state machine's name. Two handles of one state machine carry the same
/// name.
pub opaque type Name {
  Name(text: String)
}

/// A state machine's name, from its text.
pub fn name(text: String) -> Name {
  Name(text)
}

/// The text of a state machine's name.
pub fn name_text(name: Name) -> String {
  name.text
}

/// A partition's key: the unit a turn locks and a state belongs to.
pub opaque type Partition {
  Partition(key: String)
}

/// A partition, from its key.
pub fn partition(key: String) -> Partition {
  Partition(key)
}

/// The key of a partition.
pub fn partition_text(partition: Partition) -> String {
  partition.key
}

/// The id of one command in its partition. Sending the same id with the
/// same content again answers as the first time; with other content, it is
/// a conflict.
///
/// An id is either one a caller gives (`id`) or one the library derives for
/// a piece of work it performs: they are different constructors, so no id a
/// caller gives can be a derived one, whatever its text.
pub opaque type Id {
  /// A caller's id.
  Given(text: String)
  /// The id of the delivery of the `seq`th line of `partition` of `of` to
  /// the state machine `reader`, in a turn of its partition `into`.
  Delivery(
    reader: Name,
    of: Name,
    partition: Partition,
    seq: Int,
    into: Partition,
  )
  /// The id of the firing of an instance of a timer: the `generation`th
  /// arming of the timer whose key is `signal` in `partition` of `of`.
  Firing(of: Name, partition: Partition, signal: String, generation: Int)
  /// The id of the outside call written as the `seq`th line of `partition`
  /// of `of`: what its performer is given, and its result is stored under.
  Call(of: Name, partition: Partition, seq: Int)
}

/// A caller's id, from its text.
pub fn id(text: String) -> Id {
  Given(text)
}

/// A text that names this id and no other, for a store's key or an
/// outside system's idempotency: two ids have the same key exactly when
/// they are equal.
pub fn id_key(id: Id) -> String {
  case id {
    Given(text) -> "id:" <> text
    Delivery(reader:, of:, partition:, seq:, into:) ->
      "shire:delivery:"
      <> field(reader.text)
      <> field(of.text)
      <> field(partition.key)
      <> field(into.key)
      <> int.to_string(seq)
    Firing(of:, partition:, signal:, generation:) ->
      "shire:firing:"
      <> field(of.text)
      <> field(partition.key)
      <> field(signal)
      <> int.to_string(generation)
    Call(of:, partition:, seq:) ->
      "shire:call:"
      <> field(of.text)
      <> field(partition.key)
      <> int.to_string(seq)
  }
}

/// Internal: the id whose key (`id_key`) is `key`, for a store that keeps
/// ids by their keys.
@internal
pub fn id_from_key(key: String) -> Result(Id, Nil) {
  let read = case key {
    "id:" <> text -> Ok(Given(text))
    "shire:delivery:" <> rest -> {
      use #(reader, rest) <- result.try(take_field(rest))
      use #(of, rest) <- result.try(take_field(rest))
      use #(partition, rest) <- result.try(take_field(rest))
      use #(into, rest) <- result.try(take_field(rest))
      use seq <- result.map(int.parse(rest))
      Delivery(
        Name(reader),
        Name(of),
        Partition(partition),
        seq,
        Partition(into),
      )
    }
    "shire:firing:" <> rest -> {
      use #(of, rest) <- result.try(take_field(rest))
      use #(partition, rest) <- result.try(take_field(rest))
      use #(signal, rest) <- result.try(take_field(rest))
      use generation <- result.map(int.parse(rest))
      Firing(Name(of), Partition(partition), signal, generation)
    }
    "shire:call:" <> rest -> {
      use #(of, rest) <- result.try(take_field(rest))
      use #(partition, rest) <- result.try(take_field(rest))
      use seq <- result.map(int.parse(rest))
      Call(Name(of), Partition(partition), seq)
    }
    _ -> Error(Nil)
  }
  // Only a key written by `id_key`: one id, one key.
  use id <- result.try(read)
  case id_key(id) == key {
    True -> Ok(id)
    False -> Error(Nil)
  }
}

/// The first field of a key, and the rest of it.
fn take_field(text: String) -> Result(#(String, String), Nil) {
  use #(size, rest) <- result.try(string.split_once(text, ":"))
  use size <- result.try(int.parse(size))
  let bytes = bit_array.from_string(rest)
  use field <- result.try(bit_array.slice(bytes, 0, size))
  use rest <- result.try(bit_array.slice(
    bytes,
    size,
    bit_array.byte_size(bytes) - size,
  ))
  use field <- result.try(bit_array.to_string(field))
  use rest <- result.map(bit_array.to_string(rest))
  #(field, rest)
}

/// A text as a field of a key: its length in bytes, then itself, so the
/// fields of a key are read back in one way only.
fn field(text: String) -> String {
  int.to_string(bit_array.byte_size(bit_array.from_string(text))) <> ":" <> text
}

/// Internal: the id of the delivery of a line to a reader, in a turn of
/// the reader's partition `into`.
@internal
pub fn delivery_id(
  reader reader: Name,
  of of: Name,
  partition partition: Partition,
  seq seq: Int,
  into into: Partition,
) -> Id {
  Delivery(reader:, of:, partition:, seq:, into:)
}

/// Internal: the id of the outside call written as the `seq`th line of
/// `partition` of `of`.
@internal
pub fn call_id(
  of of: Name,
  partition partition: Partition,
  seq seq: Int,
) -> Id {
  Call(of:, partition:, seq:)
}

/// Internal: the call an id names, if it is the id of one: the line of
/// the state machine that made it, `#(of, partition, seq)`.
@internal
pub fn call_of(id: Id) -> Result(#(Name, Partition, Int), Nil) {
  case id {
    Call(of:, partition:, seq:) -> Ok(#(of, partition, seq))
    _ -> Error(Nil)
  }
}

/// Internal: the id of the firing of an instance of a timer.
@internal
pub fn firing_id(
  of of: Name,
  partition partition: Partition,
  signal signal: String,
  generation generation: Int,
) -> Id {
  Firing(of:, partition:, signal:, generation:)
}

/// How a value is written as text and read back. `decode(encode(a))` must
/// give `a` back. A codec reads every format its type was ever written in
/// and writes the latest, which may write an existing value anew: the
/// library matches a command sent again, and a timer, by the value it
/// reads back, never by its text.
pub type Codec(a) {
  Codec(encode: fn(a) -> String, decode: fn(String) -> Result(a, DecodeError))
}

/// Why a text did not decode.
pub type DecodeError {
  DecodeError(reason: String)
}

/// What a state machine accepts, what it answers an accepted command with when
/// it was asked, and what it refuses with. A command names its own partition
/// through its inbox, so a caller cannot send it to the wrong partition; and an
/// asker reads the answer and the refusal with the codecs the inbox carries, so
/// it cannot pair an inbox with the wrong answer type.
pub opaque type Inbox(command, answer, refusal) {
  Inbox(
    of: Name,
    commands: Codec(command),
    key: fn(command) -> Partition,
    answers: Codec(answer),
    refusals: Codec(refusal),
  )
}

/// The inbox of the state machine `of`: its commands are written with
/// `commands` and belong to the partition `key` names. An inbox has one
/// command type; its codec owns every format a command was ever written
/// in, reading them all and writing the latest. It answers and refuses
/// with nothing (`Nil`) until `answering` and `refusing` say how its
/// answers and refusals are written: a state machine that only takes what it is
/// told writes no codec it never uses.
pub fn inbox(
  of of: Name,
  commands commands: Codec(command),
  key key: fn(command) -> Partition,
) -> Inbox(command, Nil, Nil) {
  Inbox(of:, commands:, key:, answers: nothing(), refusals: nothing())
}

/// The inbox, answering an accepted command with an answer written with
/// `answers`.
pub fn answering(
  inbox: Inbox(command, Nil, refusal),
  with answers: Codec(answer),
) -> Inbox(command, answer, refusal) {
  let Inbox(of:, commands:, key:, refusals:, ..) = inbox
  Inbox(of:, commands:, key:, answers:, refusals:)
}

/// The inbox, refusing a command with a refusal written with `refusals`.
pub fn refusing(
  inbox: Inbox(command, answer, Nil),
  with refusals: Codec(refusal),
) -> Inbox(command, answer, refusal) {
  let Inbox(of:, commands:, key:, answers:, ..) = inbox
  Inbox(of:, commands:, key:, answers:, refusals:)
}

/// Nothing, written as nothing: the codec of a type with one value, as the
/// answers and refusals of an inbox that has none.
pub fn nothing() -> Codec(Nil) {
  Codec(encode: fn(_) { "" }, decode: fn(text) {
    case text {
      "" -> Ok(Nil)
      _ -> Error(DecodeError("not nothing: " <> text))
    }
  })
}

/// The state machine an inbox belongs to. The inbox owns the name, since it
/// is what senders import: a definition that accepts it states the name
/// once by reading it here, `shire.state_machine(named: inbox_name(inbox()),
/// ..)`. A definition named otherwise does not start
/// (`system.InboxOfAnotherName`).
@internal
pub fn inbox_name(inbox: Inbox(command, answer, refusal)) -> Name {
  inbox.of
}

/// The codec of an inbox's commands: what a sender's tells and asks are
/// written with.
pub fn inbox_commands(
  inbox: Inbox(command, answer, refusal),
) -> Codec(command) {
  inbox.commands
}

/// Internal: the partition each command of an inbox belongs to.
@internal
pub fn inbox_key(
  inbox: Inbox(command, answer, refusal),
) -> fn(command) -> Partition {
  inbox.key
}

/// The codec of an inbox's answers: what its answer lines are written
/// with.
pub fn inbox_answers(inbox: Inbox(command, answer, refusal)) -> Codec(answer) {
  inbox.answers
}

/// The codec of an inbox's refusals: what its records and answer lines
/// keep a refusal as.
pub fn inbox_refusals(
  inbox: Inbox(command, answer, refusal),
) -> Codec(refusal) {
  inbox.refusals
}

/// What an asker hears back from an ask: the receiver's answer, its
/// refusal, or that a person passed the ask over, who and why, so the
/// receiver never decided it. A caller of an outside hears the same of its
/// call (`Reply(output, Uncertain)`): the outside's output, its
/// uncertainty, or that a person passed the call over.
pub type Reply(answer, refusal) {
  /// The receiver accepted it, with this answer; or the outside's output.
  Answered(answer: answer)
  /// The receiver refused it; or the outside did not say for certain.
  Refused(refusal: refusal)
  /// A person skipped the ask or the call where it was parked.
  PassedOver(by: String, because: String)
}

/// A place in the order a state machine's lines were committed: where a read of
/// one of its topics resumes. Positions of one state machine are ordered as its
/// lines were committed, the order every reader reads them in. Written as
/// text to be kept (`position_text`).
pub opaque type Position {
  Position(tx: Int, partition: String, seq: Int)
}

/// The position before every line.
pub fn beginning() -> Position {
  Position(tx: 0, partition: "", seq: 0)
}

/// A text that names a position, to keep it and read it back with
/// `position_from_text`.
pub fn position_text(position: Position) -> String {
  int.to_string(position.tx)
  <> ":"
  <> int.to_string(position.seq)
  <> ":"
  <> position.partition
}

/// The position a text names (`position_text`).
pub fn position_from_text(text: String) -> Result(Position, Nil) {
  use #(tx, rest) <- result.try(string.split_once(text, ":"))
  use #(seq, partition) <- result.try(string.split_once(rest, ":"))
  use tx <- result.try(int.parse(tx))
  use seq <- result.try(int.parse(seq))
  case tx >= 0 && seq >= 0 {
    True -> Ok(Position(tx:, partition:, seq:))
    False -> Error(Nil)
  }
}

/// Internal: a position from its parts, as a backend orders lines.
@internal
pub fn position(
  tx tx: Int,
  partition partition: String,
  seq seq: Int,
) -> Position {
  Position(tx:, partition:, seq:)
}

/// Internal: the parts of a position.
@internal
pub fn position_parts(position: Position) -> #(Int, String, Int) {
  #(position.tx, position.partition, position.seq)
}

/// A fact and its envelope: the partition whose turn announced it, the
/// time of that turn by the backend's clock, and its position in its
/// state machine's lines.
pub type Envelope(fact) {
  Envelope(fact: fact, from: Partition, at: Timestamp, position: Position)
}

/// A kind of fact a state machine announces.
pub opaque type Topic(fact) {
  Topic(of: Name, kind: String, codec: Codec(fact))
}

/// The facts of `kind` the state machine `of` announces, written with `codec`.
/// A topic has one fact type; its codec owns every format a fact was ever
/// written in, reading them all and writing the latest. A fact's line is in the
/// outbox of the partition whose turn announced it: that is the partition it
/// comes from.
pub fn topic(
  of of: Name,
  kind kind: String,
  codec codec: Codec(fact),
) -> Topic(fact) {
  Topic(of:, kind:, codec:)
}

/// The state machine that announces a topic: the name a state machine with
/// no inbox takes, if it announces.
@internal
pub fn topic_name(topic: Topic(fact)) -> Name {
  topic.of
}

/// Internal: a topic's kind.
@internal
pub fn topic_kind(topic: Topic(fact)) -> String {
  topic.kind
}

/// The codec of a topic's facts: what its lines are written with.
pub fn topic_codec(topic: Topic(fact)) -> Codec(fact) {
  topic.codec
}

/// A system outside the library that a state machine calls with an `input` and
/// that gives back an `output`, or fails, certainly not having performed
/// the call, for a reason of type `failure`; and how long one call of it
/// may take.
pub opaque type Outside(input, output, failure) {
  Outside(
    called: String,
    input: Codec(input),
    output: Codec(output),
    failures: Codec(failure),
    patience: Duration,
  )
}

/// The outside system `called`, taking inputs written with `input` and
/// giving outputs written with `output`, one call of which may take as
/// long as `patience`, from the moment it is begun until its result is
/// stored. A call is performed at most once: no other copy takes it while
/// its patience runs, and a call that has no result when its patience
/// lapses has an uncertain one (`Uncertain`). It fails with `Nil` until
/// `failing` gives it a type of failures.
pub fn outside(
  called called: String,
  input input: Codec(input),
  output output: Codec(output),
  patience patience: Duration,
) -> Outside(input, output, Nil) {
  Outside(called:, input:, output:, failures: nothing(), patience:)
}

/// The same outside, failing with reasons written with `with`: what it
/// says when it certainly did not perform a call.
pub fn failing(
  outside: Outside(input, output, Nil),
  with failures: Codec(failure),
) -> Outside(input, output, failure) {
  let Outside(called:, input:, output:, patience:, ..) = outside
  Outside(called:, input:, output:, failures:, patience:)
}

/// Internal: what an outside system is called.
@internal
pub fn outside_called(outside: Outside(input, output, failure)) -> String {
  outside.called
}

/// Internal: how long one call of an outside system may take.
@internal
pub fn outside_patience(outside: Outside(input, output, failure)) -> Duration {
  outside.patience
}

/// The codec of an outside system's input: what a call's line is written
/// with.
pub fn outside_input(outside: Outside(input, output, failure)) -> Codec(input) {
  outside.input
}

/// The codec of an outside system's output: what its result is read with.
pub fn outside_output(
  outside: Outside(input, output, failure),
) -> Codec(output) {
  outside.output
}

/// The codec of an outside system's failures.
pub fn outside_failures(
  outside: Outside(input, output, failure),
) -> Codec(failure) {
  outside.failures
}

/// Why a call did not come to its output.
pub type NotDone(failure) {
  /// The outside certainly did not perform it, for this reason. Only the
  /// outside can say so: the library never knows that a call was not
  /// performed.
  Failed(failure)
  /// Not known whether it was performed: the outside said so, or what
  /// performed it crashed, or its patience lapsed with no result stored.
  Uncertain(reason: String)
}

/// Internal: a call's result that did not come to its output, as one text
/// kept with the call's answer: a failure as its codec wrote it, or an
/// uncertainty with its reason.
@internal
pub fn not_done_text(not_done: NotDone(String)) -> String {
  case not_done {
    Failed(failure) -> "failed:" <> failure
    Uncertain(reason) -> "uncertain:" <> reason
  }
}

/// Internal: the text `not_done_text` wrote, read back.
@internal
pub fn not_done_from_text(
  text: String,
) -> Result(NotDone(String), DecodeError) {
  case text {
    "failed:" <> failure -> Ok(Failed(failure))
    "uncertain:" <> reason -> Ok(Uncertain(reason))
    _ -> Error(DecodeError("not a call that did not come to its output"))
  }
}
