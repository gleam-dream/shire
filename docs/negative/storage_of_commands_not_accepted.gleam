// A storage of a command type the context does not accept: a context that
// accepts nothing has `NoCommand` for its commands.
import account
import canton
import canton/contract
import canton/memory
import canton/storage.{type Storage}
import canton/system

pub fn proof() {
  let kept: Storage(account.Account, account.Command, account.Change) =
    memory.storage(fn(_) { account.Account(0) })
  let accounts =
    canton.context(
      named: contract.name("accounts"),
      storage: kept,
      evolve: account.evolve,
    )
  let origins = contract.Codec(encode: fn(by: String) { by }, decode: Ok)
  system.add(system.plan(origins:), accounts)
}
