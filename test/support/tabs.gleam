//// Test support: a tab that is opened, added to and closed, one partition
//// per tab. Its rules use every kind of effect, and a few commands misuse
//// the library on purpose.

import canton.{type Decision, Accept, Decider, Defer, Refuse}
import canton/contract.{
  type Codec, type Inbox, type Outside, type Topic, Codec, DecodeError,
}
import canton/storage.{type Storage}
import gleam/int
import gleam/list
import gleam/string
import gleam/time/duration
import support/codecs
import support/ledger

pub type Tab {
  Tab(open: Bool, total: Int)
}

pub type Command {
  Open(tab: String)
  Add(tab: String, amount: Int)
  Remind(tab: String)
  Close(tab: String)
  /// Crashes `decide`.
  Boom(tab: String)
  /// Crashes `evolve`.
  Explode(tab: String)
  /// Arms a timer whose command belongs to another partition.
  Stray(tab: String, other: String)
  /// Disarms a timer whose command belongs to another partition.
  Unstray(tab: String, other: String)
  /// Tells the ledger named `to` the entry given.
  Copy(tab: String, to: String, entry: String)
}

pub type Change {
  Opened
  Added(Int)
  Closed
  Exploded
}

pub type Refusal {
  AlreadyOpen
  NotOpen
  NotPositive(amount: Int)
}

// The contract.

pub fn inbox(name: String) -> Inbox(Command, Nil, Refusal) {
  contract.inbox(
    of: contract.name(name),
    version: 1,
    commands: commands(),
    key: fn(command: Command) { contract.partition(command.tab) },
    answers: codecs.nothing(),
    refusals: refusals(),
  )
}

pub fn added(name: String) -> Topic(#(String, Int)) {
  contract.topic(
    of: contract.name(name),
    kind: "added",
    version: 1,
    codec: Codec(
      encode: fn(fact: #(String, Int)) {
        fact.0 <> "|" <> int.to_string(fact.1)
      },
      decode: fn(text) {
        case string.split(text, "|") {
          [tab, amount] ->
            case int.parse(amount) {
              Ok(amount) -> Ok(#(tab, amount))
              Error(Nil) -> Error(DecodeError("not an amount: " <> amount))
            }
          _ -> Error(DecodeError("not an added fact: " <> text))
        }
      },
    ),
    about: fn(fact: #(String, Int)) { contract.partition(fact.0) },
  )
}

pub fn printer() -> Outside(Int, Nil) {
  contract.outside(
    called: "printer",
    input: Codec(encode: int.to_string, decode: fn(_) {
      Error(DecodeError("not read in these tests"))
    }),
    output: Codec(encode: fn(_) { "" }, decode: fn(_) { Ok(Nil) }),
  )
}

pub fn commands() -> Codec(Command) {
  Codec(
    encode: fn(command) {
      case command {
        Open(tab) -> "open|" <> tab
        Add(tab, amount) -> "add|" <> tab <> "|" <> int.to_string(amount)
        Remind(tab) -> "remind|" <> tab
        Close(tab) -> "close|" <> tab
        Boom(tab) -> "boom|" <> tab
        Explode(tab) -> "explode|" <> tab
        Stray(tab, other) -> "stray|" <> tab <> "|" <> other
        Unstray(tab, other) -> "unstray|" <> tab <> "|" <> other
        Copy(tab, to, entry) -> "copy|" <> tab <> "|" <> to <> "|" <> entry
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["open", tab] -> Ok(Open(tab))
        ["add", tab, amount] ->
          case int.parse(amount) {
            Ok(amount) -> Ok(Add(tab, amount))
            Error(Nil) -> Error(DecodeError("not an amount: " <> amount))
          }
        ["remind", tab] -> Ok(Remind(tab))
        ["close", tab] -> Ok(Close(tab))
        ["boom", tab] -> Ok(Boom(tab))
        ["explode", tab] -> Ok(Explode(tab))
        ["stray", tab, other] -> Ok(Stray(tab, other))
        ["unstray", tab, other] -> Ok(Unstray(tab, other))
        ["copy", tab, to, entry] -> Ok(Copy(tab, to, entry))
        _ -> Error(DecodeError("not a command: " <> text))
      }
    },
  )
}

pub fn refusals() -> Codec(Refusal) {
  Codec(
    encode: fn(refusal) {
      case refusal {
        AlreadyOpen -> "already-open"
        NotOpen -> "not-open"
        NotPositive(amount) -> "not-positive|" <> int.to_string(amount)
      }
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["already-open"] -> Ok(AlreadyOpen)
        ["not-open"] -> Ok(NotOpen)
        ["not-positive", amount] ->
          case int.parse(amount) {
            Ok(amount) -> Ok(NotPositive(amount))
            Error(Nil) -> Error(DecodeError("not an amount: " <> amount))
          }
        _ -> Error(DecodeError("not a refusal: " <> text))
      }
    },
  )
}

// The rules.

pub fn initial() -> Tab {
  Tab(open: False, total: 0)
}

pub fn decider() -> canton.Decider(Tab, Command, Change, Refusal) {
  Decider(decide:, evolve:)
}

pub fn decide(
  tab: Tab,
  command: Command,
) -> Decision(Command, Change, Refusal) {
  case command {
    Open(_) if tab.open -> Refuse(AlreadyOpen)
    Open(_) -> Accept([Opened], [])
    Add(_, _) if !tab.open -> Defer("the tab is not open")
    Add(_, amount) if amount <= 0 -> Refuse(NotPositive(amount))
    Add(name, amount) ->
      Accept([Added(amount)], [
        canton.tell(ledger.inbox(), name),
        canton.announce(added("tabs"), #(name, amount)),
        canton.arm(duration.hours(1), Remind(name)),
      ])
    Remind(_) -> Accept([], [])
    Close(_) if !tab.open -> Refuse(NotOpen)
    Close(name) ->
      Accept([Closed], [
        canton.disarm(Remind(name)),
        canton.ask(ledger.inbox(), name),
        canton.call(printer(), tab.total),
      ])
    Boom(_) -> panic as "decide crashed"
    Explode(_) -> Accept([Exploded], [])
    Stray(_, other) ->
      Accept([], [canton.arm(duration.minutes(1), Remind(other))])
    Unstray(_, other) -> Accept([], [canton.disarm(Remind(other))])
    Copy(_, to, entry) ->
      Accept([], [canton.tell(ledger.inbox_named(to), entry)])
  }
}

pub fn evolve(tab: Tab, change: Change) -> Tab {
  case change {
    Opened -> Tab(..tab, open: True)
    Added(amount) -> Tab(..tab, total: tab.total + amount)
    Closed -> Tab(..tab, open: False)
    Exploded -> panic as "evolve crashed"
  }
}

pub fn definition(
  name: String,
  storage: Storage(Tab, Command, Change),
) -> canton.Definition(Tab, Command, Refusal) {
  hearing(name, storage, [])
}

/// A tab context that also hears what the tab contexts named in `sources`
/// added, as its own additions: for wiring plans of any shape.
pub fn hearing(
  name: String,
  storage: Storage(Tab, Command, Change),
  sources: List(String),
) -> canton.Definition(Tab, Command, Refusal) {
  canton.context(
    decider: decider(),
    storage:,
    accepts: inbox(name),
    answer: codecs.no_answer,
    hears: list.map(sources, fn(source) {
      canton.on_fact(added(source), fn(fact) { Add(fact.0, fact.1) })
    }),
  )
}
