//// A context's contract: the handles others use to talk to it. A contract
//// lives in a package of its own per context, depended on by whoever talks
//// to that context: the commands it accepts (`Inbox`), the facts it
//// announces (`Topic`), what an ask of it is answered with (`Answers`), and
//// the outside systems a context calls (`Outside`). Each handle carries the
//// `Codec` its messages are written with.
////
//// Functions marked internal read a handle for the library and its
//// backends; an author never needs them.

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

/// The id a caller gives one command. Sending the same id with the same
/// content again answers as the first time; with other content, it is a
/// conflict.
pub opaque type Id {
  Id(text: String)
}

/// An id, from its text.
pub fn id(text: String) -> Id {
  Id(text)
}

/// The text of an id.
pub fn id_text(id: Id) -> String {
  id.text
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

/// The commands a context accepts. A command names its own partition
/// through its inbox, so a caller cannot send it to the wrong partition.
pub opaque type Inbox(command) {
  Inbox(
    of: Name,
    version: Int,
    codec: Codec(command),
    key: fn(command) -> Partition,
  )
}

/// The inbox of the context `of`, at `version`, whose commands are written
/// with `codec` and belong to the partition `key` names.
pub fn inbox(
  of of: Name,
  version version: Int,
  codec codec: Codec(command),
  key key: fn(command) -> Partition,
) -> Inbox(command) {
  Inbox(of:, version:, codec:, key:)
}

/// Internal: the context an inbox belongs to.
@internal
pub fn inbox_name(inbox: Inbox(command)) -> Name {
  inbox.of
}

/// Internal: an inbox's version.
@internal
pub fn inbox_version(inbox: Inbox(command)) -> Int {
  inbox.version
}

/// Internal: an inbox's codec.
@internal
pub fn inbox_codec(inbox: Inbox(command)) -> Codec(command) {
  inbox.codec
}

/// Internal: the partition each command of an inbox belongs to.
@internal
pub fn inbox_key(inbox: Inbox(command)) -> fn(command) -> Partition {
  inbox.key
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

/// What an ask is answered with, or refused with.
pub opaque type Answers(answer, refusal) {
  Answers(answer: Codec(answer), refusal: Codec(refusal))
}

/// Answers written with `answer`, and refusals written with `refusal`.
pub fn answers(
  answer answer: Codec(answer),
  refusal refusal: Codec(refusal),
) -> Answers(answer, refusal) {
  Answers(answer:, refusal:)
}

/// Internal: the codec of an answer.
@internal
pub fn answers_answer(answers: Answers(answer, refusal)) -> Codec(answer) {
  answers.answer
}

/// Internal: the codec of a refusal of an ask.
@internal
pub fn answers_refusal(answers: Answers(answer, refusal)) -> Codec(refusal) {
  answers.refusal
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
