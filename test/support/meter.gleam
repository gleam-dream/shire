//// Test support: a meter that a reading moves on, one partition per meter,
//// in a context of any name. Each reading is announced as that context's
//// own fact and told to the ledger; a reading of nothing or less is
//// refused. A note tells the ledger any entry.

import canton.{Accept, Decider, Refuse}
import canton/contract.{type Codec, type Inbox, type Topic, Codec, DecodeError}
import canton/storage.{type Storage}
import gleam/int
import gleam/string
import support/codecs
import support/ledger

pub type Meter {
  Meter(total: Int, readings: Int)
}

pub type Command {
  Read(meter: String, amount: Int)
  Note(meter: String, entry: String)
}

pub type Change {
  Moved(amount: Int)
}

pub type Refusal {
  NotPositive
}

pub fn initial() -> Meter {
  Meter(0, 0)
}

pub fn commands() -> Codec(Command) {
  Codec(
    encode: fn(command) {
      case command {
        Read(meter, amount) -> "read|" <> meter <> "|" <> int.to_string(amount)
        Note(meter, entry) -> "note|" <> meter <> "|" <> entry
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["read", meter, amount] ->
          case int.parse(amount) {
            Ok(amount) -> Ok(Read(meter, amount))
            Error(Nil) -> Error(DecodeError("not an amount: " <> amount))
          }
        ["note", meter, entry] -> Ok(Note(meter, entry))
        _ -> Error(DecodeError("not a command: " <> text))
      }
    },
  )
}

pub fn inbox(name: String) -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: contract.name(name),
    version: 1,
    commands: commands(),
    key: fn(command: Command) { contract.partition(command.meter) },
    answers: codecs.nothing(),
    refusals: Codec(encode: fn(_) { "not-positive" }, decode: fn(text) {
      case text {
        "not-positive" -> Ok(NotPositive)
        _ -> Error(DecodeError("not a refusal: " <> text))
      }
    }),
  )
}

/// The readings the meter context `name` took: the meter and the amount.
pub fn moved(name: String) -> Topic(#(String, Int)) {
  contract.topic(
    of: contract.name(name),
    kind: "moved",
    version: 1,
    codec: Codec(
      encode: fn(fact: #(String, Int)) {
        fact.0 <> "|" <> int.to_string(fact.1)
      },
      decode: fn(text) {
        case string.split(text, "|") {
          [meter, amount] ->
            case int.parse(amount) {
              Ok(amount) -> Ok(#(meter, amount))
              Error(Nil) -> Error(DecodeError("not an amount: " <> amount))
            }
          _ -> Error(DecodeError("not a reading: " <> text))
        }
      },
    ),
    about: fn(fact: #(String, Int)) { contract.partition(fact.0) },
  )
}

pub fn decider(
  name: String,
) -> canton.Decider(Meter, Command, Change, Refusal) {
  Decider(
    decide: fn(_, command) {
      case command {
        Read(_, amount) if amount <= 0 -> Refuse(NotPositive)
        Read(meter, amount) ->
          Accept([Moved(amount)], [
            canton.announce(moved(name), #(meter, amount)),
            canton.tell(ledger.inbox(), meter),
          ])
        Note(_, entry) -> Accept([], [canton.tell(ledger.inbox(), entry)])
      }
    },
    evolve: fn(meter: Meter, change) {
      let Moved(amount) = change
      Meter(meter.total + amount, meter.readings + 1)
    },
  )
}

/// A meter context named `name`.
pub fn definition(
  name: String,
  storage: Storage(Meter, Command, Change),
) -> canton.Definition(Meter, Command, Refusal) {
  canton.context(
    decider: decider(name),
    storage:,
    accepts: inbox(name),
    answer: codecs.no_answer,
    hears: [],
  )
}
