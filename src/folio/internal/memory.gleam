import folio/error.{type Fault}
import folio/internal/protocol as p
import folio/internal/subscription.{type Fixed, type Subscription}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string

pub opaque type State {
  State(
    entries: Dict(String, p.Saved),
    pending: Dict(String, p.Work),
    /// What turns owed, by receipt, each with who is to hear of it.
    owed: Dict(String, #(p.Obligation, Option(p.Asker))),
    /// Empty, unless the store stands for a deployment on PostgreSQL.
    origin: String,
    subscriptions: List(Subscription),
    outlets: Dict(String, Fixed),
  )
}

pub fn empty() -> State {
  State(dict.new(), dict.new(), dict.new(), "", [], dict.new())
}

/// The state of a deployment with this identity and these subscriptions.
pub fn alike(
  state: State,
  origin: String,
  subscriptions: List(Subscription),
) -> State {
  State(..state, origin:, subscriptions:)
}

pub fn subscriptions(state: State, event: String) -> List(Subscription) {
  use one <- list.filter(state.subscriptions)
  one.event == event
}

pub fn subscribe(state: State, new: Subscription) -> State {
  let subscriptions =
    [new, ..state.subscriptions]
    |> list.sort(fn(a, b) { string.compare(a.subscriber, b.subscriber) })
  State(..state, subscriptions:)
}

/// Where an outlet's messages go since its first use.
pub fn outlet(state: State, name: String) -> Option(Fixed) {
  option.from_result(dict.get(state.outlets, name))
}

pub fn fix_outlet(state: State, name: String, to: Fixed) -> State {
  State(..state, outlets: dict.insert(state.outlets, name, to))
}

/// The queue with each item as `with` makes it, without those it gives none for.
pub fn requeue(state: State, with: fn(p.Work) -> Result(p.Work, Nil)) -> State {
  let pending =
    list.filter_map(dict.values(state.pending), with)
    |> list.map(fn(work) { #(work.id, work) })
    |> dict.from_list
  State(..state, pending:)
}

/// Whether to queue this, as `announce` and `copy` decide it in SQL.
fn queues(state: State, action: p.Action) -> Result(Bool, Fault) {
  case action {
    p.Announce(work) ->
      case dict.get(state.pending, work.id) {
        Ok(other) if other.message != work.message -> Error(error.ReusedId)
        waits -> Ok(waits == Error(Nil))
      }
    p.Copy(work) ->
      Ok(
        !dict.has_key(state.pending, work.id)
        && !dict.has_key(state.entries, work.id),
      )
    p.Queue(_) | p.Cancel(_) | p.Settle(_) -> Ok(True)
  }
}

fn clear(pending: Dict(String, p.Work), slot: String) -> Dict(String, p.Work) {
  dict.filter(pending, fn(_, w) { w.slot != Some(slot) })
}

fn change(
  pending: Dict(String, p.Work),
  action: p.Action,
) -> Dict(String, p.Work) {
  case action {
    p.Settle(_) -> pending
    p.Cancel(slot) -> clear(pending, slot)
    p.Queue(work) | p.Announce(work) | p.Copy(work) -> {
      let remaining = case work.slot {
        None -> pending
        Some(slot) -> clear(pending, slot)
      }
      dict.insert(remaining, work.id, work)
    }
  }
}

/// The queue without this item, if it is still the one that was read, as
/// `take.sql` has it.
fn take(
  pending: Dict(String, p.Work),
  work: p.Work,
) -> Result(Dict(String, p.Work), Fault) {
  case dict.get(pending, work.id) == Ok(work) {
    True -> Ok(dict.delete(pending, work.id))
    False -> Error(error.Obsolete)
  }
}

pub fn transact(
  state: State,
  data: mode,
  request: p.Dispatch,
  now: Int,
  run: p.Run(mode),
) -> Result(#(State, mode, p.Saved), Fault) {
  let session =
    p.Session(
      data:,
      receipt: fn() { Ok(entry(state, request.id)) },
      take: fn(work) { take(state.pending, work) |> result.replace(Nil) },
      // A load cannot write, and a save returns a new value, so one that is
      // refused left nothing.
      unwritten: fn(_) { Ok(Nil) },
      mark: fn(_) { Ok(Nil) },
      undo: fn() { Ok(Nil) },
      written: fn() { Ok(0) },
      trial: fn(run) { run() },
      subscribers: fn(event) {
        subscription.heard_by(subscriptions(state, event))
        |> list.map(fn(one) { one.subscriber })
        |> Ok
      },
      now:,
      origin: state.origin,
    )
  use attempt <- result.try(run(session))
  // The item goes with a turn, and with a repeat of one.
  let remaining =
    p.source(request.cause)
    |> option.to_result(error.Obsolete)
    |> result.try(take(state.pending, _))
    |> result.unwrap(state.pending)
  case attempt {
    p.Replay(receipt) -> {
      let #(owed, receipt) =
        ask_again(state.owed, receipt, p.asker_of(request.cause))
      Ok(#(State(..state, pending: remaining, owed:), data, receipt))
    }
    p.Commit(receipt, actions, data, _) -> {
      let owed = case p.reply(receipt) {
        Ok(p.Later) -> {
          let owing = p.Obligation(receipt.id, receipt.owner, None)
          dict.insert(state.owed, receipt.id, #(
            owing,
            p.asker_of(request.cause),
          ))
        }
        _ -> state.owed
      }
      use #(owed, replies) <- result.try(settle(
        owed,
        receipt,
        p.depth(request.cause),
        actions,
      ))
      use actions <- result.map(
        list.try_fold(actions, [], fn(all, action) {
          use queued <- result.map(queues(state, action))
          case queued {
            True -> [action, ..all]
            False -> all
          }
        }),
      )
      let actions = list.reverse(actions)
      let state =
        State(
          ..state,
          entries: dict.insert(state.entries, receipt.id, receipt),
          pending: list.append(actions, list.map(replies, p.Queue))
            |> list.fold(remaining, change),
          owed:,
        )
      #(state, data, receipt)
    }
  }
}

/// As `ask_again` in `postgres`.
fn ask_again(
  owed: Dict(String, #(p.Obligation, Option(p.Asker))),
  receipt: p.Saved,
  asker: Option(p.Asker),
) {
  case asker, dict.get(owed, receipt.id) {
    Some(_), Ok(#(obligation, heard_by)) -> #(
      case obligation.settled, heard_by {
        None, None -> dict.insert(owed, receipt.id, #(obligation, asker))
        _, _ -> owed
      },
      p.heard(receipt, obligation.settled),
    )
    _, _ -> #(owed, receipt)
  }
}

fn settle(
  owed: Dict(String, #(p.Obligation, Option(p.Asker))),
  receipt: p.Saved,
  depth: Int,
  actions: List(p.Action),
) {
  case actions {
    [p.Settle(reply), ..] -> {
      let open =
        dict.filter(owed, fn(_, one) {
          { one.0 }.owner == receipt.owner && { one.0 }.settled == None
        })
      use <- bool.guard(
        open == dict.new(),
        Error(error.Invalid(p.unsettled(receipt))),
      )
      let settled =
        dict.map_values(open, fn(_, one) {
          #(p.Obligation(..one.0, settled: Some(reply)), one.1)
        })
      let askers = dict.to_list(open) |> list.map(fn(one) { #(one.0, one.1.1) })
      let replies =
        p.late(receipt, list.length(actions) - 1, reply, depth, askers)
      Ok(#(dict.merge(owed, settled), list.map(replies, fn(r) { r.1 })))
    }
    _ -> Ok(#(owed, []))
  }
}

pub fn obligation(state: State, id: String) -> Option(p.Obligation) {
  dict.get(state.owed, id)
  |> result.map(fn(one) { one.0 })
  |> option.from_result
}

pub fn due(state: State, now: Int, limit: Int) -> List(p.Work) {
  pending(state)
  |> list.filter(fn(w) { w.due <= now && !waits(state, w) })
  |> list.take(limit)
}

/// Whether something that this item follows is in the queue.
pub fn waits(state: State, work: p.Work) -> Bool {
  p.follows(work) && list.any(dict.values(state.pending), p.waits_for(work, _))
}

/// All queued work, oldest due time first.
pub fn pending(state: State) -> List(p.Work) {
  use a, b <- list.sort(dict.values(state.pending))
  int.compare(a.due, b.due)
  |> order.lazy_break_tie(fn() { string.compare(a.id, b.id) })
}

pub fn entry(state: State, id: String) -> Option(p.Saved) {
  option.from_result(dict.get(state.entries, id))
}
