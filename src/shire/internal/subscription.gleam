//// What a sender's database holds of its links: who hears an event, and where an
//// outlet goes. These are the rules for both. They need no store, so both
//// backends have them.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import shire/error.{type Fault}
import shire/internal/protocol as p

pub type Subscription {
  Subscription(
    event: String,
    /// The name in the code, for ever: its queue and the IDs of its copies have it.
    /// So a sender that was restored from before the subscription makes the same IDs
    /// again.
    subscriber: String,
    /// The addresses that it has had, `billing.bill`, the present one first. A
    /// process of an older release still sends to a former one.
    listeners: List(String),
    since: Int,
    ended: Option(Int),
  )
}

pub fn listener(subscription: Subscription) -> String {
  list.first(subscription.listeners) |> result.unwrap("")
}

pub fn queue(subscription: Subscription) -> String {
  p.copies(subscription.event, subscription.subscriber)
}

pub fn find(
  event: List(Subscription),
  name: String,
) -> Result(Subscription, Fault) {
  list.find(event, fn(one) { one.subscriber == name })
  |> result.replace_error(error.Obsolete)
}

/// The subscriber, and whether it gets a copy of the event now.
pub fn hears(one: Subscription) -> #(String, Bool) {
  #(one.subscriber, one.ended == None)
}

/// It ends now, and in any case later than it began. A beginning is no earlier
/// than the ending before it, so the time of an ending names it: no two of a
/// subscription are equal, whatever the clock does.
pub fn end(one: Subscription, now: Int) -> Subscription {
  Subscription(..one, ended: Some(int.max(now, one.since + 1)))
}

/// It begins again now.
pub fn begin_again(one: Subscription, now: Int) -> Subscription {
  let since = int.max(now, option.unwrap(one.ended, now))
  Subscription(..one, since:, ended: None)
}

/// What the code says: this listener hears the event under this name, and is
/// known to hear it under the names in `beside` too.
pub type Wish {
  Wish(event: String, name: String, listener: String, beside: List(String))
}

/// The subscription that is meant, and whether it begins with this. `event`
/// holds all that the event has.
pub fn begin(
  event: List(Subscription),
  wish: Wish,
  now: Int,
) -> Result(#(Subscription, Bool), Fault) {
  let Wish(event: name, name: subscriber, listener: address, ..) = wish
  case find(event, subscriber), other(event, wish) {
    Ok(one), _ ->
      case list.contains(one.listeners, address) {
        True -> Ok(#(one, False))
        False ->
          refused(
            wish,
            "it goes to "
              <> listener(one)
              <> ", and this link to "
              <> address
              <> ". If the listener has moved, call `event.retarget` first",
          )
      }
    Error(_), Ok(one) ->
      refused(
        wish,
        twice(wish, one)
          <> ". Keep the name \""
          <> one.subscriber
          <> "\": it is for ever. If twice is meant, use `event.subscribe_again`",
      )
    Error(_), Error(Nil) ->
      Ok(#(Subscription(name, subscriber, [address], now, None), True))
  }
}

/// It goes to the listener of the wish from now on.
pub fn retarget(
  event: List(Subscription),
  wish: Wish,
) -> Result(Subscription, Fault) {
  use one <- result.try(find(event, wish.name))
  case other(event, wish) {
    Ok(other) ->
      refused(
        wish,
        twice(wish, other) <> ". If twice is meant, use `event.subscribe_again`",
      )
    Error(Nil) -> {
      let former = list.filter(one.listeners, fn(at) { at != wish.listener })
      Ok(Subscription(..one, listeners: [wish.listener, ..former]))
    }
  }
}

/// Another subscription that has or had the address, and is not known to.
fn other(event: List(Subscription), wish: Wish) -> Result(Subscription, Nil) {
  use one <- list.find(event)
  one.subscriber != wish.name
  && list.contains(one.listeners, wish.listener)
  && !list.contains(wish.beside, one.subscriber)
}

fn twice(wish: Wish, one: Subscription) -> String {
  wish.listener
  <> " hears it as \""
  <> one.subscriber
  <> "\", and would hear it twice"
}

fn refused(wish: Wish, why: String) -> Result(a, Fault) {
  Error(error.Invalid(
    "subscription of \"" <> wish.name <> "\" to " <> wish.event <> ": " <> why,
  ))
}

/// Where the messages of an outlet go, `billing.bill`, and whether it asks for an
/// answer. Both stay as they were at its first use: what it has sent, and who
/// still owes it an answer, belong to that address.
pub type Fixed {
  Fixed(address: String, asks: Bool)
}

/// Whether this is the outlet's first link. Another one than the first is refused.
pub fn fix(
  outlet: String,
  before: Option(Fixed),
  link: Fixed,
) -> Result(Bool, Fault) {
  case before {
    None -> Ok(True)
    Some(before) if before == link -> Ok(False)
    Some(before) ->
      Error(error.Invalid(
        "link of outlet \""
        <> outlet
        <> "\": since its first use it is "
        <> worded(before)
        <> ", and this one is "
        <> worded(link)
        <> ". An outlet keeps its link for ever: declare a new outlet for this one, and take the old one out once nothing waits in it and every request has its answer",
      ))
  }
}

fn worded(link: Fixed) -> String {
  case link.asks {
    True -> "a request to "
    False -> "a forward to "
  }
  <> link.address
}
