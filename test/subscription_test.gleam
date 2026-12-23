//// The rules for who hears an event, without a store.

import folio/internal/subscription.{type Subscription, Subscription}
import gleam/list
import gleam/option.{None, Some}

fn one() -> Subscription {
  Subscription(
    event: "placed",
    subscriber: "billing",
    names: ["billing"],
    listener: "billing.bill",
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
