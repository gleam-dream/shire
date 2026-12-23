//// For an operator: what waits, for whom, since when, and whether a person has
//// to act. `look` reads the database, and `heard` is what the program itself has
//// to say while it runs.

import contracts/ids.{type Household}
import contracts/postgres as sales
import contracts/switch.{
  type Switch, Active, AskingGrid, Checking, Fixed, Outdated, Refused, Review,
  Scheduled, Unclear, Withdrawn,
}
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import shire/error.{type Fault}
import shire/event.{type Announced}
import shire/port.{type Postgres}
import shire/runtime.{type Quarantined, type Queued, type Store}
import shire/telemetry
import supplier.{type Supplier, Stores}

/// A context with its store that has every link, and what it asks others.
pub type Context {
  Context(
    name: String,
    store: Store(Postgres),
    asks: List(Question),
    /// What waits for somebody whom Shire does not know of.
    others: fn() -> Result(List(Line), Fault),
  )
}

/// An outlet whose items are owed an answer, and the longest that may take.
pub type Question {
  Question(
    of: String,
    unanswered: fn() -> Result(List(String), Fault),
    within: Duration,
  )
}

pub fn contexts(app: Supplier) -> List(Context) {
  let doubts =
    Question(
      "doubts",
      fn() { runtime.unanswered(app.stores.billing, app.billing.doubts) },
      // Metering gives up after 14 days.
      within: duration.hours(24 * 15),
    )
  let Stores(metering:, contracts:, billing:) = app.stores
  let debts =
    Question(
      "questions about debts",
      fn() { runtime.unanswered(contracts, app.contracts.debt) },
      // Billing answers at once.
      within: duration.hours(1),
    )
  let meters =
    Question(
      "questions about meters",
      fn() { runtime.unanswered(contracts, app.contracts.meter) },
      // Metering gives up after two visits, of 15 days each.
      within: duration.hours(24 * 31),
    )
  let nobody = fn() { Ok([]) }
  [
    Context("metering", metering, [], nobody),
    Context("contracts", contracts, [debts, meters], fn() {
      sales.open_switches(contracts) |> result.map(by_whom)
    }),
    Context("billing", billing, [doubts], nobody),
  ]
}

