//// Test support: a tab that is opened, added to and closed, one partition
//// per tab. Its rules announce, tell and arm a reminder an hour after each
//// addition, and a few commands misuse the library on purpose. A tab
//// state machine may hear what other tab state machines added, as its own
//// additions: one heard for a tab not open is set aside for a person.

import gleam/int
import gleam/list
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import shire.{type Decision, type Reaction, Accept, Reaction, Refuse}
import shire/contract.{type Codec, type Inbox, type Topic, Codec, DecodeError}
import shire/storage.{type Storage}
import shire/testing
import shire_conformance/support/ledger

pub type Tab {
  Tab(open: Bool, total: Int)
}

pub type Command {
  Open(tab: String)
  Add(tab: String, amount: Int)
  Close(tab: String)
  /// Crashes `decide`.
  Boom(tab: String)
  /// Crashes `evolve`.
  Explode(tab: String)
  /// Tells the ledger named `to` the entry given.
  Copy(tab: String, to: String, entry: String)
}

/// What a tab arms: its reminder.
pub type Timer {
  Remind(tab: String)
}

/// What a tab hears: an addition another tab state machine announced.
pub type Heard {
  Heard(tab: String, amount: Int)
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
    commands: commands(),
    key: fn(command: Command) { contract.partition(command.tab) },
  )
  |> contract.refusing(with: refusals())
}

pub fn added(name: String) -> Topic(#(String, Int)) {
  contract.topic(
    of: contract.name(name),
    kind: "added",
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
  )
}

pub fn commands() -> Codec(Command) {
  Codec(
    encode: fn(command) {
      case command {
        Open(tab) -> "open|" <> tab
        Add(tab, amount) -> "add|" <> tab <> "|" <> int.to_string(amount)
        Close(tab) -> "close|" <> tab
        Boom(tab) -> "boom|" <> tab
        Explode(tab) -> "explode|" <> tab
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
        ["close", tab] -> Ok(Close(tab))
        ["boom", tab] -> Ok(Boom(tab))
        ["explode", tab] -> Ok(Explode(tab))
        ["copy", tab, to, entry] -> Ok(Copy(tab, to, entry))
        _ -> Error(DecodeError("not a command: " <> text))
      }
    },
  )
}

pub fn timers() -> Codec(Timer) {
  Codec(
    encode: fn(timer) {
      let Remind(tab) = timer
      "remind|" <> tab
    },
    decode: fn(text) {
      case string.split(text, "|") {
        ["remind", tab] -> Ok(Remind(tab))
        _ -> Error(DecodeError("not a timer: " <> text))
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

pub fn decide(
  tab: Tab,
  at: Timestamp,
  command: Command,
) -> Decision(Change, Timer, Refusal) {
  case command {
    Open(_) if tab.open -> Refuse(AlreadyOpen)
    Open(_) -> Accept([Opened], [])
    Add(_, _) if !tab.open -> Refuse(NotOpen)
    Add(_, amount) if amount <= 0 -> Refuse(NotPositive(amount))
    Add(name, amount) ->
      Accept([Added(amount)], added_effects(at, name, amount))
    Close(_) if !tab.open -> Refuse(NotOpen)
    Close(name) -> Accept([Closed], [shire.disarm(Remind(name))])
    Boom(_) -> panic as "decide crashed"
    Explode(_) -> Accept([Exploded], [])
    Copy(_, to, entry) ->
      Accept([], [shire.tell(ledger.inbox_named(to), entry)])
  }
}

/// What an addition does besides adding: the ledger is told, the addition
/// announced, and the reminder armed an hour later.
fn added_effects(
  at: Timestamp,
  name: String,
  amount: Int,
) -> List(shire.Effect(Timer)) {
  [
    shire.tell(ledger.inbox(), name),
    shire.announce(added("tabs"), #(name, amount)),
    shire.arm(at: timestamp.add(at, duration.hours(1)), timer: Remind(name)),
  ]
}

/// The reminder does nothing on an open tab. One that fires for a tab not
/// open (closing disarms it, so only a timer forged by a test can) is set
/// aside for a person.
pub fn fire(
  tab: Tab,
  _at: Timestamp,
  _timer: Timer,
) -> Reaction(Change, Timer) {
  case tab.open {
    True -> Reaction([], [])
    False -> shire.SetAside("a reminder for a tab not open")
  }
}

pub fn react(tab: Tab, at: Timestamp, heard: Heard) -> Reaction(Change, Timer) {
  case heard {
    Heard(_, _) if !tab.open ->
      shire.SetAside("an addition heard for a tab not open")
    Heard(_, amount) if amount <= 0 -> Reaction([], [])
    Heard(name, amount) ->
      Reaction([Added(amount)], added_effects(at, name, amount))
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
) -> shire.Defined(Tab, Change, Command, Timer, Nil, Refusal) {
  hearing(name, storage, [])
}

/// A tab state machine that also hears what the tab state machines named in
/// `sources` added, as its own additions: for wiring plans of any shape.
pub fn hearing(
  name: String,
  storage: Storage(Tab, Command, Change),
  sources: List(String),
) -> shire.Defined(Tab, Change, Command, Timer, Nil, Refusal) {
  shire.state_machine(named: contract.name(name), storage:, evolve:)
  |> shire.accepts(inbox(name), decide:)
  |> shire.hears(
    list.map(sources, fn(source) {
      shire.on_fact(
        added(source),
        from: shire.FromBeginning,
        as_heard: fn(heard) {
          let fact = heard.fact
          [#(contract.partition(fact.0), Heard(fact.0, fact.1))]
        },
      )
    }),
    react:,
  )
  |> shire.timers(codec: timers(), fire:)
}

/// The commands a storage of tabs is checked on.
fn conforming_commands() -> List(Command) {
  [
    Open("t1"),
    Add("t1", 5),
    Add("t1", -1),
    Close("t1"),
    Add("t1", 3),
    Open("t1"),
    Add("t1", 2),
  ]
}

pub fn conforms(
  storage: Storage(Tab, Command, Change),
  backend,
  state_machine: String,
) {
  testing.storage_conforms(
    storage:,
    decide: decide,
    evolve: evolve,
    initial: initial(),
    commands: conforming_commands(),
    on: backend,
    state_machine: contract.name(state_machine),
    partition: contract.partition("t1"),
  )
}
