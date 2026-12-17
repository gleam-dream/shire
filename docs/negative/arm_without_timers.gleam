// Arming in a context that declared no timers.
import account
import canton
import canton/contract
import canton/system

pub type Ping {
  Ping
}

pub fn proof() {
  let armed =
    account.accounts()
    |> canton.hears([], react: fn(_, at, _: Int) {
      canton.Reaction([], [canton.arm(at:, timer: Ping)])
    })
  let origins = contract.Codec(encode: fn(by: String) { by }, decode: Ok)
  system.add(system.plan(origins:), armed)
}
