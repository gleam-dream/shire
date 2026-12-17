// Rules written with `Nil` for the timer type, as a context with no
// timers once wrote them: `Nil` has a value, so a context that declared
// no timers (`NoTimer`) cannot take them.
import account
import canton.{type Decision, Accept}
import canton/contract
import canton/memory
import canton/system
import gleam/time/timestamp.{type Timestamp}

fn decide(
  _account: account.Account,
  _at: Timestamp,
  _command: account.Command,
) -> Decision(account.Change, Nil, account.Refusal) {
  Accept([], [])
}

pub fn proof() {
  let accounts =
    canton.context(
      named: contract.name("accounts"),
      storage: memory.storage(fn(_) { account.Account(0) }),
      evolve: account.evolve,
    )
    |> canton.accepts(account.inbox(), decide:)
  let origins = contract.Codec(encode: fn(by: String) { by }, decode: Ok)
  system.add(system.plan(origins:), accounts)
}
