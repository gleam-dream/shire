import gleam/int
import gleam/string
import gleam/time/timestamp
import shire.{Accept, Applied, Reaction, Refuse}
import shire/contract.{Codec, DecodeError}
import shire/memory
import shire/system

// An amount written as text.
fn amounts() {
  Codec(encode: int.to_string, decode: fn(text) {
    case int.parse(text) {
      Ok(amount) -> Ok(amount)
      Error(Nil) -> Error(DecodeError("not an amount: " <> text))
    }
  })
}

// Orders: a direct command places one, and a fact says so.
pub type Place {
  Place(order: String, amount: Int)
}

pub type TooSmall {
  TooSmall
}

pub fn placed() {
  contract.topic(of: contract.name("orders"), kind: "placed", codec: amounts())
}

pub fn orders() {
  let inbox =
    contract.inbox(
      of: contract.name("orders"),
      commands: Codec(
        encode: fn(command: Place) {
          command.order <> ":" <> int.to_string(command.amount)
        },
        decode: fn(text) {
          case string.split_once(text, ":") {
            Ok(#(order, amount)) ->
              case int.parse(amount) {
                Ok(amount) -> Ok(Place(order, amount))
                Error(Nil) -> Error(DecodeError("not an amount: " <> amount))
              }
            Error(Nil) -> Error(DecodeError("not an order: " <> text))
          }
        },
      ),
      key: fn(command: Place) { contract.partition(command.order) },
    )
    |> contract.refusing(
      with: Codec(encode: fn(_) { "too small" }, decode: fn(_) { Ok(TooSmall) }),
    )
  shire.state_machine(
    named: contract.inbox_name(inbox),
    storage: memory.storage(fn(_) { False }),
    evolve: fn(_placed, _amount) { True },
  )
  |> shire.accepts(inbox, decide: fn(placed_already: Bool, _at, command: Place) {
    case command.amount > 0, placed_already {
      False, _ -> Refuse(TooSmall)
      True, True -> Accept([], [])
      True, False ->
        Accept([command.amount], [shire.announce(placed(), command.amount)])
    }
  })
}

// Totals: hears every order placed, and adds it up in one partition. It
// only listens: it has no inbox to take its name from, so it names itself,
// and nothing can be sent to it.
pub fn totals() {
  shire.state_machine(
    named: contract.name("totals"),
    storage: memory.storage(fn(_) { 0 }),
    evolve: fn(total, amount) { total + amount },
  )
  |> shire.hears(
    [
      shire.on_fact(placed(), from: shire.FromBeginning, as_heard: fn(heard) {
        let amount = heard.fact
        [#(contract.partition("all"), amount)]
      }),
    ],
    react: fn(_total, _at, amount: Int) { Reaction([amount], []) },
  )
}

// Who sent a direct command, and why.
pub type Origin {
  Origin(by: String, because: String)
}

pub fn run() -> Int {
  let origins =
    Codec(
      encode: fn(origin: Origin) { origin.by <> "\n" <> origin.because },
      decode: fn(text) {
        case string.split_once(text, "\n") {
          Ok(#(by, because)) -> Ok(Origin(by:, because:))
          Error(Nil) -> Error(DecodeError("not an origin: " <> text))
        }
      },
    )
  let #(plan, orders_handle) = system.plan(origins:) |> system.add(orders())
  let #(plan, totals_handle) = system.add(plan, totals())
  let clock = memory.clock(at: timestamp.from_unix_seconds(0))
  let assert Ok(running) = system.start(plan, on: memory.backend(clock))
  let assert Ok(orders) = system.get(running, orders_handle)
  let assert Ok(totals) = system.get(running, totals_handle)

  let ana = Origin(by: "ana", because: "the customer phoned")
  let assert Applied(Nil) =
    system.send(orders, contract.id("o1"), ana, Place("o1", 30))
  // Deliver the fact: totals hears it in a turn of its own.
  let assert Ok(_) = system.settle(running)
  let assert Ok(read) = system.read(totals, contract.partition("all"))
  read.state
}
