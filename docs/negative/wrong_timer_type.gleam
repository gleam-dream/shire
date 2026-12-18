// A timer of another type than the one the state machine declared.
import account
import gleam/time/timestamp
import shire
import shire/contract

pub type Ping {
  Ping
}

pub type Remind {
  Remind
}

pub fn proof() {
  account.accounts()
  |> shire.timers(
    codec: contract.Codec(encode: fn(_: Remind) { "remind" }, decode: fn(_) {
      Ok(Remind)
    }),
    fire: fn(_, _, _) { shire.Reaction([], []) },
  )
  |> shire.hears([], react: fn(_, _, _: Int) {
    shire.Reaction([], [
      shire.arm(at: timestamp.from_unix_seconds(0), timer: Ping),
    ])
  })
}
