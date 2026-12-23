//// Who hears an event. A subscription is a row in the sender's database, and
//// these are the rules for it: they need no store, so both backends have them.

import folio/error.{type Fault}
import folio/internal/protocol as p
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Subscription {
  Subscription(
    event: String,
    /// The first name, for ever: its queue and the IDs of its copies have it.
    subscriber: String,
    /// Every name it has had, the present one first. A process of an older
    /// release still finds it under a former one.
    names: List(String),
    /// The address that it was made for, `billing.bill`.
    listener: String,
    since: Int,
    ended: Option(Int),
  )
}

pub fn name(subscription: Subscription) -> String {
  list.first(subscription.names) |> result.unwrap(subscription.subscriber)
}

pub fn queue(subscription: Subscription) -> String {
  p.copies(subscription.event, subscription.subscriber)
}

pub fn find(
  event: List(Subscription),
  name: String,
) -> Result(Subscription, Fault) {
  list.find(event, fn(one) { list.contains(one.names, name) })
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
  let known = find(event, wish.name)
  let other = fn(one: Subscription) {
    one.listener == wish.listener
    && !list.any(one.names, list.contains(wish.beside, _))
  }
  case known, list.find(event, other) {
    // A former name is for processes of an older release, not for another.
    Ok(one), _ if one.listener != wish.listener ->
      case name(one) == wish.name {
        True -> Ok(#(one, False))
        False ->
          refused(
            wish,
            "\""
              <> wish.name
              <> "\" is a former name of \""
              <> name(one)
              <> "\". Choose another",
          )
      }
    Ok(one), _ -> Ok(#(one, False))
    Error(_), Ok(one) ->
      refused(
        wish,
        wish.listener
          <> " hears it as \""
          <> name(one)
          <> "\", and would hear it twice. To go on under the new name, call `event.rename` first. If twice is meant, use `event.subscribe_again`",
      )
    Error(_), Error(Nil) -> {
      let Wish(event:, name:, listener:, ..) = wish
      Ok(#(Subscription(event, name, [name], listener, now, None), True))
    }
  }
}

fn refused(wish: Wish, why: String) -> Result(a, Fault) {
  Error(error.Invalid(
    "subscription of \"" <> wish.name <> "\" to " <> wish.event <> ": " <> why,
  ))
}

/// It goes on under another name, and keeps its queue.
pub fn rename(
  event: List(Subscription),
  from: String,
  to: String,
) -> Result(Subscription, Fault) {
  use one <- result.try(find(event, from))
  let taken = fn(other) { other != one && list.contains(other.names, to) }
  use <- bool.guard(
    list.any(event, taken),
    Error(error.Invalid("the name \"" <> to <> "\" belongs to another")),
  )
  let former = list.filter(one.names, fn(name) { name != to })
  Ok(Subscription(..one, names: [to, ..former]))
}
