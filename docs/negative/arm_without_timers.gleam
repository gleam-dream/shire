// Arming in a state machine that declared no timers.
import account
import shire
import shire/contract
import shire/system

pub type Ping {
  Ping
}

pub fn proof() {
  let armed =
    account.accounts()
    |> shire.hears([], react: fn(_, at, _: Int) {
      shire.Reaction([], [shire.arm(at:, timer: Ping)])
    })
  let origins = contract.Codec(encode: fn(by: String) { by }, decode: Ok)
  system.add(system.plan(origins:), armed)
}
