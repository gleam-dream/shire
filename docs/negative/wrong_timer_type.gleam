// A timer of another type than the one the context declared.
import account
import canton
import canton/contract
import gleam/time/timestamp

pub type Ping {
  Ping
}

pub type Remind {
  Remind
}

pub fn proof() {
  account.accounts()
  |> canton.timers(
    codec: contract.Codec(encode: fn(_: Remind) { "remind" }, decode: fn(_) {
      Ok(Remind)
    }),
    fire: fn(_, _, _) { canton.Reaction([], []) },
  )
  |> canton.hears([], react: fn(_, _, _: Int) {
    canton.Reaction([], [
      canton.arm(at: timestamp.from_unix_seconds(0), timer: Ping),
    ])
  })
}
