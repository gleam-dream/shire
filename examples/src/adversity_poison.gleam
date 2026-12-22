//// Poisoned payloads and records stop only the work that depends on them.
////
//// A relay forwards credits through the outbox to a credit workflow that a
//// running poller delivers. Into that flow we inject: an undecodable queued
//// payload, a non-canonical queued payload, a domain record this release
//// cannot read behind one key, an effect whose payload cannot be encoded, a
//// corrupt receipt and a corrupt trace. Each must stop only its own command
//// while 200 other deliveries complete exactly once.
////
//// A total cannot hold text or a negative number: its column's type and
//// CHECK refuse them. What a typed row can still hold is a word that a later
//// release added to an enum, which this release's query cannot decode.

import adversity_poison/sql
import adversity_support as s
import check
import folio/codec
import folio/context
import folio/error
import folio/port.{type Port, type Postgres}
import folio/runtime
import folio/workflow
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import installed
import pog

@external(erlang, "folio_ffi", "child_id")
fn child_id(origin: String, parent: String, index: Int) -> String

const good = 200

// Encodes only the magnitude, so a negative amount fails verification.
fn lossy() -> codec.Codec(Int) {
  codec.custom(format: "lossy-int", encode: encode_lossy, decode: int.parse)
}

fn encode_lossy(n: Int) -> String {
  int.to_string(int.absolute_value(n))
}

