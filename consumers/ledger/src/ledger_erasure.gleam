//// One person erased from the ledger's tables and Folio's, and every table of
//// the database looked through for what is left. `run.sh` runs the steps
//// `seed`, `erase` and `restored`, and takes a backup before the second.

import folio/error
import folio/port.{type Postgres}
import folio/runtime.{Erasure}
import folio/workflow
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None}
import gleam/otp/actor
import gleam/result
import gleam/string
import gleam/time/duration
import ledger.{type Ledger}
import ledger/moment
import ledger/policy
import ledger/postgres
import ledger/wire
import pog

@external(erlang, "ledger_ffi", "env")
fn env(name: String) -> String

type Store =
  runtime.Store(Postgres)

type App =
  Ledger(Postgres)

/// The person, whose address is the account's key and part of message IDs.
const person = "ada@example.org"

pub fn main() -> Nil {
  let name = process.new_name("erasure_pool")
  let assert Ok(actor.Started(_, _)) =
    pog.default_config(name)
    |> pog.user("folio_test")
    |> pog.database(env("LEDGER_DATABASE"))
    |> pog.host(env("FOLIO_SOCKET"))
    |> pog.port(5432)
    |> pog.pool_size(4)
    |> pog.start
  let db = pog.named_connection(name)
  let assert Ok(app) = ledger.new(postgres.ports())
  let assert Ok(store) = runtime.open(app.definition, name)
  let store = runtime.checked(store)
  case env("ROLE") {
    "seed" -> seed(store, app, db)
    "erase" -> erase(store, app, db)
    "restored" -> restored(store, app, db)
    other -> panic as other
  }
}

