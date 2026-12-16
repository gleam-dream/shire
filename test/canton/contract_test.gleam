import canton/contract.{type Partition, Codec, DecodeError}
import gleam/int
import gleam/list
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
      commands: command_codec(),
      key: key,
    )
    |> contract.answering(
      with: Codec(encode: int.to_string, decode: fn(_) { Ok(0) }),
    )
    |> contract.refusing(
      with: Codec(encode: fn(_) { "no" }, decode: fn(_) { Ok(Nil) }),
    )
  assert contract.inbox_key(inbox)(Add("t7", 1)) == contract.partition("t7")
  assert contract.inbox_name(inbox) == contract.name("tabs")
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

pub fn a_topic_names_its_owner_and_kind_test() {
  let topic =
    contract.topic(
      of: contract.name("tabs"),
      kind: "added",
      codec: command_codec(),
    )
  assert contract.topic_kind(topic) == "added"
  assert contract.topic_name(topic) == contract.name("tabs")
}

pub fn an_id_is_read_back_from_its_key_test() {
  let ids = [
    contract.id("c1"),
    contract.id(""),
    contract.id("canton:call:1:a1:b7"),
    contract.delivery_id(
      reader: contract.name("x:y"),
      of: contract.name("tabs"),
      partition: contract.partition("t:1"),
      seq: 12,
      into: contract.partition("a:b"),
    ),
    contract.delivery_id(
      reader: contract.name("é"),
      of: contract.name("é"),
      partition: contract.partition(""),
      seq: 3,
      into: contract.partition("é"),
    ),
    contract.firing_id(
      of: contract.name("tabs"),
      partition: contract.partition("t1"),
      signal: "remind|t1",
      generation: 2,
    ),
    contract.call_id(
      of: contract.name("tabs"),
      partition: contract.partition("t:1"),
      seq: 4,
    ),
  ]
  list.each(ids, fn(id) {
    assert contract.id_from_key(contract.id_key(id)) == Ok(id)
  })
  assert contract.id_from_key("nonsense") == Error(Nil)
  assert contract.id_from_key("canton:call:3:abc") == Error(Nil)
  assert contract.id_from_key("canton:call:9:abc1") == Error(Nil)
}
