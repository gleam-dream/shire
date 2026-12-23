//// Who hears an event. A subscription is a row in the sender's database, and
//// these are the rules for it: they need no store, so both backends have them.

import folio/error.{type Fault}
import folio/internal/protocol as p
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Subscription {
  Subscription(
    event: String,
    /// The name in the code, for ever: its queue and the IDs of its copies have it.
    /// So a sender that was restored from before the subscription makes the same IDs
    /// again.
    subscriber: String,
    /// The address that it was made for, `billing.bill`.
    listener: String,
    since: Int,
    ended: Option(Int),
  )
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

/// Who gets a copy of the event now.
pub fn heard_by(event: List(Subscription)) -> List(Subscription) {
  list.filter(event, fn(one) { one.ended == None })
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
  let other = fn(one: Subscription) {
    one.listener == wish.listener && !list.contains(wish.beside, one.subscriber)
  }
  case find(event, wish.name), list.find(event, other) {
    Ok(one), _ -> Ok(#(one, False))
    Error(_), Ok(one) ->
      refused(
        wish,
        wish.listener
          <> " hears it as \""
          <> one.subscriber
          <> "\", and would hear it twice. Keep the name \""
          <> one.subscriber
          <> "\": it is for ever. If twice is meant, use `event.subscribe_again`",
      )
    Error(_), Error(Nil) -> {
      let Wish(event:, name:, listener:, ..) = wish
      Ok(#(Subscription(event, name, listener, now, None), True))
    }
  }
}

fn refused(wish: Wish, why: String) -> Result(a, Fault) {
  Error(error.Invalid(
    "subscription of \"" <> wish.name <> "\" to " <> wish.event <> ": " <> why,
  ))
}
