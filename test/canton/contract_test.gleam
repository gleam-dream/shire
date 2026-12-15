import canton/contract.{type Partition, Codec, DecodeError}
import gleam/int
import gleam/result

type Command {
  Add(tab: String, amount: Int)
}

fn command_codec() -> contract.Codec(Command) {
  Codec(
    encode: fn(command: Command) {
      command.tab <> "/" <> int.to_string(command.amount)
    },
    decode: fn(text) {
      case text {
        "" -> Error(DecodeError("empty"))
        _ -> Ok(Add(text, 0))
      }
    },
  )
}

fn key(command: Command) -> Partition {
  contract.partition(command.tab)
}

pub fn handles_keep_their_text_test() {
  assert contract.name_text(contract.name("tabs")) == "tabs"
  assert contract.partition_text(contract.partition("t1")) == "t1"
  assert contract.id("c1") == contract.id("c1")
  assert contract.id("c1") != contract.id("c2")
  assert contract.id_key(contract.id("c1"))
    != contract.id_key(contract.id("c2"))

  assert contract.name("tabs") == contract.name("tabs")
  assert contract.partition("t1") != contract.partition("t2")
}

pub fn an_inbox_names_the_partition_of_each_command_test() {
  let inbox =
    contract.inbox(
      of: contract.name("tabs"),
      version: 2,
      commands: command_codec(),
      key: key,
      answers: Codec(encode: int.to_string, decode: fn(_) { Ok(0) }),
      refusals: Codec(encode: fn(_) { "no" }, decode: fn(_) { Ok(Nil) }),
    )
  assert contract.inbox_key(inbox)(Add("t7", 1)) == contract.partition("t7")
  assert contract.inbox_name(inbox) == contract.name("tabs")
  assert contract.inbox_version(inbox) == 2
  assert { contract.inbox_commands(inbox).encode }(Add("t7", 3)) == "t7/3"
  // The inbox carries what it answers and refuses with.
  assert { contract.inbox_answers(inbox).encode }(42) == "42"
  assert { contract.inbox_refusals(inbox).decode }("no") == Ok(Nil)
}

pub fn a_codec_decodes_with_a_typed_error_test() {
  let codec = command_codec()
  assert codec.decode("") == Error(DecodeError("empty"))
  assert codec.decode("x") |> result.is_ok
}

pub fn a_topic_names_the_partition_a_fact_is_about_test() {
  let topic =
    contract.topic(
      of: contract.name("tabs"),
      kind: "added",
      version: 1,
      codec: command_codec(),
      about: key,
    )
  assert contract.topic_kind(topic) == "added"
  assert contract.topic_version(topic) == 1
  assert contract.topic_name(topic) == contract.name("tabs")
  assert contract.topic_about(topic)(Add("t2", 1)) == contract.partition("t2")
}
