import folio/error.{type Fault}
import folio/internal/protocol as p
import folio/internal/queries/sql as queries
import folio/internal/sql.{type Tx}
import gleam/bool
import gleam/dynamic/decode as d
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import pog

@external(erlang, "folio_admission", "with_key")
fn queued(
  key: #(pog.Connection, String, String),
  work: fn() -> Result(a, Fault),
) -> Result(a, Fault)

/// A slot as the parameter of a generated query, which cannot be null: an
/// array of at most one. The query reads its first element, and that is null
/// if there is none, so no text stands for "no slot".
fn slot(held: Option(String)) -> List(String) {
  option.values([held])
}

/// Only work addressed to a workflow this definition declares. A database
/// migrated by a newer definition can hold work an older handle must leave
/// for a handle that knows its destination.
pub fn due(
  tx: Tx,
  machines: List(String),
  now: Int,
  limit: Int,
  after: Int,
  id: String,
) -> Result(List(p.Work), Fault) {
  use rows <- result.map(
    sql.rows(tx, queries.due(_, now, limit, after, id, machines)),
  )
  use row <- list.map(rows)
  p.Work(row.id, row.due, p.Envelope(row.machine, row.command), row.slot)
}

fn take(tx: Tx, now: Int, w: p.Work) -> Result(Nil, Fault) {
  use <- bool.guard(w.due > now, Error(error.TooEarly))
  let p.Work(id, due, p.Envelope(target, body), held) = w
  use count <- result.try(
    sql.count(tx, queries.take(_, id, due, target, body, slot(held), now)),
  )
  case count {
    1 -> Ok(Nil)
    _ -> Error(error.Obsolete)
  }
}

fn pending(tx: Tx, action: p.Action) -> Result(Nil, Fault) {
  case action {
    p.Cancel(slot) -> sql.count(tx, queries.cancel(_, slot))
    p.Queue(p.Work(id, due, p.Envelope(target, body), held)) ->
      sql.count(tx, queries.queue(_, id, due, target, body, slot(held)))
  }
  |> result.replace(Nil)
}

fn saved() -> d.Decoder(p.Saved) {
  use id <- d.field(2, d.string)
  use owner <- d.field(3, d.string)
  use target <- d.field(4, d.string)
  use command <- d.field(5, d.string)
  use time <- d.field(6, d.int)
  use result <- d.field(7, d.string)
  use detail <- d.field(8, d.string)
  use trace <- d.field(9, d.string)
  d.success(p.Saved(
    id:,
    owner:,
    message: p.Envelope(target, command),
    time:,
    result:,
    detail:,
    trace:,
  ))
}

/// A transaction that starts with a receipt, looked up by ID in the statement
/// that holds the fence and reads the clock.
fn with_receipt(
  pool: pog.Connection,
  schema: p.Schema,
  id: String,
  run: fn(Tx, Int, Option(p.Saved)) -> Result(a, Fault),
) -> Result(a, Fault) {
  sql.beside(
    pool,
    schema,
    ",j.id,j.owner,j.machine,j.command,j.moment,j.result,j.detail,j.trace::text",
    " LEFT JOIN folio_journal j ON j.id=$1",
    [pog.text(id)],
    {
      use found <- d.field(2, d.optional(d.string))
      case found {
        None -> d.success(None)
        Some(_) -> d.map(saved(), Some)
      }
    },
    run,
  )
}

pub fn receipt(
  pool: pog.Connection,
  schema: p.Schema,
  id: String,
) -> Result(Option(p.Saved), Fault) {
  use _, _, found <- with_receipt(pool, schema, id)
  Ok(found)
}

fn record(tx: Tx, e: p.Saved) -> Result(Nil, Fault) {
  // The guard: `folio.turn` was set for the turn's own transaction only, so
  // it is gone once a port has committed or rolled that transaction back.
  // This is Folio's first write after the port, and every later one follows
  // it. The turn's search_path went with the setting, so the name itself
  // may resolve to nothing.
  let ended = error.Port("the port ended the turn's transaction")
  use count <- result.try(
    sql.count(tx, queries.record(
      _,
      e.id,
      e.owner,
      e.message.target,
      e.message.body,
      e.time,
      e.result,
      e.detail,
      e.trace,
    ))
    |> result.map_error(fn(fault) {
      case fault {
        error.Storage("42P01") -> ended
        other -> other
      }
    }),
  )
  case count {
    1 -> Ok(Nil)
    _ -> {
      use inside <- result.try(sql.rows(tx, queries.in_turn))
      case inside {
        [queries.InTurnRow(True)] -> sql.contend()
        _ -> Error(ended)
      }
    }
  }
}

pub fn transact(
  pool: pog.Connection,
  schema: p.Schema,
  dispatch: p.Dispatch,
  data: fn(pog.Connection) -> mode,
  run: p.Run(mode),
) -> Result(p.Saved, Fault) {
  use <- queued(#(pool, schema.name, dispatch.owner))
  use tx, now, recorded <- with_receipt(pool, schema, dispatch.id)
  let claim = fn() {
    case recorded {
      Some(_) -> Ok(recorded)
      None -> {
        use _ <- result.map(
          sql.count(tx, queries.claim(_, dispatch.owner, dispatch.id)),
        )
        None
      }
    }
  }
  use attempt <- result.try(
    run(p.Session(data(sql.connection(tx)), claim, take(tx, now, _), now)),
  )
  case attempt {
    p.Replay(e) -> Ok(e)
    p.Commit(receipt, actions, _) -> {
      use _ <- result.try(record(tx, receipt))
      use _ <- result.map(list.try_each(actions, pending(tx, _)))
      receipt
    }
  }
}

/// The latest receipts whose trace was not pruned, newest first.
pub fn latest(tx: Tx, limit: Int) -> Result(List(p.Saved), Fault) {
  use rows <- result.map(sql.rows(tx, queries.latest(_, limit)))
  use row <- list.map(rows)
  p.Saved(
    id: row.id,
    owner: row.owner,
    message: p.Envelope(row.machine, row.command),
    time: row.moment,
    result: row.result,
    detail: row.detail,
    trace: row.trace,
  )
}

/// Confirm the delivery is still pending before calling an external sink.
/// This read commits before any I/O. It is not an exclusive lease.
pub fn eligible(tx: Tx, work: p.Work, now: Int) -> Result(Bool, Fault) {
  let p.Work(id, due, p.Envelope(target, body), held) = work
  use rows <- result.map(
    sql.rows(tx, queries.eligible(_, id, due, target, body, slot(held), now)),
  )
  rows != []
}

/// Stamp each batch with the same database instant used to select due
/// work. Reading an empty queue costs a single statement.
pub fn poll(
  tx: Tx,
  machines: List(String),
  limit: Int,
  after: Int,
  id: String,
) -> Result(List(#(Int, p.Work)), Fault) {
  use rows <- result.map(
    sql.rows(tx, queries.poll(_, after, id, limit, machines)),
  )
  use row <- list.map(rows)
  let message = p.Envelope(row.machine, row.command)
  #(row.tick, p.Work(row.id, row.due, message, row.slot))
}
