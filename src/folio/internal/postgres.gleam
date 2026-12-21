import folio/error.{type Fault}
import folio/internal/ledger
import folio/internal/protocol as p
import folio/internal/records
import folio/internal/sql.{type Tx, exec, query, quoted}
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

pub fn lookup(tx: Tx, schema: p.Schema, q: p.Query) -> Result(p.Rows, Fault) {
  let table = case q {
    p.Point(row, _) -> row.table
    p.Range(table, _) | p.Count(table, _) -> table
  }
  use layout <- result.try(records.layout(schema, table))
  case layout {
    Some(l) -> records.lookup(tx, l, q)
    None -> default_lookup(tx, q)
  }
}

fn default_lookup(tx: Tx, q: p.Query) -> Result(p.Rows, Fault) {
  case q {
    p.Point(row, protect) -> {
      let lock = case protect {
        True -> " FOR SHARE"
        False -> ""
      }
      query(
        tx,
        "SELECT item,value FROM "
          <> quoted(row.table)
          <> " WHERE bucket=$1 AND item=$2"
          <> lock,
        [pog.text(row.group), pog.text(row.item)],
        sql.pair(),
      )
    }
    p.Count(table, group) ->
      query(
        tx,
        "SELECT ''::text,count(*)::text FROM "
          <> quoted(table)
          <> " WHERE bucket=$1",
        [pog.text(group)],
        sql.pair(),
      )
    p.Range(table, group) ->
      query(
        tx,
        "SELECT item,value FROM "
          <> quoted(table)
          <> " WHERE bucket=$1 ORDER BY item",
        [pog.text(group)],
        sql.pair(),
      )
  }
}

fn write(tx: Tx, schema: p.Schema, edit: p.Edit) -> Result(Nil, Fault) {
  use layout <- result.try(records.layout(schema, edit.row.table))
  case layout {
    Some(l) -> records.write(tx, l, edit)
    None -> default_write(tx, edit)
  }
}

fn default_write(tx: Tx, edit: p.Edit) -> Result(Nil, Fault) {
  let row = edit.row
  let table = quoted(row.table)
  let key = [pog.text(row.group), pog.text(row.item)]
  case edit.value {
    None ->
      exec(tx, "DELETE FROM " <> table <> " WHERE bucket=$1 AND item=$2", key)
    Some(v) ->
      exec(
        tx,
        "INSERT INTO "
          <> table
          <> "(bucket,item,value) VALUES($1,$2,$3) ON CONFLICT(bucket,item) DO UPDATE SET value=excluded.value",
        list.append(key, [pog.text(v)]),
      )
  }
  |> result.replace(Nil)
}

fn work() -> d.Decoder(p.Work) {
  use id <- d.field(0, d.string)
  use due <- d.field(1, d.int)
  use target <- d.field(2, d.string)
  use body <- d.field(3, d.string)
  use slot <- d.field(4, d.optional(d.string))
  d.success(p.Work(id, due, p.Envelope(target, body), slot))
}

fn params(w: p.Work) -> List(pog.Value) {
  [
    pog.text(w.id),
    pog.int(w.due),
    pog.text(w.message.target),
    pog.text(w.message.body),
    pog.nullable(pog.text, w.slot),
  ]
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
  query(
    tx,
    "SELECT id,due,machine,command,slot FROM folio_pending WHERE NOT paused AND available <= $1 AND due <= $1 AND (due,id) > ($3,$4) AND machine = ANY($5::text[]) ORDER BY due,id LIMIT $2",
    [
      pog.int(now),
      pog.int(limit),
      pog.int(after),
      pog.text(id),
      pog.array(pog.text, machines),
    ],
    work(),
  )
}

