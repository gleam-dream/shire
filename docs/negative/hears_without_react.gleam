// Hearing without a react.
import account
import shire
import shire/contract

pub fn proof() {
  let placed =
    contract.topic(
      of: contract.name("orders"),
      kind: "placed",
      codec: contract.Codec(encode: fn(_: Nil) { "" }, decode: fn(_) { Ok(Nil) }),
    )
  account.accounts()
  |> shire.hears([
    shire.on_fact(placed, from: shire.FromBeginning, as_heard: fn(envelope) {
      [#(envelope.from, envelope.fact)]
    }),
  ])
}