type App {
  App(
    program: context.Definition(Postgres),
    relay: workflow.Address(#(String, Int), Nil, Nil),
    credit: workflow.Address(#(String, Int), Int, Nil),
  )
}

type Account {
  Account(status: sql.Status, total: Int)
}

/// An account is open, with nothing on it, until something is.
fn account() -> Port(Postgres, #(String, Int), Account, Nil, Int) {
  port.postgres(
    load: fn(db, c: #(String, Int)) {
      use row <- result.map(port.optional(db, sql.account(_, c.0)))
      case row {
        Some(row) -> #(Account(row.status, row.total), Nil)
        None -> #(Account(sql.Open, 0), Nil)
      }
    },
    save: fn(db, s) {
      port.wrote(
        db,
        sql.put_account(_, s.command.0, s.after.status, s.after.total),
        rows: 1,
      )
    },
  )
}

fn app() -> App {
  let ctx = context.rooted("adv_poison", codec.text) |> context.revision(1)
  let #(ctx, relay) =
    workflow.at(
      ctx,
      "relay",
      key: fn(c: #(String, Int)) { c.0 },
      command: codec.pair(codec.text, codec.integer),
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, credit) =
    workflow.at(
      ctx,
      "credit",
      key: fn(c: #(String, Int)) { c.0 },
      command: codec.pair(codec.text, lossy()),
      answer: codec.integer,
      refusal: codec.unit,
    )
  let forwarding =
    workflow.define(
      relay,
      port.none()
        |> port.recorded(state: codec.unit, facts: codec.unit),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(s, _) { [workflow.send(credit, s.command)] },
    )
  let crediting =
    workflow.define(
      credit,
      account(),
      decide: fn(account: Account, _, c: #(String, Int), _) {
        case account.status {
          sql.Open -> workflow.Accept(account.total + c.1, c.1)
          sql.Frozen -> workflow.Refuse(Nil)
        }
      },
      evolve: fn(account, amount) {
        Account(..account, total: account.total + amount)
      },
      react: fn(_, _) { [] },
    )
  let assert Ok(program) =
    ctx
    |> context.workflow(forwarding)
    |> context.workflow(crediting)
    |> context.build
  App(program, relay, credit)
}

fn quarantine(db) -> List(#(String, String)) {
  let assert Ok(items) = runtime.quarantined(db, 100)
  list.map(items, fn(q) { #(q.id, q.reason) })
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
}

/// How PostgreSQL refuses a statement: the SQLSTATE, or the constraint.
fn refused(admin: pog.Connection, statement: String) -> String {
  case pog.query(statement) |> pog.execute(admin) {
    Error(pog.PostgresqlError(code, ..)) -> code
    Error(pog.ConstraintViolated(constraint: name, ..)) -> name
    other -> panic as { "not refused: " <> string.inspect(other) }
  }
}

/// What an account holds, or `None` if there is no such row.
fn total(admin: pog.Connection, id: String) -> option.Option(Int) {
  case sql.account(admin, id) {
    Ok(pog.Returned(rows: [row], ..)) -> Some(row.total)
    Ok(_) -> None
    Error(e) -> panic as { "account " <> id <> ": " <> string.inspect(e) }
  }
}

pub fn main() -> Nil {
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  let app = app()
  let db = runtime.checked(installed.open(app.program, pool))
  // The table itself keeps a wrong total out.
  let assert "22P02" =
    refused(
      admin,
      "INSERT INTO adv_poison.accounts VALUES ('sick','open','bad')",
    )
  let assert "accounts_total_check" =
    refused(admin, "INSERT INTO adv_poison.accounts VALUES ('sick','open',-1)")
  // A record this release cannot read behind one key, and two queued
  // payloads no decoder accepts: one undecodable, one decodable but not
  // canonical ("+5").
  s.sql(admin, "ALTER TYPE adv_poison.status ADD VALUE 'closing'")
  s.sql(admin, "INSERT INTO adv_poison.accounts VALUES ('sick','closing',0)")
  s.sql(
    admin,
    "INSERT INTO adv_poison.folio_pending(id,due,machine,command) VALUES ('work:poison-garbage',0,'credit','garbage'),('work:poison-canon',0,'credit','aw.KzU')",
  )
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(db, "relay-sick", app.relay, #("sick", 3))
  // An effect whose payload cannot be encoded aborts its whole turn.
  let assert Error(error.Invalid("command of credit")) =
    runtime.submit(db, "negative", app.relay, #("neg", -5))
  let assert Ok(None) = runtime.audit(db, "negative")
  let assert Error(error.Invalid("command of credit")) =
    runtime.submit(db, "negative", app.relay, #("neg", -5))
  s.check(
    s.scalar(admin, "SELECT count(*) FROM adv_poison.folio_pending") == 3,
    "the failed effect queued nothing",
  )
  let assert Ok(runner) = runtime.start(db, duration.milliseconds(5))
  // Valid work keeps flowing around the poison, submitted concurrently.
  let replies =
    s.concurrent(
      s.repeat(good, fn(i) {
        fn() {
          let key = "k" <> int.to_string(i % 20)
          s.settle(
            fn() {
              runtime.submit(db, "relay-" <> int.to_string(i), app.relay, #(
                key,
                1,
              ))
            },
            40,
            s.Contention,
          )
        }
      }),
      60_000,
    )
  list.each(replies, fn(r) {
    let assert Ok(#(_, runtime.Accepted(Nil))) = r
  })
  // A direct command on the corrupt key fails; others do not.
  let assert Error(error.Corrupt("sql row")) =
    runtime.submit(db, "direct-sick", app.credit, #("sick", 1))
  let assert Ok(None) = runtime.audit(db, "direct-sick")
  let sick = child_id("", "input:relay-sick", 0)
  let poisoned =
    list.sort(
      [
        #("work:poison-canon", "corrupt command of credit"),
        #("work:poison-garbage", "corrupt command of credit"),
        #(sick, "corrupt sql row"),
      ],
      fn(a, b) { string.compare(a.0, b.0) },
    )
  s.until(
    fn() {
      quarantine(db) == poisoned
      && runtime.backlog(db)
      == Ok(runtime.Backlog(pending: 3, due: 0, paused: 3, oldest_due: None))
    },
    20_000,
    "poison was not isolated while other work drained",
  )
  // A whole-table read depends on the corrupt row; point reads do not.
  let assert Error(pog.UnexpectedResultType(_)) = sql.accounts(admin)
  list.each(s.range(0, 19), fn(i) {
    s.check(
      total(admin, "k" <> int.to_string(i)) == Some(good / 20),
      "each healthy key credited exactly once per relay",
    )
  })
  s.check(
    s.scalar(
      admin,
      "SELECT count(*) FROM adv_poison.folio_journal WHERE machine='credit'",
    )
      == good,
    "one delivery receipt per healthy relay",
  )
  // Repairing the record and resuming delivers it once. A payload no
  // decoder accepts is quarantined again on resume, never applied.
  s.sql(admin, "UPDATE adv_poison.accounts SET status='open' WHERE id='sick'")
  let assert Ok(_) = runtime.resume(db, sick)
  let assert Ok(_) = runtime.resume(db, "work:poison-canon")
  s.until(
    fn() {
      total(admin, "sick") == Some(3)
      && quarantine(db)
      == [
        #("work:poison-canon", "corrupt command of credit"),
        #("work:poison-garbage", "corrupt command of credit"),
      ]
    },
    20_000,
    "repaired item was not delivered or poison was not re-quarantined",
  )
  let assert Ok(_) = runtime.stop(runner.data)
  s.check(total(admin, "k") == None, "the non-canonical payload never applied")
  // A corrupt receipt stops only resubmission of that ID; a corrupt trace
  // stops only its replay, and the receipt still deduplicates.
  s.sql(
    admin,
    "UPDATE adv_poison.folio_journal SET result='bogus' WHERE id='input:relay-0'",
  )
  s.sql(
    admin,
    "UPDATE adv_poison.folio_journal SET trace='{\"v\":2}'::json WHERE id='input:relay-1'",
  )
  let assert Error(error.Corrupt(_)) =
    runtime.submit(db, "relay-0", app.relay, #("k0", 1))
  let assert Error(error.Corrupt("journal")) = runtime.replay(db, "relay-1")
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(db, "relay-1", app.relay, #("k1", 1))
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(db, "relay-2", app.relay, #("k2", 1))
  let assert Ok(runtime.Reproduced) = runtime.replay(db, "relay-2")
  let assert Ok([]) = runtime.ready(db, 10)
  s.check(
    s.scalar(admin, "SELECT count(*) FROM adv_poison.folio_pending") == 2,
    "nothing new was queued by the poisoned receipts",
  )
  io.println(
    "Poison isolation: undecodable and non-canonical queued payloads and an unreadable record were quarantined while "
    <> int.to_string(good)
    <> " concurrent relays delivered once; an unencodable effect aborted its turn with no receipt or outbox row; corrupt receipt and trace stopped only their own ID",
  )
  s.report("Adversity poison")
}
