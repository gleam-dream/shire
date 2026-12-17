// Timers declared twice.
import account
import shire
import shire/contract

pub type Remind {
  Remind
}

pub fn proof() {
  let reminders =
    contract.Codec(encode: fn(_: Remind) { "remind" }, decode: fn(_) {
      Ok(Remind)
    })
  account.accounts()
  |> shire.timers(codec: reminders, fire: fn(_, _, _) { shire.Reaction([], []) })
  |> shire.timers(codec: reminders, fire: fn(_, _, _) { shire.Reaction([], []) })
}
