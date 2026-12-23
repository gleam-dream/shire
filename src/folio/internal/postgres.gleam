import folio/error.{type Fault}
import folio/internal/meter
import folio/internal/protocol as p
import folio/internal/queries/sql as queries
import folio/internal/sql.{type Tx}
import folio/internal/subscription.{
  type Fixed, type Subscription, Fixed, Subscription,
}
import gleam/bool
import gleam/dynamic/decode as d
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import pog

/// A slot as the parameter of a generated query, which cannot be null: an
/// array of at most one. The query reads its first element, and that is null
/// if there is none, so no text stands for "no slot".
fn slot(held: Option(String)) -> List(String) {
  option.values([held])
}

/// Only work addressed to a workflow this definition declares. A database
/// migrated by a newer definition can hold work an older handle must leave
/// for a handle that knows its destination. With `following` also what waits for
/// another item.
pub fn due(
  tx: Tx,
  machines: List(String),
  now: Int,
  limit: Int,
  following: Bool,
) -> Result(List(p.Work), Fault) {
  use rows <- result.map(
    sql.rows(tx, queries.due(_, now, limit, machines, following)),
  )
  use row <- list.map(rows)
  p.Work(
    row.id,
    row.due,
    p.Envelope(row.machine, row.command),
    row.slot,
    line(row.line, row.place),
    row.depth,
  )
}

fn line(id: Option(String), place: Int) -> Option(p.Line) {
  use id <- option.map(id)
  p.Line(id, place)
}

/// Whether something that this item follows is in the queue.
pub fn waits(tx: Tx, work: p.Work) -> Result(Bool, Fault) {
  case work.line {
    None -> Ok(False)
    Some(p.Line(id:, place:)) -> {
      use rows <- result.map(sql.rows(tx, queries.before(_, id, place)))
      rows != []
    }
  }
}

fn take(tx: Tx, now: Int, w: p.Work) -> Result(Nil, Fault) {
  use <- bool.guard(w.due > now, Error(error.TooEarly))
  let p.Work(id:, due:, message:, slot: held, depth:, ..) = w
  let p.Envelope(target, body) = message
  use count <- result.try(
    sql.count(tx, queries.take(_, id, due, target, body, slot(held), now, depth)),
  )
  case count {
    1 -> Ok(Nil)
    _ -> Error(error.Obsolete)
  }
}

fn pending(tx: Tx, action: p.Action) -> Result(Nil, Fault) {
  case action {
    // Done by `settle`, which has the turn's receipt.
    p.Settle(_) -> Ok(0)
    // Done by `copy`, all in one statement.
    p.Copy(_) -> Ok(0)
    p.Announce(p.Work(id:, due:, message:, depth:, ..)) -> {
      let p.Envelope(target, body) = message
      use count <- result.try(
        sql.count(tx, queries.announce(_, id, due, target, body, depth)),
      )
      case count {
        1 -> Ok(1)
        // The key names an event that waits, and that one says something else.
        _ -> Error(error.ReusedId)
      }
    }
    p.Cancel(slot) -> sql.count(tx, queries.cancel(_, slot))
    p.Queue(p.Work(id, due, p.Envelope(target, body), held, line, depth)) -> {
      let #(line, place) = case line {
        None -> #([], 0)
        Some(p.Line(id:, place:)) -> #([id], place)
      }
      sql.count(tx, queries.queue(
        _,
        id,
        due,
        target,
        body,
        slot(held),
        line,
        place,
        depth,
      ))
    }
  }
  |> result.replace(Nil)
}

