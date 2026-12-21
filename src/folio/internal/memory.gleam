import folio/error.{type Fault}
import folio/internal/ledger
import folio/internal/protocol as p
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/result
import gleam/string

type Rows =
  Dict(p.Location, String)

pub opaque type State {
  State(
    rows: Rows,
    entries: Dict(String, p.Saved),
    pending: Dict(String, p.Work),
  )
}

pub fn empty() -> State {
  State(dict.new(), dict.new(), dict.new())
}

pub fn lookup(state: State, q: p.Query) -> Result(p.Rows, Fault) {
  case q {
    p.Point(row, _) ->
      case dict.get(state.rows, row) {
        Ok(v) -> Ok([#(row.item, v)])
        _ -> Ok([])
      }
    p.Count(table, group) -> {
      let n =
        dict.fold(state.rows, 0, fn(n, row, _) {
          case row.table == table && row.group == group {
            True -> n + 1
            False -> n
          }
        })
      Ok([#("", int.to_string(n))])
    }
    p.Range(table, group) ->
      Ok(
        state.rows
        |> dict.to_list
        |> list.filter_map(fn(pair) {
          let #(row, value) = pair
          case row.table == table && row.group == group {
            True -> Ok(#(row.item, value))
            False -> Error(Nil)
          }
        })
        |> list.sort(fn(a, b) { string.compare(a.0, b.0) }),
      )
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

fn apply(rows: Rows, edit: p.Edit) -> Rows {
  case edit.value {
    None -> dict.delete(rows, edit.row)
    Some(value) -> dict.insert(rows, edit.row, value)
  }
}

// Validate the final image, including references to parents created in this turn.
fn validate(rows: Rows, relations: List(p.Relation)) -> Result(Nil, String) {
  list.try_each(relations, fn(r) {
    case r.parent {
      None -> Ok(Nil)
      Some(#(parent, _)) -> {
        let broken =
          list.any(dict.to_list(rows), fn(pair) {
            let foreign = case r.layout {
              None -> pair.1
              Some(_) -> pair.0.group
            }
            pair.0.table == r.name
            && !dict.has_key(rows, p.Location(parent, "", foreign))
          })
        case broken {
          True -> Error(r.name)
          False -> Ok(Nil)
        }
      }
    }
  })
}

pub fn transact(
  state: State,
  data: mode,
  schema: p.Schema,
  request: p.Dispatch,
  now: Int,
  run: p.Run(mode),
) -> Result(#(State, mode, p.Saved), Fault) {
  let session =
    p.Session(
      data,
      fn() { Ok(option.from_result(dict.get(state.entries, request.id))) },
      fn(work) {
        case dict.get(state.pending, work.id) == Ok(work) {
          True -> Ok(Nil)
          False -> Error(error.Obsolete)
        }
      },
      lookup(state, _),
      now,
    )
  use attempt <- result.try(run(session))
  case attempt {
    p.Replay(entry) -> Ok(#(state, data, entry))
    p.Commit(entry, check, data) -> {
      let changed = list.fold(entry.batch.writes, state.rows, apply)
      use #(rows, entry) <- result.map(
        case validate(changed, schema.relations), check {
          Error(name), _ -> Ok(#(state.rows, p.blocked(entry, name)))
          Ok(_), None -> Ok(#(changed, entry))
          // Invariants read the image with this turn's edits applied.
          Ok(_), Some(check) -> {
            use verdict <- result.map(
              check(lookup(State(..state, rows: changed), _)),
            )
            let rows = case verdict.breach {
              None -> changed
              Some(_) -> state.rows
            }
            #(rows, p.conclude(entry, verdict))
          }
        },
      )
      let remaining = case request.source {
        None -> state.pending
        Some(work) -> dict.delete(state.pending, work.id)
      }
      let pending = list.fold(entry.batch.actions, remaining, change)
      let entry = ledger.save(entry)
      #(
        State(rows, dict.insert(state.entries, entry.id, entry), pending),
        data,
        entry,
      )
    }
  }
}

pub fn due(
  state: State,
  now: Int,
  limit: Int,
  after: Int,
  id: String,
) -> List(p.Work) {
  state.pending
  |> dict.values
  |> list.filter(fn(w) {
    w.due <= now
    && {
      w.due > after
      || { w.due == after && string.compare(w.id, id) == order.Gt }
    }
  })
  |> list.sort(fn(a, b) {
    case int.compare(a.due, b.due) {
      order.Eq -> string.compare(a.id, b.id)
      other -> other
    }
  })
  |> list.take(limit)
}

pub fn entry(state: State, id: String) -> option.Option(p.Saved) {
  option.from_result(dict.get(state.entries, id))
}
