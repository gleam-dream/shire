//// What a loop of the worker does with the due items of its queue: it looks at
//// a few, the oldest first, and delivers them side by side in lanes, one for
//// each workflow instance.
////
//// While a lane still runs, those that are free take the next items, so a slow
//// instance holds up only itself. A page ends when all its lanes have, which
//// may be never while there is work. So all that a loop must notice is noticed
//// inside a page too: a stop, a wake, a look that fails, and a fault of a lane.
////
//// It knows no store: `Rules` has the look and the delivery, and the tests
//// give their own.

import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/pair
import gleam/result

/// Items of one look, and lanes at once.
pub const size = 16

/// Deliveries before a look at the oldest due items, so that one behind the
/// cursor which is due again is reached under a growing backlog.
const pass_limit = 64

pub type Rules(item, instance, fault) {
  Rules(
    /// The next `size` due items after this one, or the oldest.
    look: fn(Option(item)) -> Result(List(item), fault),
    /// Items with the same value here are delivered one after the other.
    lane: fn(item) -> instance,
    deliver: fn(item) -> Result(Next, fault),
    /// What a lane that raised ends with.
    raised: fault,
    /// Whether the worker stops.
    halted: fn() -> Bool,
    /// How long to wait after nothing was found, in milliseconds.
    idle: Int,
  )
}

/// After an item: go on with the lane, or stop it and have the loop wait this
/// long before its next look.
pub type Next {
  Continue
  Stop(delay: Int)
}

/// Where a loop is in its queue. `batch` is what it has found and not begun.
pub type Poll(item) {
  Poll(cursor: Option(item), batch: List(item), pass: Int, errors: Int)
}

pub const fresh = Poll(None, [], 0, 0)

