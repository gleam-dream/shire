// Timers declared twice.
import account
import canton
import canton/contract

pub type Remind {
  Remind
}

pub fn proof() {
  let reminders =
    contract.Codec(encode: fn(_: Remind) { "remind" }, decode: fn(_) {
      Ok(Remind)
    })
  account.accounts()
  |> canton.timers(codec: reminders, fire: fn(_, _, _) {
    canton.Reaction([], [])
  })
  |> canton.timers(codec: reminders, fire: fn(_, _, _) {
    canton.Reaction([], [])
  })
}