fn accepted(
  store: Store,
  id: String,
  to: workflow.Address(c, a, r),
  command: c,
) -> Nil {
  let assert Ok(#(_, runtime.Accepted(_))) =
    runtime.submit(store, id, to, command)
    as id
  Nil
}

fn seed(store: Store, app: App, db: pog.Connection) -> Nil {
  let assert Ok(now) = runtime.now(store) |> result.map(moment.unix)
  list.each([person, "other"], fn(who) {
    accepted(store, "open-" <> who, app.credit, wire.OpenAccount(who, 1000))
    let issue = fn(id, due) {
      let command = wire.Issue(who, id, 100, due)
      accepted(store, "issue-" <> id <> "-" <> who, app.invoice, command)
    }
    // One deadline is due now, and two are due later. `erase` takes them in
    // that order, whatever the time is when it runs.
    issue("now", now)
    issue("later", now + 4000)
    issue("gone", now + 4000)
    accepted(store, "cancel-" <> who, app.invoice, wire.Cancel(who, "gone"))
    accepted(store, "reopen-" <> who, app.reopen, wire.Reopen(who, "gone"))
    list.each(["now", "later", "gone"], fn(id) {
      let command = wire.Pay(who, id, "bank ref " <> id <> who, 100)
      accepted(store, "pay-" <> id <> "-" <> who, app.payment, command)
    })
  })
  let assert Ok(_) = pog.query("ANALYZE") |> pog.execute(db)
  // The search finds the person in every table that a row of theirs is in.
  let assert [
    "ledger.accounts",
    "ledger.folio_instances",
    "ledger.folio_journal",
    "ledger.folio_pending",
    "ledger.invoices",
    "ledger.payments",
  ] = named(db)
  io.println("seeded: six tables name the person")
}

/// What the application runs for a person: its own rows in a turn, then what
/// Folio keeps. It is repeated until nothing waits.
fn forget_person(store: Store, app: App) -> runtime.Erasure {
  // Its ID is the entry in the list of erasures, not the person.
  let closed =
    runtime.submit(store, "erasure-17", app.closing, wire.Close(person))
  let assert True = case closed {
    Ok(#(_, runtime.Accepted(Nil))) | Error(error.Erased) -> True
    _ -> False
  }
    as string.inspect(closed)
  let assert Ok(done) = runtime.erase(store, ledger.about(person))
  done
}

fn erase(store: Store, app: App, db: pog.Connection) -> Nil {
  // The two that were due first, one of them the person's: its second delivery
  // comes after the erasure.
  let assert Ok([first, second]) = runtime.ready(store, 2)
  let assert True = runtime.due(first) == runtime.due(second)
  let assert Ok(_) = runtime.deliver(store, first)
  let assert Ok(_) = runtime.deliver(store, second)

  // Two deadlines are not delivered yet, and the erasure says so.
  let assert Erasure(erased, [_, _], []) = forget_person(store, app)
  let assert True = erased > 8
  let assert ["ledger.folio_pending"] = named(db)
  io.println(
    "first pass: " <> int.to_string(erased) <> " erased, two deadlines wait",
  )

  let tickets = due(store, 4, 100)
  list.each(tickets, fn(t) {
    let assert Ok(_) = runtime.deliver(store, t)
  })
  // The refused deadlines left receipts. The second time nothing is found.
  let assert Erasure(2, [], []) = forget_person(store, app)
  let assert Erasure(0, [], []) = forget_person(store, app)
  clean(db)

  duplicates(store, app)
  // Delayed deliveries. A receipt of the other account still answers.
  let answers =
    list.map([first, second, ..tickets], fn(t) {
      runtime.deliver(store, t) |> result.replace(Nil)
    })
  let assert 3 = list.count(answers, fn(a) { a == Error(error.Erased) })
  let assert 3 = list.count(answers, fn(a) { a == Ok(Nil) })
  let assert Ok(runtime.Reproduced) = runtime.replay(store, "issue-now-other")
  clean(db)

  // A message about the person that comes later is new. It is refused, and
  // its receipt names them: the next run of the list finds it.
  let assert Ok(#(_, runtime.Refused(policy.UnknownAccount))) =
    runtime.submit(store, "late", app.payment, wire.Pay(person, "now", "x", 1))
  let assert ["ledger.folio_instances", "ledger.folio_journal"] = named(db)
  let assert Erasure(1, [], []) = forget_person(store, app)
  clean(db)

  // Something that `about` does not know is reported, not passed over.
  let assert Ok(Erasure(0, [], [_, ..])) =
    runtime.erase(store, fn(_, _, _) { Error(Nil) })
  io.println(
    "erased: no table names the person, and repeated messages ran nothing",
  )
}

/// The work that is due, once there is this much of it.
fn due(store: Store, count: Int, tries: Int) -> List(runtime.Ticket) {
  let assert Ok(found) = runtime.ready(store, 10)
  case list.length(found) == count, tries {
    True, _ -> found
    False, 0 -> panic as "the deadlines did not come"
    False, _ -> {
      process.sleep(100)
      due(store, count, tries - 1)
    }
  }
}

fn duplicates(store: Store, app: App) -> Nil {
  let id = "open-" <> person
  // The same command, another one, and another workflow.
  let assert Error(error.Erased) =
    runtime.submit(store, id, app.credit, wire.OpenAccount(person, 1000))
  let assert Error(error.Erased) =
    runtime.submit(store, id, app.credit, wire.OpenAccount("eve", 5))
  let assert Error(error.Erased) =
    runtime.submit(store, id, app.closing, wire.Close("other"))
  let assert Error(error.Erased) = runtime.replay(store, id)
  let assert Error(error.Erased) = runtime.audit(store, id)
  let assert Error(error.Erased) = runtime.settlement(store, id, app.credit)
  // An ID that was never used, and one of the other account.
  let assert Ok(None) = runtime.audit(store, "never")
  let assert Error(error.ReusedId) =
    runtime.submit(store, "open-other", app.credit, wire.OpenAccount("eve", 5))
  accepted(store, "open-other", app.credit, wire.OpenAccount("other", 1000))
}

/// The backup was taken before the erasure: the person is back. The list of
/// erasures is not in the backup, and running it again removes them.
fn restored(store: Store, app: App, db: pog.Connection) -> Nil {
  let assert 6 = list.length(named(db))
  let assert Erasure(_, [_, ..], []) = forget_person(store, app)
  list.each(due(store, 6, 100), fn(t) {
    let assert Ok(_) = runtime.deliver(store, t)
  })
  let assert Erasure(_, [], []) = forget_person(store, app)
  let assert Erasure(0, [], []) = forget_person(store, app)
  clean(db)
  duplicates(store, app)
  io.println(
    "restored: the person was back in six tables, and was erased again",
  )

  // The control, and what `forget` is documented to do: the ID is gone, so
  // the old request runs again and the person is back.
  process.sleep(5)
  let assert Ok(n) = runtime.forget(store, duration.milliseconds(1), 1000)
  let assert True = n > 10
  let assert Ok(0) = runtime.forget(store, duration.milliseconds(1), 1000)
  accepted(store, "open-" <> person, app.credit, wire.OpenAccount(person, 1000))
  let assert True = named(db) != []
  accepted(store, "open-other", app.credit, wire.OpenAccount("other", 1000))
  io.println(
    "control: an old request ran again once its erased receipt was forgotten",
  )
}

/// Nothing names the person, and an erased receipt holds a digest and a time.
fn clean(db: pog.Connection) -> Nil {
  let assert [] = named(db)
  let assert ["digest recorded_at true"] =
    texts(
      db,
      "SELECT DISTINCT (SELECT string_agg(k, ' ' ORDER BY k) FROM jsonb_object_keys(to_jsonb(e)) k)
       || ' ' || (digest ~ '^[0-9a-f]{64}$')::text
       FROM ledger.folio_erased e",
    )
  Nil
}

/// The tables with a row that names the person: see `scripts/named.sql`.
fn named(db: pog.Connection) -> List(String) {
  texts(db, "SELECT name FROM public.named('" <> person <> "')")
}

fn texts(db: pog.Connection, query: String) -> List(String) {
  let assert Ok(found) =
    pog.query(query)
    |> pog.returning(d.at([0], d.string))
    |> pog.execute(db)
  found.rows
}