type Page(item, instance, fault) {
  Page(
    poll: Poll(item),
    running: List(#(instance, Lane)),
    /// The instances with an item behind the cursor that a look has passed
    /// over, because one of theirs was being delivered. When it ends, one look
    /// at the oldest items finds what is next in order. What the cursor finds of
    /// them is later, and is passed over too.
    passed: List(instance),
    /// One of these has ended, so a look at the oldest items is due.
    back: Bool,
    /// The last look was such a one. The next is from the cursor, or instances
    /// that are always due again would get every lane.
    went: Bool,
    /// Once the cursor was at the end with such items behind it: when to go
    /// through the queue again. Until then it stays there.
    rest: Option(Int),
    /// Whether something ended since the last look at the oldest item, and may
    /// have left work behind the cursor.
    again: Bool,
    /// The time of the next look if half of the lanes are free, and if any is.
    soon: Int,
    late: Int,
    /// No look before this time: a lane asked for a pause.
    pause: Int,
    fault: Option(fault),
  )
}

/// One look, or one page. Gives where the loop is then, and how long it waits.
pub fn step(
  rules: Rules(item, instance, fault),
  poll: Poll(item),
) -> Result(#(Poll(item), Int), fault) {
  use <- bool.guard(rules.halted(), Ok(#(poll, rules.idle)))
  case poll.batch {
    [_, ..] as found -> {
      let now = clock()
      let next = case list.length(found) < size {
        True -> now + rules.idle
        False -> now
      }
      let poll = Poll(..poll, batch: [])
      Page(
        poll,
        [],
        [],
        False,
        False,
        None,
        False,
        next,
        now + rules.idle,
        now,
        None,
      )
      |> take(rules, _, [], found)
      |> pair.first
      |> run(rules, _)
    }
    [] -> {
      let #(from, after) = beginning(poll)
      use found <- result.map(rules.look(from))
      case found, from {
        [], Some(_) -> #(fresh, 0)
        [], None -> #(fresh, rules.idle)
        _, _ -> {
          let cursor = option.from_result(list.last(found))
          #(Poll(..after(cursor), batch: found), 0)
        }
      }
    }
  }
}

/// After which item to look, and where the loop is when it has seen up to
/// another one. A look at the oldest items on the way does not lose the cursor.
fn beginning(
  poll: Poll(item),
) -> #(Option(item), fn(Option(item)) -> Poll(item)) {
  case poll.pass >= pass_limit {
    True -> #(None, fn(_) { Poll(..poll, pass: 0) })
    False -> #(poll.cursor, fn(seen) { Poll(..poll, cursor: seen) })
  }
}

/// Go on until no lane is left. After a fault, and when the worker stops,
/// nothing more is taken, and the page ends with its last lane: so a stop, and
/// the pause after a fault, wait for every turn and every receiver's call.
fn run(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
) -> Result(#(Poll(item), Int), fault) {
  let free = size - list.length(page.running)
  let closed = rules.halted() || page.fault != None
  case page.running, page.fault {
    [], Some(fault) -> Error(fault)
    // Only this page knows what is behind the cursor.
    [], None if closed || page.passed == [] || page.poll.cursor == None ->
      Ok(#(page.poll, left(int.max(page.soon, page.pause))))
    _, _ -> {
      let wait = case closed || free == 0 {
        True -> None
        // Work is fetched in portions while there is much of it.
        False if free >= size / 2 -> Some(left(int.max(page.soon, page.pause)))
        False -> Some(left(int.max(page.late, page.pause)))
      }
      case event(wait) {
        Quiet if closed -> run(rules, page)
        Quiet -> run(rules, look(rules, page))
        Woken -> {
          let now = clock()
          let rest = option.map(page.rest, fn(_) { now })
          run(rules, Page(..page, rest:, again: True, soon: now, late: now))
        }
        Ended(lane, outcome) -> run(rules, ended(page, lane, outcome))
      }
    }
  }
}

fn look(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
) -> Page(item, instance, fault) {
  let #(from, after) = case page.back && !page.went {
    True -> #(None, fn(_) { Poll(..page.poll, pass: 0) })
    False -> beginning(page.poll)
  }
  case rules.look(from) {
    Error(fault) -> Page(..page, fault: Some(fault))
    Ok(found) -> {
      let went = from == None && page.poll.cursor != None
      let back = page.back && from != None
      let page = seen(rules, Page(..page, back:, went:), from, after, found)
      case page.back {
        True -> {
          let now = clock()
          Page(..page, soon: now, late: now)
        }
        False -> page
      }
    }
  }
}

fn seen(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
  from: Option(item),
  after: fn(Option(item)) -> Poll(item),
  found: List(item),
) -> Page(item, instance, fault) {
  let before = list.length(page.running)
  let hidden = case from {
    None -> []
    Some(_) -> page.passed
  }
  let #(page, seen) =
    take(rules, Page(..page, poll: after(None)), hidden, found)
  let now = clock()
  let page = Page(..page, late: now + rules.idle)
  let all = list.length(seen) == list.length(found)
  let cursor = option.from_result(list.last(seen))
  let runs = fn(one) { list.key_find(page.running, one) != Error(Nil) }
  case all && list.length(found) < size {
    // Nothing more is due.
    True if from == None || page.passed == [] -> {
      let soon = case page.again && from != None {
        True -> now
        False -> now + rules.idle
      }
      Page(..anew(page, soon), passed: list.filter(page.passed, runs))
    }
    True -> {
      let rest = option.unwrap(page.rest, now + rules.idle)
      case rest <= now || !list.all(page.passed, runs) {
        True -> anew(page, now)
        False -> {
          let poll = after(option.or(cursor, from))
          let poll = Poll(..poll, pass: page.poll.pass)
          Page(..page, poll:, rest: Some(rest), soon: rest, late: rest)
        }
      }
    }
    False -> {
      let poll = Poll(..after(cursor), pass: page.poll.pass)
      // All of it may be of busy instances, which can have thousands.
      let late = case list.length(page.running) > before {
        True -> page.late
        False -> now
      }
      Page(..page, poll:, soon: now, late:)
    }
  }
}

/// The next look is then, and begins with the oldest item.
fn anew(
  page: Page(item, instance, fault),
  at: Int,
) -> Page(item, instance, fault) {
  let poll = Poll(..page.poll, cursor: None)
  Page(
    ..page,
    poll:,
    passed: [],
    back: False,
    rest: None,
    again: False,
    soon: at,
    late: at,
  )
}

/// Begin a lane for each instance that has none and is not `hidden`, as long as
/// one is free. Gives the items that were looked at: those after them are for
/// another look.
fn take(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
  hidden: List(instance),
  found: List(item),
) -> #(Page(item, instance, fault), List(item)) {
  let free = size - list.length(page.running)
  let #(lanes, passed, seen) = {
    use #(lanes, passed, seen), item <- list.fold_until(
      found,
      #([], page.passed, []),
    )
    let instance = rules.lane(item)
    let runs =
      list.key_find(page.running, instance) != Error(Nil)
      || list.contains(hidden, instance)
    case runs, list.key_find(lanes, instance) {
      True, _ -> list.Continue(#(lanes, [instance, ..passed], [item, ..seen]))
      False, Ok(items) -> {
        let lanes = list.key_set(lanes, instance, [item, ..items])
        list.Continue(#(lanes, passed, [item, ..seen]))
      }
      False, Error(Nil) ->
        case list.length(lanes) < free {
          True ->
            list.Continue(
              #([#(instance, [item]), ..lanes], passed, [item, ..seen]),
            )
          False -> list.Stop(#(lanes, passed, seen))
        }
    }
  }
  let begun = {
    use #(instance, items) <- list.map(lanes)
    let items = list.reverse(items)
    #(instance, begin(fn() { lane(rules, items) }))
  }
  let taken = list.fold(lanes, 0, fn(sum, one) { sum + list.length(one.1) })
  let page =
    Page(
      ..page,
      poll: Poll(..page.poll, pass: page.poll.pass + taken),
      running: list.append(begun, page.running),
      passed: list.unique(passed),
    )
  #(page, list.reverse(seen))
}

fn ended(
  page: Page(item, instance, fault),
  lane: Lane,
  outcome: Result(Int, fault),
) -> Page(item, instance, fault) {
  let #(gone, running) = list.partition(page.running, fn(one) { one.1 == lane })
  let now = clock()
  let page = Page(..page, running:, again: True, soon: now)
  let page = case
    list.any(gone, fn(one) { list.contains(page.passed, one.0) })
  {
    True -> Page(..page, back: True, late: now)
    False -> page
  }
  case outcome {
    Ok(delay) -> Page(..page, pause: int.max(page.pause, now + delay))
    // The first one is told. The others are of the same store, at one time.
    Error(fault) -> Page(..page, fault: option.or(page.fault, Some(fault)))
  }
}

/// Deliver the items of one instance in due order, up to its first failure.
fn lane(
  rules: Rules(item, instance, fault),
  items: List(item),
) -> Result(Int, fault) {
  protect(fn() { each(rules, items) })
  |> result.unwrap(Error(rules.raised))
}

fn each(
  rules: Rules(item, instance, fault),
  items: List(item),
) -> Result(Int, fault) {
  case items, rules.halted() {
    [], _ -> Ok(0)
    // A stopping worker begins no further item; the rest stays pending.
    _, True -> Ok(0)
    [item, ..rest], False -> {
      use next <- result.try(rules.deliver(item))
      case next {
        Continue -> each(rules, rest)
        Stop(delay) -> Ok(delay)
      }
    }
  }
}

type Lane

type Event(outcome) {
  Ended(lane: Lane, outcome: outcome)
  /// A message is gone that another one follows, which may be in this queue.
  Woken
  Quiet
}

/// Run this in a linked process. If that is killed, the page dies too, and the
/// other way round.
@external(erlang, "folio_poller", "lane")
fn begin(work: fn() -> outcome) -> Lane

/// What happens first, within so many milliseconds.
@external(erlang, "folio_poller", "event")
fn event(within: Option(Int)) -> Event(outcome)

@external(erlang, "folio_poller", "protect")
fn protect(work: fn() -> a) -> Result(a, Nil)

@external(erlang, "folio_ffi", "clock")
fn clock() -> Int

@external(erlang, "folio_ffi", "left")
fn left(until: Int) -> Int
