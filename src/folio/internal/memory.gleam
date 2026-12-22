import folio/error.{type Fault}
import folio/internal/protocol as p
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
    /// What turns owed, by receipt.
    owed: Dict(String, p.Obligation),
    /// Empty, unless the store stands for a deployment on PostgreSQL.
    origin: String,
  )
}

pub fn empty() -> State {
  State(dict.new(), dict.new(), dict.new(), "")
}

pub fn alike(state: State, origin: String) -> State {
  State(..state, origin:)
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
    p.Queue(work) -> {
      let remaining = case work.slot {
        None -> pending
        Some(slot) -> clear(pending, slot)
      }
      dict.insert(remaining, work.id, work)
    }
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
      take: fn(work) {
        case dict.get(state.pending, work.id) == Ok(work) {
          True -> Ok(Nil)
          False -> Error(error.Obsolete)
        }
      },
      // A save returns a new value, so one that is refused left nothing.
      mark: fn() { Ok(Nil) },
      undo: fn() { Ok(Nil) },
      now:,
      origin: state.origin,
    )
  use attempt <- result.try(run(session))
  case attempt {
    p.Replay(receipt) -> Ok(#(state, data, receipt))
    p.Commit(receipt, actions, data) -> {
      let remaining = case request.source {
        None -> state.pending
        Some(work) -> dict.delete(state.pending, work.id)
      }
      let owed = case p.reply(receipt) {
        Ok(p.Later) -> {
          let owing = p.Obligation(receipt.id, receipt.owner, None)
          dict.insert(state.owed, receipt.id, owing)
        }
        _ -> state.owed
      }
      use owed <- result.map(list.try_fold(actions, owed, settle(receipt)))
      let state =
        State(
          ..state,
          entries: dict.insert(state.entries, receipt.id, receipt),
          pending: list.fold(actions, remaining, change),
          owed:,
        )
      #(state, data, receipt)
    }
  }
}

fn settle(receipt: p.Saved) {
  fn(owed: Dict(String, p.Obligation), action) {
    case action {
      p.Queue(_) | p.Cancel(_) -> Ok(owed)
      p.Settle(reply) -> {
        let open =
          dict.filter(owed, fn(_, one) {
            one.owner == receipt.owner && one.settled == None
          })
        use <- bool.guard(
          open == dict.new(),
          Error(error.Invalid("settlement")),
        )
        dict.map_values(open, fn(_, one) {
          p.Obligation(..one, settled: Some(reply))
        })
        |> dict.merge(owed, _)
        |> Ok
      }
    }
  }
}

pub fn obligation(state: State, id: String) -> Option(p.Obligation) {
  option.from_result(dict.get(state.owed, id))
}

pub fn due(
  state: State,
  now: Int,
  limit: Int,
  after: Int,
  id: String,
) -> List(p.Work) {
  pending(state)
  |> list.filter(fn(w) {
    w.due <= now
    && {
      w.due > after
      || { w.due == after && string.compare(w.id, id) == order.Gt }
    }
  })
  |> list.take(limit)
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