/// One line for each of those outside the program that switches wait for.
fn by_whom(switches: List(#(Household, Switch))) -> List(Line) {
  let waits = {
    use #(_, switch) <- list.filter_map(switches)
    case switch.stage {
      Review(_) -> Ok(#("a review", Decide))
      AskingGrid(_) -> Ok(#("the grid operator", Nothing))
      Unclear(_) -> Ok(#("the grid operator", Telephone))
      // Questions to the other contexts, and the calendar.
      Checking(..) | Scheduled(_) | Fixed(_) -> Error(Nil)
      // The ends. None of them is open.
      Active(_) | Refused(_) | Withdrawn | Outdated -> Error(Nil)
    }
  }
  use #(#(whom, act), same) <- list.map(
    dict.to_list(list.group(waits, fn(wait) { wait })),
  )
  Line("contracts", whom, list.length(same), None, act)
}

pub type Line {
  Line(
    context: String,
    whom: String,
    waiting: Int,
    /// None if it is all for later, or if nobody wrote it down.
    since: Option(Timestamp),
    act: Act,
  )
}

pub type Act {
  /// It goes on by itself.
  Nothing
  /// The items are paused. Repair the cause, then call `runtime.resume_all` with
  /// this reason.
  Repair(reason: String)
  /// This program has nobody who takes them: another release must have, or the
  /// receiver is gone.
  Serve
  /// Nobody takes them, though this program could: no worker runs, or it is that
  /// far behind.
  StartWorker
  /// The answer should be here by now. `runtime.send_again` asks again.
  AskAgain
  /// Somebody has to approve or reject a switch: `switch.Reviewed`.
  Decide
  /// The grid operator has not answered in time. Ask by telephone, and record what
  /// it says: `switch.GridAnswered`.
  Telephone
}

/// One line for each queue that something waits in, for each reason in the
/// quarantine and for each outlet without all its answers, those first that need a
/// person. `patience` is how long an item may be there to take before nobody
/// seems to take it.
pub fn look(
  contexts: List(Context),
  patience: Duration,
) -> Result(List(Line), Fault) {
  use lines <- result.map(list.try_map(contexts, look_at(_, patience)))
  let #(quiet, urgent) =
    list.partition(list.flatten(lines), fn(line) { line.act == Nothing })
  list.append(urgent, quiet)
}

fn look_at(context: Context, patience: Duration) -> Result(List(Line), Fault) {
  let store = context.store
  use now <- result.try(runtime.now(store))
  use backlog <- result.try(runtime.backlog(store))
  use queues <- result.try(case backlog.pending {
    0 -> Ok([])
    _ -> runtime.queues(store)
  })
  use paused <- result.try(case backlog.paused {
    0 -> Ok([])
    _ -> runtime.quarantined(store, 1000)
  })
  use events <- result.try(event.overview(store))
  use questions <- result.try(list.try_map(context.asks, open(context, _, now)))
  use others <- result.map(context.others())
  list.flatten([
    list.map(by_reason(paused), fn(items) { repair(context, items) }),
    list.filter_map(queues, waiting(context, _, before(now, patience))),
    list.flat_map(events, unserved(context, _)),
    option.values(questions),
    others,
  ])
}

fn by_reason(
  items: List(Quarantined),
) -> List(#(Quarantined, List(Quarantined))) {
  list.group(items, fn(item) { #(item.workflow, item.reason) })
  |> dict.values
  |> list.filter_map(fn(items) {
    // The first that was due speaks for all.
    list.sort(items, fn(a, b) { timestamp.compare(a.due, b.due) })
    |> list.first
    |> result.map(fn(first) { #(first, items) })
  })
}

fn repair(context: Context, of: #(Quarantined, List(Quarantined))) -> Line {
  let #(first, items) = of
  Line(
    context.name,
    first.workflow,
    list.length(items),
    Some(first.due),
    Repair(first.reason),
  )
}

fn waiting(
  context: Context,
  queued: Queued,
  long_ago: Timestamp,
) -> Result(Line, Nil) {
  let #(whom, act) = case queued.queue {
    runtime.Own -> #("its own workflows", Nothing)
    runtime.Outlet(name) | runtime.Event(name) | runtime.Reply(name) -> #(
      name,
      Nothing,
    )
    runtime.Subscriber(event, name) -> #(event <> "/" <> name, Nothing)
    runtime.Unserved(name) -> #(name, Serve)
  }
  let act = case act, queued.untaken {
    Nothing, Some(since) ->
      case timestamp.compare(since, long_ago) {
        order.Lt -> StartWorker
        order.Eq | order.Gt -> Nothing
      }
    _, _ -> act
  }
  case queued.pending - queued.paused {
    0 -> Error(Nil)
    count -> Ok(Line(context.name, whom, count, queued.oldest, act))
  }
}

/// The listeners that this program does not know. As long as nothing waits for
/// one, no queue shows it.
fn unserved(context: Context, announced: Announced) -> List(Line) {
  use listener <- list.filter_map(announced.subscribers)
  case listener.linked, listener.ended, listener.queued.pending {
    False, None, 0 -> {
      let whom = announced.event <> "/" <> listener.name
      Ok(Line(context.name, whom, 0, None, Serve))
    }
    _, _, _ -> Error(Nil)
  }
}

fn open(
  context: Context,
  question: Question,
  now: Timestamp,
) -> Result(Option(Line), Fault) {
  use ids <- result.try(question.unanswered())
  use asked <- result.map(
    list.try_map(ids, runtime.audit_delivery(context.store, _)),
  )
  let times = list.map(option.values(asked), fn(turn) { turn.time })
  use since <- option.map(
    option.from_result(list.max(times, fn(a, b) { timestamp.compare(b, a) })),
  )
  let act = case timestamp.compare(since, before(now, question.within)) {
    order.Lt -> AskAgain
    order.Eq | order.Gt -> Nothing
  }
  let whom = "answers to " <> question.of
  Line(context.name, whom, list.length(ids), Some(since), act)
}

fn before(now: Timestamp, by: Duration) -> Timestamp {
  timestamp.add(now, duration.difference(by, duration.seconds(0)))
}

pub fn to_text(lines: List(Line)) -> String {
  use text, line <- list.fold(lines, "")
  let since = case line.since {
    Some(since) -> " since " <> timestamp.to_rfc3339(since, duration.seconds(0))
    None -> ""
  }
  let act = case line.act {
    Nothing -> "nothing to do"
    Repair(reason) -> "ACT: repair \"" <> reason <> "\", then resume"
    Serve -> "ACT: no receiver in this program"
    StartWorker -> "ACT: no worker takes them"
    AskAgain -> "ACT: the answer is late, send the question again"
    Decide -> "ACT: approve or reject it"
    Telephone -> "ACT: the answer is late, ask by telephone"
  }
  text
  <> line.context
  <> ": "
  <> int.to_string(line.waiting)
  <> " for "
  <> line.whom
  <> since
  <> ": "
  <> act
  <> "\n"
}

/// What a log should say of an event of the program's `telemetry.observer`.
pub fn heard(event: telemetry.Event) -> Option(String) {
  case event {
    telemetry.Quarantined(context, workflow, work, fault) ->
      Some(
        context <> ": paused " <> work <> " for " <> workflow <> ": " <> fault,
      )
    telemetry.Unheard(context, event, _) ->
      Some(context <> ": nobody listens to " <> event)
    telemetry.PageLost(context) ->
      Some(context <> ": a part of the worker was killed")
    telemetry.WorkerStarted(context) -> Some(context <> ": a worker started")
    telemetry.Dropped(events) ->
      Some(int.to_string(events) <> " events were not seen")
    telemetry.Called(..) -> None
  }
}
