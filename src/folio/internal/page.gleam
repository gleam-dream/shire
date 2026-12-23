//// What a loop of the worker does with the due items of its queue: it looks at
//// a few, the oldest first, and delivers them side by side in lanes, one for
//// each workflow instance.
////
//// The page owns every process that works for it, and waits for nothing else
//// than what they say. A look at the queue is one, and so is each delivery. So
//// code that fails or does not return ends its own delivery and nothing more,
//// and all that a loop must notice is noticed at once: a stop, a wake, a look
//// that fails, a fault of a lane. A page ends when all is done, which may be
//// never while there is work.
////
//// It goes through the queue in three ways, and takes turns between them:
////
//// - The front goes from the oldest item to the end. What it finds of an
////   instance that is at work is passed over.
//// - When a lane ends whose instance was passed over, a look goes on with the
////   first item of it that was. So how long that waits does not depend on what
////   others have behind it.
//// - A walk goes through what is behind the front, for what came due there
////   again or was committed late.
////
//// It knows no store: `Rules` has the look and the delivery, and the tests
//// give their own.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order.{type Order, Eq, Gt, Lt}

/// Items of one look, and lanes at once.
pub const size = 16

/// While something is delivered, a walk rests after each look for so many times
/// as long as the look took. So however much it goes through, it takes a tenth of
/// one connection from the deliveries.
const walk_rests = 9

/// Of so many instances a page remembers that it passed one over. The front
/// goes no further until there are fewer.
pub const most_passed = 256

/// How long the application may take to name the lanes of one look, in
/// milliseconds. It is a decoder and a pure function for each item.
const naming = 1000

pub type Rules(item, instance, fault) {
  Rules(
    /// The next `size` due items after this one, or the oldest.
    look: fn(Option(item)) -> Result(List(item), fault),
    /// How two items stand in the queue.
    order: fn(item, item) -> Order,
    /// Items with the same value here are delivered one after the other. This
    /// is the application's code, and may fail in any way.
    lane: fn(item) -> instance,
    /// So is this.
    deliver: fn(item) -> Result(Nil, fault),
    /// How long that may run, in milliseconds, before it is ended.
    limit: Int,
    /// Record that an item was not delivered. This is Folio's own.
    failed: fn(item, Failure(fault)) -> Result(Next, fault),
    /// What a look ends with whose process is gone.
    lost: fault,
    /// Whether the worker stops.
    halted: fn() -> Bool,
    /// How long to wait after nothing was found, in milliseconds.
    idle: Int,
  )
}

/// Why an item was not delivered.
pub type Failure(fault) {
  Fault(fault)
  /// Its process ended without an answer: a process that it was linked to
  /// failed, or somebody killed it.
  Died
  /// It ran past the limit and was ended.
  Endless
}

/// After a failure: go on with the lane, or stop it and have the loop wait this
/// long before its next look.
pub type Next {
  Continue
  Stop(delay: Int)
}

/// Whose items wait for each other.
type Owner(item, instance) {
  Instance(instance)
  /// The application's code did not say whose this item is. It is not
  /// delivered: that is its failure.
  Nameless(item, why: Unnamed)
}

type Unnamed {
  NamingDied
  NamingEndless
}

type Lane(item, instance) {
  Lane(
    owner: Owner(item, instance),
    /// What it was given, to know these again in a look.
    had: List(item),
    /// Those not done, the one at work first.
    left: List(item),
    work: Work,
  )
}

type Work {
  /// All places are taken.
  Waits
  Delivers(Task)
  Records(Task)
  /// It stays until the look under way has ended, which may show what it had.
  Over
}

/// An instance with an item that was passed over.
type Passed(item) {
  Passed(
    /// Its first such item is behind this one.
    after: Option(item),
    /// Before that a walk has met one that is due again, behind this one.
    again: Option(Option(item)),
    /// And its last is this one.
    last: item,
    /// The number of the look after which its turn began.
    since: Int,
  )
}

