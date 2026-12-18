// A storage of a command type the state machine does not accept: a
// state machine that accepts nothing has `NoCommand` for its commands.
import account
import shire
import shire/contract
import shire/memory
import shire/storage.{type Storage}
import shire/system

pub fn proof() {
  let kept: Storage(account.Account, account.Command, account.Change) =
    memory.storage(fn(_) { account.Account(0) })
  let accounts =
    shire.state_machine(
      named: contract.name("accounts"),
      storage: kept,
      evolve: account.evolve,
    )
  let origins = contract.Codec(encode: fn(by: String) { by }, decode: Ok)
  system.add(system.plan(origins:), accounts)
}
