// Rules written with `Nil` for the timer type, as a state machine with no
// timers once wrote them: `Nil` has a value, so a state machine that declared
// no timers (`NoTimer`) cannot take them.
import account
import gleam/time/timestamp.{type Timestamp}
import shire.{type Decision, Accept}
import shire/contract
import shire/memory
import shire/system

fn decide(
  _account: account.Account,
  _at: Timestamp,
  _command: account.Command,
) -> Decision(account.Change, Nil, account.Refusal) {
  Accept([], [])
}

pub fn proof() {
  let accounts =
    shire.state_machine(
      named: contract.inbox_name(account.inbox()),
      storage: memory.storage(fn(_) { account.Account(0) }),
      evolve: account.evolve,
    )
    |> shire.accepts(account.inbox(), decide:)
  let origins = contract.Codec(encode: fn(by: String) { by }, decode: Ok)
  system.add(system.plan(origins:), accounts)
}
