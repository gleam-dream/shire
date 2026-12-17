// A context that accepts commands without a decide.
import account
import canton
import canton/contract
import canton/memory

pub fn proof() {
  canton.context(
    named: contract.name("accounts"),
    storage: memory.storage(fn(_) { account.Account(0) }),
    evolve: account.evolve,
  )
  |> canton.accepts(account.inbox())
}
