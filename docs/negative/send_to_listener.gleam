// A command sent to a context that accepts nothing.
import canton
import canton/contract
import canton/memory
import canton/system
import gleam/time/timestamp

pub fn proof() {
  let totals =
    canton.context(
      named: contract.name("totals"),
      storage: memory.storage(fn(_) { 0 }),
      evolve: fn(total, amount) { total + amount },
    )
    |> canton.hears([], react: fn(_, _, amount: Int) {
      canton.Reaction([amount], [])
    })
  let origins = contract.Codec(encode: fn(by: String) { by }, decode: Ok)
  let #(plan, handle) = system.plan(origins:) |> system.add(totals)
  let clock = memory.clock(at: timestamp.from_unix_seconds(0))
  let assert Ok(running) = system.start(plan, on: memory.backend(clock))
  let assert Ok(totals) = system.get(running, handle)
  system.send(totals, contract.id("1"), "ana", 30)
}
