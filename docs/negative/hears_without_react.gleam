// Hearing without a react.
import account
import canton
import canton/contract

pub fn proof() {
  let placed =
    contract.topic(
      of: contract.name("orders"),
      kind: "placed",
      codec: contract.Codec(encode: fn(_: Nil) { "" }, decode: fn(_) { Ok(Nil) }),
    )
  account.accounts()
  |> canton.hears([
    canton.on_fact(placed, from: canton.FromBeginning, as_heard: fn(envelope) {
      [#(envelope.from, envelope.fact)]
    }),
  ])
}
