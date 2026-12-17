import canton
import canton/contract.{type DecodeError, Codec, DecodeError}
import canton/memory
import canton/storage
import canton/system
import gleam/int
import gleam/string
import gleam/time/timestamp

pub type Account {
  Account(balance: Int)
}

pub type Command {
  Deposit(account: String, amount: Int)
  Withdraw(account: String, amount: Int)
}

pub type Change {
  Deposited(amount: Int)
  Withdrawn(amount: Int)
}

pub type Refusal {
  Short(balance: Int)
}

// The rules: no time, no effects.
pub fn decide(
  account: Account,
  command: Command,
) -> Result(List(Change), Refusal) {
  case command {
    Deposit(amount:, ..) -> Ok([Deposited(amount)])
    Withdraw(amount:, ..) if amount > account.balance ->
      Error(Short(account.balance))
    Withdraw(amount:, ..) -> Ok([Withdrawn(amount)])
  }
}

pub fn evolve(account: Account, change: Change) -> Account {
  case change {
    Deposited(amount) -> Account(account.balance + amount)
    Withdrawn(amount) -> Account(account.balance - amount)
  }
}

// One account per partition, kept as one document: its balance as text.
pub fn accounts() {
  let balances =
    Codec(
      encode: fn(account: Account) { int.to_string(account.balance) },
      decode: fn(text) { amount_of(text, Account) },
    )
  canton.context(
    named: contract.name("accounts"),
    storage: storage.document(codec: balances, initial: fn(_) { Account(0) }),
    evolve:,
  )
  |> canton.accepts(inbox(), decide: canton.plain(decide))
}

// The commands as text, each to the partition of its account; a refusal
// as the balance that was short.
pub fn inbox() {
  contract.inbox(
    of: contract.name("accounts"),
    commands: Codec(
      encode: fn(command) {
        case command {
          Deposit(account, amount) ->
            "deposit|" <> account <> "|" <> int.to_string(amount)
          Withdraw(account, amount) ->
            "withdraw|" <> account <> "|" <> int.to_string(amount)
        }
      },
      decode: fn(text) {
        case string.split(text, "|") {
          ["deposit", account, amount] -> amount_of(amount, Deposit(account, _))
          ["withdraw", account, amount] ->
            amount_of(amount, Withdraw(account, _))
          _ -> Error(DecodeError("not a command: " <> text))
        }
      },
    ),
    key: fn(command: Command) { contract.partition(command.account) },
  )
  |> contract.refusing(
    with: Codec(
      encode: fn(short: Refusal) { int.to_string(short.balance) },
      decode: fn(text) { amount_of(text, Short) },
    ),
  )
}

fn amount_of(text: String, make: fn(Int) -> a) -> Result(a, DecodeError) {
  case int.parse(text) {
    Ok(amount) -> Ok(make(amount))
    Error(Nil) -> Error(DecodeError("not an amount: " <> text))
  }
}

pub fn run() -> #(canton.Answer(Nil, Refusal), Int) {
  let origins = Codec(encode: fn(by: String) { by }, decode: Ok)
  let #(plan, handle) = system.plan(origins:) |> system.add(accounts())
  let clock = memory.clock(at: timestamp.from_unix_seconds(0))
  let assert Ok(running) = system.start(plan, on: memory.backend(clock))
  let assert Ok(accounts) = system.get(running, handle)

  let send = fn(id, command) {
    system.send(accounts, contract.id(id), "ana", command)
  }
  let assert canton.Applied(Nil) = send("d1", Deposit("a1", 50))
  let assert canton.Applied(Nil) = send("w1", Withdraw("a1", 20))
  let short = send("w2", Withdraw("a1", 40))
  let assert Ok(read) = system.read(accounts, contract.partition("a1"))
  #(short, read.state.balance)
}