type Look(item, instance) {
  Front
  NextOf(Owner(item, instance))
  Walk
}

type Page(item, instance, fault) {
  Page(
    /// No two of one owner.
    lanes: List(Lane(item, instance)),
    /// Only owners whose earliest known item is behind the front.
    passed: Dict(Owner(item, instance), Passed(item)),
    looking: Option(#(Task, Look(item, instance), Option(item))),
    /// When that began.
    since: Int,
    /// How many looks there were.
    looks: Int,
    /// The latest one was from the front, and the latest other one was a walk.
    fronted: Bool,
    walked: Bool,
    /// The latest one for an instance was for the one with the oldest place.
    oldest: Bool,
    /// Where the front is.
    cursor: Option(item),
    /// Whether it has found the end, and when it looks there again.
    ended: Bool,
    at: Int,
    /// Since it last began to look: whether a lane ended, whose turns may have
    /// queued work, and whether a loop was woken.
    stirred: Bool,
    woken: Bool,
    /// Where a walk is.
    walk: Option(Option(item)),
    /// One is to begin at once, or else at this time.
    due: Bool,
    rest: Int,
    /// When a look of a walk may begin.
    pace: Int,
    /// No look before this time: a lane asked for a pause.
    pause: Int,
    fault: Option(fault),
  )
}

/// What the processes of a page answer with.
type Outcome(item, instance, fault) {
  Looked(Result(List(#(item, Owner(item, instance))), fault))
  Delivered(Result(Nil, fault))
  Recorded(Result(Next, fault))
}

/// One page. Gives how long the loop waits until the next.
pub fn step(rules: Rules(item, instance, fault)) -> Result(Int, fault) {
  use <- bool.guard(rules.halted(), Ok(rules.idle))
  let now = clock()
  run(
    rules,
    Page(
      lanes: [],
      passed: dict.new(),
      looking: None,
      since: now,
      looks: 0,
      fronted: False,
      walked: False,
      oldest: False,
      cursor: None,
      ended: False,
      at: now,
      stirred: False,
      woken: False,
      walk: None,
      due: False,
      rest: now,
      pace: now,
      pause: now,
      fault: None,
    ),
  )
}

/// After a fault, and when the worker stops, nothing more is begun, and the
/// page ends with its last lane: so a stop, and the pause after a fault, wait
/// for every turn and every receiver's call.
fn closed(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
) -> Bool {
  page.fault != None || rules.halted()
}

fn run(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
) -> Result(Int, fault) {
  let closed = closed(rules, page)
  let page = case closed {
    True -> page
    False -> page |> fill(rules, _) |> look(rules, _)
  }
  let at_work = running(page) > 0
  case page.looking, page.fault {
    Some(#(task, _, _)), _ if closed && !at_work -> {
      end(task)
      run(rules, Page(..page, looking: None))
    }
    None, Some(fault) if !at_work -> Error(fault)
    None, None if !at_work -> Ok(left(int.max(page.at, page.pause)))
    _, _ -> {
      let within = case closed || page.looking != None || full(page) {
        True -> None
        False -> Some(left(int.max(soonest(page), page.pause)))
      }
      run(rules, case event(within) {
        Quiet -> page
        Woken -> Page(..page, woken: True, due: True)
        Ended(task, answer) -> ended(rules, page, task, answer)
      })
    }
  }
}

/// When the next look is, if nothing happens before.
fn soonest(page: Page(item, instance, fault)) -> Int {
  case page.cursor {
    None -> page.at
    Some(_) -> int.min(page.at, walks(page))
  }
}

/// When the next look of a walk is.
fn walks(page: Page(item, instance, fault)) -> Int {
  case page.walk != None || page.due {
    True if page.lanes == [] -> page.since
    True -> page.pace
    False -> int.max(page.rest, page.pace)
  }
}

fn running(page: Page(item, instance, fault)) -> Int {
  use lane <- list.count(page.lanes)
  case lane.work {
    Delivers(_) | Records(_) -> True
    Waits | Over -> False
  }
}

fn full(page: Page(item, instance, fault)) -> Bool {
  running(page) >= size
}

// --- lanes ------------------------------------------------------------------

/// Begin the lanes that wait, as long as there are places.
fn fill(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
) -> Page(item, instance, fault) {
  case list.find(page.lanes, fn(lane) { lane.work == Waits }), full(page) {
    Ok(lane), False -> fill(rules, begun(rules, page, lane))
    _, _ -> page
  }
}

/// Go on with the first item that is left to a lane, in a process of its own.
fn begun(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
  lane: Lane(item, instance),
) -> Page(item, instance, fault) {
  case lane.left, lane.owner {
    [item, ..], Instance(_) -> {
      let deliver = rules.deliver
      let task = begin(fn() { Delivered(deliver(item)) }, Some(rules.limit))
      put(page, Lane(..lane, work: Delivers(task)))
    }
    [item, ..], Nameless(_, NamingDied) -> record(rules, page, lane, item, Died)
    [item, ..], Nameless(_, NamingEndless) ->
      record(rules, page, lane, item, Endless)
    [], _ -> over(page, lane)
  }
}

fn record(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
  lane: Lane(item, instance),
  item: item,
  why: Failure(fault),
) -> Page(item, instance, fault) {
  let failed = rules.failed
  let task = begin(fn() { Recorded(failed(item, why)) }, None)
  put(page, Lane(..lane, work: Records(task)))
}

fn put(
  page: Page(item, instance, fault),
  lane: Lane(item, instance),
) -> Page(item, instance, fault) {
  let lanes = {
    use one <- list.map(page.lanes)
    case one.owner == lane.owner {
      True -> lane
      False -> one
    }
  }
  Page(..page, lanes:)
}

fn ended(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
  task: Task,
  answer: Answer(Outcome(item, instance, fault)),
) -> Page(item, instance, fault) {
  let lane = {
    use lane <- list.find(page.lanes)
    lane.work == Delivers(task) || lane.work == Records(task)
  }
  case lane, page.looking {
    Ok(Lane(left: [item, ..rest], ..) as lane), _ -> {
      let next = fn() {
        let lane = Lane(..lane, left: rest)
        // A stopping worker begins no further item; the rest stays pending.
        case closed(rules, page) {
          True -> over(page, lane)
          False -> begun(rules, page, lane)
        }
      }
      let record = record(rules, page, lane, item, _)
      case answer, lane.work {
        Returned(Delivered(Ok(Nil))), _ | Returned(Recorded(Ok(Continue))), _ ->
          next()
        Returned(Delivered(Error(fault))), _ -> record(Fault(fault))
        DiedFirst, Delivers(_) -> record(Died)
        TooLate, Delivers(_) -> record(Endless)
        Returned(Recorded(Ok(Stop(delay)))), _ ->
          stopped(rules, page, lane, item, rest, delay)
        // The first one is told. The others are of the same store, at one time.
        Returned(Recorded(Error(fault))), _ ->
          Page(..page, fault: option.or(page.fault, Some(fault)))
          |> over(lane)
        // It could not be recorded, so the item is still due.
        _, _ -> stopped(rules, page, lane, item, rest, rules.idle)
      }
    }
    _, Some(#(_, kind, from)) -> {
      let page = Page(..page, looking: None)
      let page = case answer {
        Returned(Looked(Ok(found))) -> seen(rules, page, kind, from, found)
        Returned(Looked(Error(fault))) ->
          Page(..page, fault: option.or(page.fault, Some(fault)))
        _ -> Page(..page, fault: option.or(page.fault, Some(rules.lost)))
      }
      list.filter(page.lanes, fn(lane) { lane.work == Over })
      |> list.fold(page, over)
    }
    _, None -> page
  }
}

/// A lane stops at its first failure. What it did not begin is passed over.
fn stopped(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
  lane: Lane(item, instance),
  item: item,
  rest: List(item),
  delay: Int,
) -> Page(item, instance, fault) {
  let passed = case list.last(rest), dict.get(page.passed, lane.owner) {
    Error(Nil), _ -> page.passed
    Ok(last), known -> {
      let known = case known {
        Ok(known) ->
          Passed(
            ..known,
            after: Some(item),
            last: later(rules, known.last, last),
          )
        Error(Nil) -> Passed(Some(item), None, last, page.looks)
      }
      dict.insert(page.passed, lane.owner, known)
    }
  }
  Page(..page, passed:, pause: int.max(page.pause, clock() + delay))
  |> over(lane)
}

/// The lane has ended. The turn of its instance to be looked for begins.
fn over(
  page: Page(item, instance, fault),
  lane: Lane(item, instance),
) -> Page(item, instance, fault) {
  let page = Page(..page, stirred: True)
  use <- bool.lazy_guard(page.looking != None, fn() {
    put(page, Lane(..lane, work: Over))
  })
  let lanes = list.filter(page.lanes, fn(one) { one.owner != lane.owner })
  let passed = case dict.get(page.passed, lane.owner) {
    Ok(known) ->
      dict.insert(page.passed, lane.owner, Passed(..known, since: page.looks))
    Error(Nil) -> page.passed
  }
  Page(..page, lanes:, passed:)
}

// --- looks ------------------------------------------------------------------

/// Begin a look if a lane could begin with what it finds, and there is one to
/// make. Lanes that wait have begun before.
fn look(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
) -> Page(item, instance, fault) {
  let now = clock()
  use <- bool.guard(
    full(page) || page.looking != None || page.pause > now,
    page,
  )
  case which(rules, page, now) {
    Error(Nil) -> page
    Ok(#(kind, from)) -> {
      let page = case kind, page.walk {
        Front, _ -> Page(..page, fronted: True, stirred: False, woken: False)
        NextOf(_), _ ->
          Page(..page, fronted: False, walked: False, oldest: !page.oldest)
        Walk, Some(_) -> Page(..page, fronted: False, walked: True)
        Walk, None ->
          Page(..page, fronted: False, walked: True, walk: Some(None))
      }
      let page = case kind, from {
        // From the oldest item the front is a walk too.
        Front, None -> Page(..page, due: False, rest: now + rules.idle)
        Walk, None -> Page(..page, due: False)
        _, _ -> page
      }
      let Rules(look:, lane:, ..) = rules
      let task = begin(fn() { Looked(found(look, lane, from)) }, None)
      Page(
        ..page,
        looking: Some(#(task, kind, from)),
        since: now,
        looks: page.looks + 1,
      )
    }
  }
}

/// The front and the others take turns, and so do a walk and the instances that
/// were passed over.
fn which(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
  now: Int,
) -> Result(#(Look(item, instance), Option(item)), Nil) {
  let front = case dict.size(page.passed) < most_passed {
    False -> Error(Nil)
    True ->
      case
        !page.ended
        || page.at <= now
        || page.woken
        // Work is fetched in portions while there is much of it.
        || page.stirred
        && running(page) <= size / 2
      {
        True -> Ok(#(Front, page.cursor))
        False -> Error(Nil)
      }
  }
  let walk = case page.cursor {
    Some(_) ->
      case walks(page) <= now {
        True -> Ok(#(Walk, option.flatten(page.walk)))
        False -> Error(Nil)
      }
    None -> Error(Nil)
  }
  let next = next(rules, page)
  let others = case page.walked {
    True -> or(next, walk)
    False -> or(walk, next)
  }
  case page.fronted {
    True -> or(others, front)
    False -> or(front, others)
  }
}

fn or(one: Result(a, Nil), other: Result(a, Nil)) -> Result(a, Nil) {
  case one {
    Ok(_) -> one
    Error(Nil) -> other
  }
}

/// Of the instances that were passed over and have no lane, the one with the
/// oldest place. So they go through what lies between their items together. Every
/// second time it is the one whose turn it is, or one whose items fail and are due
/// again would always be first.
fn next(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
) -> Result(#(Look(item, instance), Option(item)), Nil) {
  let first = {
    use first, owner, known <- dict.fold(page.passed, None)
    use <- bool.guard(at_work(page, owner), first)
    let place = option.unwrap(known.again, known.after)
    let one = Some(#(owner, place, known.since))
    case first {
      None -> one
      Some(#(_, least, since)) -> {
        let sooner = case page.oldest {
          False -> before(rules, place, least)
          True -> known.since < since
        }
        case sooner {
          True -> one
          False -> first
        }
      }
    }
  }
  case first {
    Some(#(owner, place, _)) -> Ok(#(NextOf(owner), place))
    None -> Error(Nil)
  }
}

fn at_work(
  page: Page(item, instance, fault),
  owner: Owner(item, instance),
) -> Bool {
  list.any(page.lanes, fn(lane) { lane.owner == owner })
}

/// A look at the queue, and whose the items are.
fn found(
  look: fn(Option(item)) -> Result(List(item), fault),
  lane: fn(item) -> instance,
  from: Option(item),
) -> Result(List(#(item, Owner(item, instance))), fault) {
  case look(from) {
    Error(fault) -> Error(fault)
    Ok(items) ->
      Ok({
        use #(item, answer) <- list.map(list.zip(
          items,
          each(items, lane, naming),
        ))
        #(item, case answer {
          Returned(instance) -> Instance(instance)
          DiedFirst -> Nameless(item, NamingDied)
          TooLate -> Nameless(item, NamingEndless)
        })
      })
  }
}

type Seen(item, instance) {
  Seen(
    /// The latest item, whatever became of it.
    upto: Option(item),
    lanes: List(#(Owner(item, instance), List(item))),
    passed: Dict(Owner(item, instance), Passed(item)),
    all: Bool,
  )
}

/// Make lanes of what a look has found after `from`.
fn seen(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
  kind: Look(item, instance),
  from: Option(item),
  found: List(#(item, Owner(item, instance))),
) -> Page(item, instance, fault) {
  let seen = {
    use seen, #(item, owner) <- list.fold_until(
      found,
      Seen(from, [], page.passed, True),
    )
    let on = Seen(..seen, upto: Some(item))
    use <- bool.guard(had(rules, page, item), list.Continue(on))
    let known = dict.get(seen.passed, owner)
    // Its first item that was passed over comes before these.
    let hidden = case known {
      Ok(known) -> before(rules, known.after, from)
      Error(Nil) -> False
    }
    case at_work(page, owner) || hidden, known {
      False, _ -> {
        let items = case list.key_find(seen.lanes, owner) {
          Ok(items) -> items
          Error(Nil) -> []
        }
        let lanes = list.key_set(seen.lanes, owner, [item, ..items])
        list.Continue(Seen(..on, lanes:))
      }
      True, Ok(known) -> {
        let last = later(rules, known.last, item)
        let again = case before(rules, known.after, Some(item)) {
          True -> known.again
          False -> option.or(known.again, Some(seen.upto))
        }
        let known = Passed(..known, again:, last:)
        let passed = dict.insert(seen.passed, owner, known)
        list.Continue(Seen(..on, passed:))
      }
      True, Error(Nil) ->
        case dict.size(seen.passed) < most_passed, kind {
          True, _ -> {
            let known = Passed(seen.upto, None, item, page.looks)
            let passed = dict.insert(seen.passed, owner, known)
            list.Continue(Seen(..on, passed:))
          }
          False, Front -> list.Stop(Seen(..seen, all: False))
          // It is found again by another walk.
          False, _ -> list.Continue(on)
        }
    }
  }
  let ended = seen.all && list.length(found) < size
  let passed = {
    use passed, owner, known <- dict.fold(seen.passed, seen.passed)
    let #(known, passed) = case kind == NextOf(owner) {
      False -> #(known, passed)
      True -> {
        let known = Passed(..known, again: None, since: page.looks)
        #(known, dict.insert(passed, owner, known))
      }
    }
    let looked =
      !at_work(page, owner)
      && !before(rules, known.after, from)
      && { ended || before(rules, known.after, seen.upto) }
    use <- bool.guard(!looked, passed)
    case ended || !before(rules, seen.upto, Some(known.last)) {
      True -> dict.delete(passed, owner)
      False -> dict.insert(passed, owner, Passed(..known, after: seen.upto))
    }
  }
  let lanes =
    list.map(seen.lanes, fn(lane) {
      let items = list.reverse(lane.1)
      Lane(lane.0, had: items, left: items, work: Waits)
    })
  let page = Page(..page, passed:, lanes: list.append(page.lanes, lanes))
  case kind {
    NextOf(_) -> page
    Front -> {
      let cursor = case ended && dict.is_empty(passed) {
        True -> None
        False -> seen.upto
      }
      let at = clock() + rules.idle
      Page(..page, cursor:, ended:, at:)
    }
    Walk -> {
      let now = clock()
      let pace = now + walk_rests * { now - page.since }
      case ended || !before(rules, seen.upto, page.cursor) {
        True -> Page(..page, walk: None, rest: now + rules.idle, pace:)
        False -> Page(..page, walk: Some(seen.upto), pace:)
      }
    }
  }
}

/// Whether a lane had this item. A look that began before the item was done may
/// still show it.
fn had(
  rules: Rules(item, instance, fault),
  page: Page(item, instance, fault),
  item: item,
) -> Bool {
  use lane <- list.any(page.lanes)
  use one <- list.any(lane.had)
  rules.order(one, item) == Eq
}

/// Whether a place in the queue is before another one. None is before the oldest.
fn before(
  rules: Rules(item, instance, fault),
  one: Option(item),
  other: Option(item),
) -> Bool {
  case one, other {
    _, None -> False
    None, Some(_) -> True
    Some(one), Some(other) -> rules.order(one, other) == Lt
  }
}

fn later(rules: Rules(item, instance, fault), one: item, other: item) -> item {
  case rules.order(one, other) {
    Gt -> one
    Eq | Lt -> other
  }
}

// --- processes ---------------------------------------------------------------

/// A process of this page.
type Task

type Answer(outcome) {
  Returned(outcome)
  DiedFirst
  TooLate
}

type Event(outcome) {
  Ended(Task, Answer(outcome))
  /// A message is gone that another one follows, which may be in this queue.
  Woken
  Quiet
}

/// Do this in a process of its own, which does not outlive the page. With a
/// limit it is ended after so many milliseconds. Whatever is the application's
/// needs one.
@external(erlang, "folio_poller", "begin_task")
fn begin(work: fn() -> outcome, limit: Option(Int)) -> Task

/// End it. It says nothing more.
@external(erlang, "folio_poller", "end_task")
fn end(task: Task) -> Nil

/// What happens first, within so many milliseconds.
@external(erlang, "folio_poller", "event")
fn event(within: Option(Int)) -> Event(outcome)

/// What this gives for each item, beside what fails for others or takes longer
/// than so many milliseconds.
@external(erlang, "folio_poller", "each")
fn each(items: List(a), name: fn(a) -> b, within: Int) -> List(Answer(b))

@external(erlang, "folio_ffi", "clock")
fn clock() -> Int

@external(erlang, "folio_ffi", "left")
fn left(until: Int) -> Int
