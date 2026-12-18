// A command sent to a state machine that accepts nothing.
import gleam/time/timestamp
import shire
import shire/contract
import shire/memory
import shire/system

pub fn proof() {
  let totals =
    shire.state_machine(
      named: contract.name("totals"),
      storage: memory.storage(fn(_) { 0 }),
      evolve: fn(total, amount) { total + amount },
    )
    |> shire.hears([], react: fn(_, _, amount: Int) {
      shire.Reaction([amount], [])
    })
  let origins = contract.Codec(encode: fn(by: String) { by }, decode: Ok)
  let #(plan, handle) = system.plan(origins:) |> system.add(totals)
  let clock = memory.clock(at: timestamp.from_unix_seconds(0))
  let assert Ok(running) = system.start(plan, on: memory.backend(clock))
  let assert Ok(totals) = system.get(running, handle)
  system.send(totals, contract.id("1"), "ana", 30)
}
