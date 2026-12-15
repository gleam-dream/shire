//// A context's contract: the handles others use to talk to it. A contract
//// lives in a package of its own per context, depended on by whoever talks
//// to that context: the commands it accepts, what it answers and what it
//// refuses with (`Inbox`), the facts it announces (`Topic`), and the
//// outside systems a context calls (`Outside`). Each handle carries the
//// `Codec` its messages are written with.
////
//// Functions marked internal read a handle for the library and its
//// backends; an author never needs them.

import gleam/bit_array
import gleam/int

/// A context's name. Two handles of one context carry the same name.
pub opaque type Name {
  Name(text: String)
}

/// A context's name, from its text.
pub fn name(text: String) -> Name {
  Name(text)
}

/// The text of a context's name.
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
  /// the context `reader`.
  Delivery(reader: Name, of: Name, partition: Partition, seq: Int)
  /// The id of the `seq`th line of `partition` of `of`, a call of an
  /// outside system: what its performer is given, and what the turn of its
  /// result runs under.
  Calling(of: Name, partition: Partition, seq: Int)
  /// The id of the firing of an instance of a timer: the `generation`th
  /// arming of the timer of `command` in `partition` of `of`.
  Firing(of: Name, partition: Partition, command: String, generation: Int)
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
    Delivery(reader:, of:, partition:, seq:) ->
      "canton:delivery:"
      <> field(reader.text)
      <> field(of.text)
      <> field(partition.key)
      <> int.to_string(seq)
    Calling(of:, partition:, seq:) ->
      "canton:call:"
      <> field(of.text)
      <> field(partition.key)
      <> int.to_string(seq)
    Firing(of:, partition:, command:, generation:) ->
      "canton:firing:"
      <> field(of.text)
      <> field(partition.key)
      <> field(command)
      <> int.to_string(generation)
  }
}

/// A text as a field of a key: its length in bytes, then itself, so the
/// fields of a key are read back in one way only.
fn field(text: String) -> String {
  int.to_string(bit_array.byte_size(bit_array.from_string(text))) <> ":" <> text
}

/// Internal: the id of the delivery of a line to a reader.
@internal
pub fn delivery_id(
  reader reader: Name,
  of of: Name,
  partition partition: Partition,
  seq seq: Int,
) -> Id {
  Delivery(reader:, of:, partition:, seq:)
}

/// Internal: the id of a call of an outside system.
@internal
pub fn call_id(
  of of: Name,
  partition partition: Partition,
  seq seq: Int,
) -> Id {
  Calling(of:, partition:, seq:)
}

/// Internal: the id of the firing of an instance of a timer.
@internal
pub fn firing_id(
  of of: Name,
  partition partition: Partition,
  command command: String,
  generation generation: Int,
) -> Id {
  Firing(of:, partition:, command:, generation:)
}

/// How a value is written as text and read back. `decode(encode(a))` must
/// give `a` back, and `encode` must say all of `a`: equal values encode
/// equally, and the dedupe compares the encodings of commands.
pub type Codec(a) {
  Codec(encode: fn(a) -> String, decode: fn(String) -> Result(a, DecodeError))
}

/// Why a text did not decode.
pub type DecodeError {
  DecodeError(reason: String)
}

/// What a context accepts, what it answers an accepted command with when it
/// was asked, and what it refuses with. A command names its own partition
/// through its inbox, so a caller cannot send it to the wrong partition;
/// and an asker reads the answer and the refusal with the codecs the inbox
/// carries, so it cannot pair an inbox with the wrong answer type.
pub opaque type Inbox(command, answer, refusal) {
  Inbox(
    of: Name,
    version: Int,
    commands: Codec(command),
    key: fn(command) -> Partition,
    answers: Codec(answer),
    refusals: Codec(refusal),
  )
}

/// The inbox of the context `of`, at `version`: its commands are written
/// with `commands` and belong to the partition `key` names; its answers are
/// written with `answers` and its refusals with `refusals`.
pub fn inbox(
  of of: Name,
  version version: Int,
  commands commands: Codec(command),
  key key: fn(command) -> Partition,
  answers answers: Codec(answer),
  refusals refusals: Codec(refusal),
) -> Inbox(command, answer, refusal) {
  Inbox(of:, version:, commands:, key:, answers:, refusals:)
}

/// Internal: the context an inbox belongs to.
@internal
pub fn inbox_name(inbox: Inbox(command, answer, refusal)) -> Name {
  inbox.of
}

/// Internal: an inbox's version.
@internal
pub fn inbox_version(inbox: Inbox(command, answer, refusal)) -> Int {
  inbox.version
}

/// Internal: the codec of an inbox's commands.
@internal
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

/// Internal: the codec of an inbox's answers.
@internal
pub fn inbox_answers(inbox: Inbox(command, answer, refusal)) -> Codec(answer) {
  inbox.answers
}

/// Internal: the codec of an inbox's refusals.
@internal
pub fn inbox_refusals(
  inbox: Inbox(command, answer, refusal),
) -> Codec(refusal) {
  inbox.refusals
}

/// A kind of fact a context announces.
pub opaque type Topic(fact) {
  Topic(
    of: Name,
    kind: String,
    version: Int,
    codec: Codec(fact),
    about: fn(fact) -> Partition,
  )
}

/// The facts of `kind` the context `of` announces, at `version`, written
/// with `codec`, each about the partition `about` names.
pub fn topic(
  of of: Name,
  kind kind: String,
  version version: Int,
  codec codec: Codec(fact),
  about about: fn(fact) -> Partition,
) -> Topic(fact) {
  Topic(of:, kind:, version:, codec:, about:)
}

/// Internal: the context that announces a topic.
@internal
pub fn topic_name(topic: Topic(fact)) -> Name {
  topic.of
}

/// Internal: a topic's kind.
@internal
pub fn topic_kind(topic: Topic(fact)) -> String {
  topic.kind
}

/// Internal: a topic's version.
@internal
pub fn topic_version(topic: Topic(fact)) -> Int {
  topic.version
}

/// Internal: a topic's codec.
@internal
pub fn topic_codec(topic: Topic(fact)) -> Codec(fact) {
  topic.codec
}

/// Internal: the partition each fact of a topic is about.
@internal
pub fn topic_about(topic: Topic(fact)) -> fn(fact) -> Partition {
  topic.about
}

/// A system outside the library that a context calls with an `input` and
/// that gives back an `output`.
pub opaque type Outside(input, output) {
  Outside(called: String, input: Codec(input), output: Codec(output))
}

/// The outside system `called`, taking inputs written with `input` and
/// giving outputs written with `output`.
pub fn outside(
  called called: String,
  input input: Codec(input),
  output output: Codec(output),
) -> Outside(input, output) {
  Outside(called:, input:, output:)
}

/// Internal: what an outside system is called.
@internal
pub fn outside_called(outside: Outside(input, output)) -> String {
  outside.called
}

/// Internal: the codec of an outside system's input.
@internal
pub fn outside_input(outside: Outside(input, output)) -> Codec(input) {
  outside.input
}

/// Internal: the codec of an outside system's output.
@internal
pub fn outside_output(outside: Outside(input, output)) -> Codec(output) {
  outside.output
}

/// An outside call whose result is not known: it may or may not have
/// happened.
pub type Uncertain {
  Uncertain(reason: String)
}