fn take(tx: Tx, now: Int, w: p.Work) -> Result(Nil, Fault) {
  use <- bool.guard(w.due > now, Error(error.TooEarly))
  use count <- result.try(exec(
    tx,
    "DELETE FROM folio_pending WHERE id=$1 AND due=$2 AND machine=$3 AND command=$4 AND slot IS NOT DISTINCT FROM $5 AND NOT paused AND available <= $6",
    list.append(params(w), [pog.int(now)]),
  ))
  case count {
    1 -> Ok(Nil)
    _ -> Error(error.Obsolete)
  }
}

fn pending(tx: Tx, action: p.Action) -> Result(Nil, Fault) {
  case action {
    p.Cancel(slot) ->
      exec(tx, "DELETE FROM folio_pending WHERE slot=$1", [pog.text(slot)])
    p.Queue(w) ->
      exec(
        tx,
        "INSERT INTO folio_pending(id,due,machine,command,slot) VALUES ($1,$2,$3,$4,$5) ON CONFLICT(slot) DO UPDATE SET id=excluded.id,due=excluded.due,machine=excluded.machine,command=excluded.command,available=0,paused=false,failures=0,reason=''",
        params(w),
      )
  }
  |> result.replace(Nil)
}

fn saved() -> d.Decoder(p.Saved) {
  use id <- d.field(2, d.string)
  use owner <- d.field(3, d.string)
  use target <- d.field(4, d.string)
  use command <- d.field(5, d.string)
  use now <- d.field(6, d.int)
  use result <- d.field(7, d.string)
  use detail <- d.field(8, d.string)
  use trace <- d.field(9, d.string)
  let record = fn(reply) {
    p.Saved(id, owner, p.Envelope(target, command), now, reply, trace)
  }
  case result {
    "ok" -> d.success(record(p.Yes(detail)))
    "owe" -> d.success(record(p.Later))
    "no" -> d.success(record(p.No(detail)))
    "reference" -> d.success(record(p.BrokenReference(detail)))
    "invariant" -> d.success(record(p.Breached(detail)))
    _ -> d.failure(record(p.Later), "result tag")
  }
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
  let #(tag, detail) = case e.reply {
    p.Yes(body) -> #("ok", body)
    p.No(body) -> #("no", body)
    p.Later -> #("owe", "")
    p.BrokenReference(table) -> #("reference", table)
    p.Breached(name) -> #("invariant", name)
  }
  // The guard: `folio.turn` was set for the turn's own transaction only, so
  // it is gone once a port has committed or rolled that transaction back.
  // This is Folio's first write after the port, and every later one follows
  // it. The turn's search_path went with the setting, so the name itself
  // may resolve to nothing.
  let ended = error.Port("the port ended the turn's transaction")
  use count <- result.try(
    exec(
      tx,
      "INSERT INTO folio_journal(id,owner,machine,command,moment,result,detail,trace) SELECT $1,$2,$3,$4,$5,$6,$7,$8::text::json WHERE current_setting('folio.turn',true)='on' ON CONFLICT(id) DO NOTHING",
      [
        pog.text(e.id),
        pog.text(e.owner),
        pog.text(e.message.target),
        pog.text(e.message.body),
        pog.int(e.time),
        pog.text(tag),
        pog.text(detail),
        pog.text(e.trace),
      ],
    )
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
      use inside <- result.try(query(
        tx,
        "SELECT coalesce(current_setting('folio.turn',true),'')='on'",
        [],
        d.at([0], d.bool),
      ))
      case inside {
        [True] -> sql.contend()
        _ -> Error(ended)
      }
    }
  }
}

