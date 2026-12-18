// A state machine that accepts commands without a decide.
import account
import shire
import shire/contract
import shire/memory

pub fn proof() {
  shire.state_machine(
    named: contract.inbox_name(account.inbox()),
    storage: memory.storage(fn(_) { account.Account(0) }),
    evolve: account.evolve,
  )
  |> shire.accepts(account.inbox())
}
