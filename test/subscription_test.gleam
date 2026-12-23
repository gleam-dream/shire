//// The rules for who hears an event, without a store.

import gleam/list
import gleam/option.{None, Some}
import gleam/result
import shire/error
import shire/internal/subscription.{type Subscription, Subscription, Wish}

fn one() -> Subscription {
  Subscription(
    event: "placed",
    subscriber: "billing",
    listeners: ["billing.bill"],
    since: 100,
    ended: None,
  )
}

/// The time of an ending names it, so no two of a subscription are equal, also
/// within a millisecond and if the clock goes back.
pub fn each_ending_is_later_test() -> Nil {
  let endings = fn(clock: List(Int)) {
    let #(_, endings) = {
      use #(one, endings), now <- list.fold(clock, #(one(), []))
      let ended = subscription.end(one, now)
      let assert Some(ending) = ended.ended
      #(subscription.begin_again(ended, now), [ending, ..endings])
    }
    list.reverse(endings)
  }
  assert endings([200, 300]) == [200, 300]
  let assert [a, b, c, d] = endings([100, 100, 50, 60])
  assert a < b && b < c && c < d
}

/// The addresses that a subscription has had are its own, and no other is.
pub fn addresses_test() -> Nil {
  let wish = fn(name, listener) { Wish("placed", name, listener, []) }
  let begin = fn(all, wish) {
    subscription.begin(all, wish, 200) |> result.map(fn(done) { done.1 })
  }
  let refused = fn(done) {
    case done {
      Error(error.Invalid(_)) -> True
      _ -> False
    }
  }
  assert begin([one()], wish("billing", "billing.bill")) == Ok(False)
  assert refused(begin([one()], wish("billing", "loyalty.hear")))
  let assert Ok(moved) =
    subscription.retarget([one()], wish("billing", "billing.charge"))
  assert moved.listeners == ["billing.charge", "billing.bill"]
  // Both releases, and nobody else.
  assert begin([moved], wish("billing", "billing.charge")) == Ok(False)
  assert begin([moved], wish("billing", "billing.bill")) == Ok(False)
  assert refused(begin([moved], wish("ledger", "billing.charge")))
  assert refused(begin([moved], wish("ledger", "billing.bill")))
  let second = Subscription(..one(), subscriber: "ledger", listeners: ["l.add"])
  let meant = Wish("placed", "ledger", "billing.bill", ["billing"])
  assert begin([moved], meant) == Ok(True)
  let both = [moved, second]
  let unsaid = subscription.retarget(both, Wish(..meant, beside: []))
  assert refused(result.replace(unsaid, True))
  assert subscription.retarget(both, meant)
    == Ok(Subscription(..second, listeners: ["billing.bill", "l.add"]))
  // The way back.
  let assert Ok(back) =
    subscription.retarget([moved], wish("billing", "billing.bill"))
  assert back.listeners == ["billing.bill", "billing.charge"]
  assert subscription.retarget([one()], wish("nobody", "a.b"))
    == Error(error.Obsolete)
}