fn edits(
  tx: Tx,
  schema: p.Schema,
  e: p.Entry,
  check: Option(p.Check),
) -> Result(p.Entry, Fault) {
  let refs = list.filter(schema.relations, fn(r) { r.parent != None })
  case e.batch.writes, refs, check {
    [], _, _ -> Ok(e)
    // A turn that writes no guarded row into a context without references
    // pays for its writes only.
    changes, [], None ->
      list.try_each(changes, write(tx, schema, _)) |> result.replace(e)
    changes, _, _ -> {
      use _ <- result.try(exec(tx, "SAVEPOINT domain_writes", []))
      use _ <- result.try(list.try_each(changes, write(tx, schema, _)))
      let discard = fn(entry) {
        use _ <- result.map(exec(tx, "ROLLBACK TO SAVEPOINT domain_writes", []))
        entry
      }
      // Only the generated constraint names have domain meaning. The
      // inbox take precedes this savepoint and survives a typed refusal.
      case
        list.try_each(refs, fn(r) {
          exec(
            tx,
            "SET CONSTRAINTS " <> quoted("folio_fk_" <> r.name) <> " IMMEDIATE",
            [],
          )
          |> result.replace(Nil)
        })
      {
        Error(error.Constraint("folio_fk_" <> name)) -> {
          use _ <- result.try(
            list.find(refs, fn(r) { r.name == name })
            |> result.replace_error(error.Internal("unexpected constraint")),
          )
          discard(p.blocked(e, name))
        }
        Error(other) -> Error(other)
        Ok(_) ->
          case check {
            None -> Ok(e)
            // Invariants read the post-write image inside this serializable
            // transaction, so a concurrent turn that would break one together
            // with this turn conflicts with it instead of committing.
            Some(check) -> {
              use verdict <- result.try(check(lookup(tx, schema, _)))
              let concluded = p.conclude(e, verdict)
              case verdict.breach {
                None -> Ok(concluded)
                Some(_) -> discard(concluded)
              }
            }
          }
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
        // Updating the instance row fences a waiter whose snapshot
        // predates the previous holder's commit, including on another VM.
        // The claim names the receipt this turn will write, by a key checked
        // at commit: a port that commits early, before the receipt exists,
        // fails that commit.
        use _ <- result.map(
          exec(
            tx,
            "INSERT INTO folio_instances(owner,revision,turn) VALUES ($1,1,$2) ON CONFLICT(owner) DO UPDATE SET revision=folio_instances.revision+1,turn=excluded.turn",
            [pog.text(dispatch.owner), pog.text(dispatch.id)],
          ),
        )
        None
      }
    }
  }
  use attempt <- result.try(
    run(p.Session(
      data(sql.connection(tx)),
      claim,
      take(tx, now, _),
      lookup(tx, schema, _),
      now,
    )),
  )
  case attempt {
    p.Replay(e) -> Ok(e)
    p.Commit(e, check, _) -> {
      use e <- result.try(edits(tx, schema, e, check))
      let stored = ledger.save(e)
      use _ <- result.try(record(tx, stored))
      use _ <- result.map(list.try_each(e.batch.actions, pending(tx, _)))
      stored
    }
  }
}

/// Confirm the delivery is still pending before calling an external sink.
/// This read commits before any I/O. It is not an exclusive lease.
pub fn eligible(tx: Tx, work: p.Work, now: Int) -> Result(Bool, Fault) {
  use rows <- result.map(query(
    tx,
    "SELECT id FROM folio_pending WHERE id=$1 AND due=$2 AND machine=$3 AND command=$4 AND slot IS NOT DISTINCT FROM $5 AND NOT paused AND available <= $6",
    list.append(params(work), [pog.int(now)]),
    d.at([0], d.string),
  ))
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
  let decoder = {
    use time <- d.field(5, d.int)
    d.map(work(), fn(w) { #(time, w) })
  }
  query(
    tx,
    "SELECT id,due,machine,command,slot,tick
    FROM folio_pending CROSS JOIN
      (SELECT floor(extract(epoch FROM statement_timestamp())*1000)::bigint AS tick) clock
    WHERE NOT paused AND available<=tick AND due<=tick AND (due,id)>($1,$2)
      AND machine = ANY($4::text[])
    ORDER BY due,id LIMIT $3",
    [
      pog.int(after),
      pog.text(id),
      pog.int(limit),
      pog.array(pog.text, machines),
    ],
    decoder,
  )
}