/// Queue those copies that never were, each with the ID of its event, and give
/// how many.
pub fn copy(
  tx: Tx,
  copies: List(#(p.Work, String)),
  due: Int,
) -> Result(Int, Fault) {
  use <- bool.guard(copies == [], Ok(0))
  let of = fn(part) { list.map(copies, fn(copy) { part(copy.0) }) }
  sql.count(tx, queries.copy(
    _,
    of(fn(w: p.Work) { w.id }),
    list.map(copies, fn(copy) { copy.1 }),
    of(fn(w: p.Work) { w.message.target }),
    of(fn(w: p.Work) { w.message.body }),
    list.map(copies, fn(copy) { { copy.0 }.depth }),
    due,
  ))
}

/// The subscriptions to these events, ended ones too.
pub fn subscriptions(
  tx: Tx,
  events: List(String),
) -> Result(List(Subscription), Fault) {
  use rows <- result.map(sql.rows(tx, queries.subscriptions(_, events)))
  use row <- list.map(rows)
  Subscription(
    event: row.event,
    subscriber: row.name,
    listeners: row.addresses,
    since: row.since,
    ended: row.ended,
  )
}

pub fn subscribe(tx: Tx, new: Subscription) -> Result(Nil, Fault) {
  let Subscription(event:, subscriber:, listeners:, since:, ..) = new
  sql.count(tx, queries.subscribe(_, event, subscriber, listeners, since))
  |> result.replace(Nil)
}

/// Write a subscription that was changed.
pub fn resubscribe(tx: Tx, changed: Subscription) -> Result(Nil, Fault) {
  let Subscription(event:, subscriber:, listeners:, since:, ended:) = changed
  let ended = option.values([ended])
  sql.count(tx, queries.resubscribe(
    _,
    event,
    subscriber,
    listeners,
    since,
    ended,
  ))
  |> result.replace(Nil)
}

/// Where an outlet's messages go since its first use.
pub fn outlet(tx: Tx, name: String) -> Result(Option(Fixed), Fault) {
  use rows <- result.map(sql.rows(tx, queries.outlet(_, name)))
  use row <- option.map(option.from_result(list.first(rows)))
  Fixed(address: row.address, asks: row.asks)
}

pub fn fix_outlet(
  tx: Tx,
  name: String,
  to: Fixed,
  since: Int,
) -> Result(Nil, Fault) {
  sql.count(tx, queries.fix_outlet(_, name, to.address, to.asks, since))
  |> result.replace(Nil)
}

/// When the subscription ended, which stays so until this transaction is over.
pub fn ending(tx: Tx, one: Subscription) -> Result(Option(Int), Fault) {
  use rows <- result.map(
    sql.rows(tx, queries.ending(_, one.event, one.subscriber)),
  )
  case rows {
    [row] -> row.ended
    _ -> None
  }
}

/// Delete a page of the copies in this queue after an ID: how many, and the last.
pub fn discard(
  tx: Tx,
  queue: String,
  after: String,
) -> Result(#(Int, Option(String)), Fault) {
  use rows <- result.map(sql.rows(tx, queries.discard(_, queue, after)))
  case rows {
    [row] -> #(row.discarded, row.last)
    _ -> #(0, None)
  }
}

fn saved() -> d.Decoder(p.Saved) {
  use id <- d.field(4, d.string)
  use owner <- d.field(5, d.string)
  use target <- d.field(6, d.string)
  use command <- d.field(7, d.string)
  use time <- d.field(8, d.int)
  use result <- d.field(9, d.string)
  use detail <- d.field(10, d.string)
  use trace <- d.field(11, d.string)
  use sent <- d.field(12, d.optional(d.string))
  d.success(p.Saved(
    id:,
    owner:,
    message: p.Envelope(target, command),
    time:,
    result:,
    detail:,
    trace:,
    sent:,
  ))
}

/// A transaction that starts with the deployment's identity and a receipt,
/// looked up by ID in the statement that holds the fence and reads the clock.
/// It looks for the digest of an erased receipt in the same snapshot, so one of
/// the two is found whenever the ID was decided before.
///
/// The journal's key begins with a number that PostgreSQL makes from the ID, so
/// a lookup has to name both.
fn with_receipt(
  call: sql.Call,
  id: String,
  run: fn(Tx, Int, #(String, Option(p.Saved))) -> Result(a, Fault),
) -> Result(a, Fault) {
  sql.beside(
    call,
    ",(SELECT id FROM folio_deployment),EXISTS(SELECT FROM folio_erased WHERE digest=$2),j.id,j.owner,j.machine,j.command,j.moment,j.result,j.detail,j.trace::text,j.sent",
    " LEFT JOIN folio_journal j ON j.shard=get_byte(sha256(decode(replace($1, '\\'::text, '\\\\'::text), 'escape'::text)), 0) AND j.id=$1",
    [pog.text(id), pog.text(p.digest(id))],
    {
      use origin <- d.field(2, d.string)
      use erased <- d.field(3, d.bool)
      use found <- d.field(4, d.optional(d.string))
      case erased, found {
        True, _ -> d.success(Error(error.Erased))
        False, None -> d.success(Ok(#(origin, None)))
        False, Some(_) -> d.map(saved(), fn(e) { Ok(#(origin, Some(e))) })
      }
    },
    fn(tx, now, found) { result.try(found, run(tx, now, _)) },
  )
}

pub fn receipt(call: sql.Call, id: String) -> Result(Option(p.Saved), Fault) {
  result.map(dated_receipt(call, id), fn(dated) { dated.1 })
}

/// The same with the time of the transaction that looked.
pub fn dated_receipt(
  call: sql.Call,
  id: String,
) -> Result(#(Int, Option(p.Saved)), Fault) {
  use _, now, #(_, found) <- with_receipt(call, id)
  Ok(#(now, found))
}

/// PostgreSQL numbers the commands of a transaction that write, from zero, and
/// gives a row the number of its own. The claim is the first. So a later row of
/// ours tells how many wrote before it, whatever they returned and to whom.
/// Asking the claim's row for its number instead would be a tracked read, and
/// turns that share nothing would conflict.
fn unwritten(commands: Int, allowed: Int) -> Result(Nil, Fault) {
  case commands <= allowed {
    True -> Ok(Nil)
    False -> Error(p.load_wrote)
  }
}

const ended = error.Port("the port ended the turn's transaction")

/// Every row that this transaction has written, for a store that is checked.
fn written(tx: Tx) -> Result(Int, Fault) {
  use found <- result.try(sql.rows(tx, queries.written))
  case found {
    [queries.WrittenRow(in_turn: True, counted: True, rows:)] -> Ok(rows)
    [queries.WrittenRow(in_turn: True, ..)] ->
      Error(error.Port("a checked store needs PostgreSQL's track_counts"))
    _ -> Error(ended)
  }
}

/// `commands` are those that may have written before the receipt, if it is known.
fn record(tx: Tx, e: p.Saved, commands: Option(Int)) -> Result(Nil, Fault) {
  // The guard: `folio.turn` was set for the turn's own transaction only, so
  // it is gone once a port has committed or rolled that transaction back.
  // Every later write of Folio's follows this one. The turn's search_path went
  // with the setting, so the name itself may resolve to nothing.
  use written <- result.try(
    sql.rows(tx, queries.record(
      _,
      e.id,
      e.owner,
      e.message.target,
      e.message.body,
      e.time,
      e.result,
      e.detail,
      e.trace,
      slot(e.sent),
    ))
    |> result.map_error(fn(fault) {
      case fault {
        error.Storage("42P01") -> ended
        other -> other
      }
    }),
  )
  case written {
    [row] ->
      case commands {
        Some(allowed) -> unwritten(row.commands, allowed)
        None -> Ok(Nil)
      }
    _ -> {
      use inside <- result.try(sql.rows(tx, queries.in_turn))
      case inside {
        [queries.InTurnRow(True)] -> sql.contend(sql.Overtaken)
        _ -> Error(ended)
      }
    }
  }
}

pub fn transact(
  call: sql.Call,
  dispatch: p.Dispatch,
  data: fn(pog.Connection) -> mode,
  run: p.Run(mode),
) -> Result(p.Saved, Fault) {
  let asker = p.asker_of(dispatch.cause)
  use <- sql.instance(call, dispatch.owner)
  use tx, now, #(origin, recorded) <- with_receipt(call, dispatch.id)
  let claim = fn() {
    case recorded {
      Some(_) -> Ok(recorded)
      None -> {
        use _ <- result.map(
          sql.first(tx, queries.claim(_, dispatch.owner, dispatch.id)),
        )
        None
      }
    }
  }
  // What may have written in a turn that saves nothing: the claim, the item, and
  // the reads that lock.
  let allowed = fn(locked) {
    list.length(option.values([p.source(dispatch.cause)])) + 1 + locked
  }
  let still = fn(locked) {
    // Once a port has ended the transaction, this one finds no table, or is a
    // claim of its own that has no receipt.
    case sql.rows(tx, queries.touch(_, dispatch.owner, dispatch.id)) {
      Ok([row]) -> unwritten(row.commands, allowed(locked))
      Ok(_)
      | Error(error.Storage("42P01"))
      | Error(error.Constraint("folio_turn_recorded")) -> Error(ended)
      Error(fault) -> Error(fault)
    }
  }
  use attempt <- result.try(
    run(p.Session(
      data: data(sql.connection(tx)),
      receipt: claim,
      take: take(tx, now, _),
      unwritten: still,
      mark: fn(locked) {
        use <- sql.mark(tx)
        option.map(locked, still) |> option.unwrap(Ok(Nil))
      },
      undo: fn() { sql.undo(tx) },
      written: fn() { written(tx) },
      trial: fn(run) {
        // Without a transaction there is no savepoint.
        use fault <- result.map_error(sql.trial(tx, run))
        case fault {
          error.Storage("25P01") -> ended
          other -> other
        }
      },
      subscribers: fn(event) {
        use all <- result.map(subscriptions(tx, [event]))
        list.map(subscription.heard_by(all), fn(one) { one.subscriber })
      },
      now:,
      origin:,
    )),
  )
  case attempt {
    p.Replay(e) -> {
      meter.repeated(call.spent)
      ask_again(tx, e, asker)
    }
    p.Commit(receipt, actions, _, locked) -> {
      use _ <- result.try(record(tx, receipt, option.map(locked, allowed)))
      use _ <- result.try(owe(tx, receipt, asker))
      use replies <- result.try(settle(
        tx,
        receipt,
        p.depth(dispatch.cause),
        actions,
      ))
      use _ <- result.try(
        list.append(actions, list.map(replies, p.Queue))
        |> list.try_each(pending(tx, _)),
      )
      let copies = {
        use action <- list.filter_map(actions)
        case action {
          p.Copy(work) -> Ok(#(work, receipt.id))
          _ -> Error(Nil)
        }
      }
      copy(tx, copies, receipt.time) |> result.replace(receipt)
    }
  }
}

fn owe(tx: Tx, receipt: p.Saved, asker: Option(p.Asker)) -> Result(Nil, Fault) {
  let part = fn(of) { slot(option.map(asker, of)) }
  case p.reply(receipt) {
    Ok(p.Later) ->
      sql.count(tx, queries.owe(
        _,
        receipt.id,
        receipt.owner,
        part(fn(asker) { asker.queue }),
        part(fn(asker) { asker.sent }),
      ))
      |> result.replace(Nil)
    _ -> Ok(Nil)
  }
}

/// What a request over a link hears when it comes again: the settlement, if the
/// answer was owed and there is one. If not, whoever asks now hears of a later
/// one, unless somebody does already.
fn ask_again(
  tx: Tx,
  receipt: p.Saved,
  asker: Option(p.Asker),
) -> Result(p.Saved, Fault) {
  case asker, p.reply(receipt) {
    Some(p.Asker(queue:, sent:)), Ok(p.Later) -> {
      use rows <- result.try(
        sql.rows(tx, queries.ask_again(_, receipt.id, queue, sent)),
      )
      case rows {
        [] -> Error(error.Corrupt("obligation"))
        [row, ..] ->
          settlement(row.result, row.detail) |> result.map(p.heard(receipt, _))
      }
    }
    _, _ -> Ok(receipt)
  }
}

fn settlement(
  result: Option(String),
  detail: Option(String),
) -> Result(Option(p.Reply), Fault) {
  case result, detail {
    Some(result), Some(detail) -> result.map(p.read_reply(result, detail), Some)
    _, _ -> Ok(None)
  }
}

/// Settle what the instance owes, and give the replies to queue. A turn that
/// settles nothing commits nothing: its decision took a settled state for an
/// open one.
fn settle(
  tx: Tx,
  receipt: p.Saved,
  depth: Int,
  actions: List(p.Action),
) -> Result(List(p.Work), Fault) {
  case actions {
    [p.Settle(reply), ..] -> {
      let #(result, detail) = p.written(reply)
      use rows <- result.try(
        sql.rows(tx, queries.settle(
          _,
          receipt.owner,
          receipt.id,
          result,
          detail,
        )),
      )
      case rows {
        [] -> Error(error.Invalid(p.unsettled(receipt)))
        _ ->
          list.map(rows, fn(row) {
            #(row.id, {
              use queue <- option.then(row.asker)
              option.map(row.sent, p.Asker(queue, _))
            })
          })
          |> p.late(receipt, list.length(actions) - 1, reply, depth, _)
          |> replied(tx, _)
      }
    }
    _ -> Ok([])
  }
}

/// Note with each obligation the item that holds its reply, for `erase`.
fn replied(
  tx: Tx,
  replies: List(#(String, p.Work)),
) -> Result(List(p.Work), Fault) {
  let #(owed, works) = list.unzip(replies)
  use <- bool.guard(works == [], Ok([]))
  let ids = list.map(works, fn(work) { work.id })
  sql.count(tx, queries.replied(_, owed, ids)) |> result.replace(works)
}

/// The message of an outlet's item, by the item's ID.
pub fn asked(tx: Tx, id: String) -> Result(Option(p.Envelope), Fault) {
  use rows <- result.try(sql.rows(tx, queries.asked(_, id, p.digest(id))))
  case rows {
    [] -> Ok(None)
    [queries.AskedRow(erased: True, ..), ..] -> Error(error.Erased)
    [row, ..] -> Ok(Some(p.Envelope(row.machine, row.command)))
  }
}

pub fn obligation(tx: Tx, id: String) -> Result(Option(p.Obligation), Fault) {
  use rows <- result.try(sql.rows(tx, queries.obligation(_, id)))
  case rows {
    [] -> Ok(None)
    [row, ..] -> {
      use settled <- result.map(settlement(row.result, row.detail))
      Some(p.Obligation(id, row.owner, settled))
    }
  }
}

/// Give a copy of a database an identity of its own, unless it has this name
/// already, and leave to the original what it has still to send. `own` are the
/// workflows here. Everything else is held back: this definition may be older
/// than the one that queued it, and not know an outlet.
pub fn detach(tx: Tx, name: String, own: List(String)) -> Result(Nil, Fault) {
  use renamed <- result.try(sql.count(tx, queries.detach(_, name)))
  use <- bool.guard(renamed == 0, Ok(Nil))
  use _ <- result.try(sql.count(tx, queries.withhold(_, own)))
  sql.count(tx, queries.forget_askers) |> result.replace(Nil)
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
    sent: row.sent,
  )
}

/// What there is of an outlet's item before its receiver is called.
pub type Outgoing {
  /// There is a receipt with its ID, whatever the message.
  Delivered
  Waiting
  /// It is gone, or held back.
  Gone
}

/// Look at an outlet's item before its receiver is called, with the time. This
/// read commits before any I/O. It is not an exclusive lease.
pub fn outgoing(
  call: sql.Call,
  work: p.Work,
) -> Result(#(Int, Outgoing), Fault) {
  let p.Work(id:, due:, message:, slot: held, depth:, ..) = work
  let p.Envelope(target, body) = message
  use tx, now, #(_, found) <- with_receipt(call, id)
  case found {
    Some(_) -> Ok(#(now, Delivered))
    None -> {
      use rows <- result.map(
        sql.rows(tx, queries.eligible(
          _,
          id,
          due,
          target,
          body,
          slot(held),
          now,
          depth,
        )),
      )
      case rows {
        [] -> #(now, Gone)
        _ -> #(now, Waiting)
      }
    }
  }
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
  let line = line(row.line, row.place)
  #(row.tick, p.Work(row.id, row.due, message, row.slot, line, row.depth))
}
