//// A host that vanishes closes nothing, so PostgreSQL would keep the session
//// of its turn, with its locks. Folio has PostgreSQL end a transaction that
//// is idle for longer than its attempt may take.
////
//// The host is a second program that is stopped by a signal: its kernel still
//// holds the connection, and nobody answers on it. What packets that vanish
//// add is in `scripts/hosts`.

import adversity_support as s
import bank
import bank/sql
import check
import folio/codec
import folio/error
import folio/migration
import folio/port
import folio/runtime
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import gleam/time/duration
import installed
import pog

type Program

@external(erlang, "adversity_ffi", "beside")
fn beside(
  module: String,
  environment: List(#(String, String)),
  work: fn(Program, Int) -> a,
) -> a

@external(erlang, "adversity_ffi", "hear")
fn hear(program: Program, ms: Int) -> Result(String, Nil)

@external(erlang, "patience_ffi", "signal")
fn signal(pids: List(Int), signal: String) -> Nil

/// The limit of a call on the host that vanishes, so also of its one attempt.
const limit = 1000

/// What PostgreSQL adds to it before it ends the session.
const margin = 200

/// Well before this the other host must go on. The control waits for longer.
const soon = 2000

pub fn main() -> Nil {
  case s.env("FOLIO_ROLE") {
    "" -> judge()
    "migrator" as how | "unlimited migrator" as how -> migrator(how)
    how -> host(how)
  }
}

// --- the host that vanishes ------------------------------------------------

/// One credit, which says `saved` and the session's limit once its row is
/// written, and does not go on by itself.
fn host(how: String) -> Nil {
  let store =
    opened(check.connect(), fn(db) {
      use _ <- result.try(case how {
        // The control: as if Folio had set no limit.
        "unlimited" -> idle(db, "0")
        _ -> Ok(Nil)
      })
      use ms <- result.try(number(
        db,
        "SELECT setting::bigint FROM pg_settings
            WHERE name = 'idle_in_transaction_session_timeout'",
      ))
      io.println("saved " <> int.to_string(ms))
      case how {
        "statement" -> number(db, "SELECT 1::bigint FROM pg_sleep(30)")
        "commit" -> Ok(0)
        _ -> {
          process.sleep(limit + 500)
          Ok(0)
        }
      }
      |> result.replace(Nil)
    })
  let answer = credit(store, limit, how, how)
  io.println("answer " <> string.inspect(answer))
}

/// The next release of the bank, which stops before its COMMIT. Then the name
/// that every turn reads is locked.
fn migrator(how: String) -> Nil {
  let assert Ok(#(_, text)) = migration.file(["bank", "2"])
  let assert Ok(#(up, _)) = string.split_once(text, "--- migration:down")
  let bound = "SET LOCAL idle_in_transaction_session_timeout = "
  // One second for the four of the file, or for the control none.
  let assert Ok(#(before, after)) = string.split_once(up, bound <> "'4s'")
  let text = case how {
    "migrator" -> before <> bound <> "'1s'" <> after
    _ -> before <> bound <> "'0'" <> after
  }
  let statements =
    string.split(text, "\n")
    |> list.filter(fn(line) { !string.starts_with(line, "--") })
    |> string.join("\n")
    |> string.split(";\n")
    |> list.filter(fn(statement) { string.trim(statement) != "" })
  let db = pog.named_connection(check.connect())
  let _ =
    pog.transaction(db, fn(tx) {
      list.each(statements, s.sql(tx, _))
      io.println("saved 1000")
      process.sleep(60_000)
      Error(Nil)
    })
  Nil
}

fn opened(pool, saved: fn(port.Db(port.Writing)) -> Result(Nil, port.Failure)) {
  let ports = bank.postgres()
  let credit =
    port.postgres(
      load: fn(db, command: bank.Credit) {
        use found <- result.map(port.optional(db, sql.balance(_, command.0)))
        #(option.map(found, fn(row) { row.balance }) |> option.unwrap(0), Nil)
      },
      save: fn(db, step) {
        use _ <- result.try(port.wrote(
          db,
          sql.put_balance(_, step.command.0, step.after),
          rows: 1,
        ))
        saved(db)
      },
    )
  let assert Ok(app) = bank.new(bank.Ports(..ports, credit:))
  #(installed.open(app.program, pool), app)
}

fn credit(on: #(runtime.Store(port.Postgres), bank.Bank(m)), ms, id, to) {
  let #(store, app) = on
  runtime.submit(
    runtime.within(store, duration.milliseconds(ms)),
    id,
    app.credit,
    #(to, 1),
  )
  |> result.map(fn(done) { done.1 })
}

fn number(db: port.Db(access), statement: String) -> Result(Int, port.Failure) {
  use db <- port.one(db)
  pog.query(statement)
  |> pog.returning(decode.at([0], decode.int))
  |> pog.execute(db)
}

/// Have PostgreSQL end this transaction when it is idle for so long.
fn idle(db: port.Db(access), ms: String) -> Result(Nil, port.Failure) {
  number(
    db,
    "SELECT length(set_config('idle_in_transaction_session_timeout', '"
      <> ms
      <> "', true))::bigint",
  )
  |> result.replace(Nil)
}

// --- the other host --------------------------------------------------------

fn judge() -> Nil {
  let pool = check.connect()
  let look = pog.named_connection(check.connect())
  let on = opened(pool, fn(_) { Ok(Nil) })

  // In a turn, between its last statement and COMMIT. The host comes back
  // afterwards, as one that was only paused does.
  let #(ms, answer) = {
    use program, pid <- vanished("silent", look)
    let ms = served(on, "silent")
    signal([pid], "CONT")
    let assert Ok(answer) = hear(program, 5000)
    #(ms, answer)
  }
  let assert True = ms < soon as int.to_string(ms)
  let assert "answer Error(Busy)" = answer
  let assert 1 = balance(look, "silent")
  io.println(
    "Vanished: a host stopped in a turn, and another went on with its instance after "
    <> int.to_string(ms)
    <> " ms; the first came back and heard Busy, and only the other's credit is there",
  )

  // A release waits for the same turn.
  let ms = {
    use _, _ <- vanished("release", look)
    let from = s.millis()
    let assert Ok(Nil) = release(look, "5s")
    s.millis() - from
  }
  io.println(
    "Vanished: a release waited "
    <> int.to_string(ms)
    <> " ms for the turn of a vanished host",
  )

  // The control: PostgreSQL's own settings, which limit nothing.
  {
    use _, _ <- vanished("unlimited", look)
    let assert Error(error.Busy) = credit(on, 3 * limit, "next", "unlimited")
    let assert Error(_) = release(look, "2s")
    Nil
  }
  io.println(
    "Vanished: CONTROL, without Folio's limit the other host was Busy for 3000 ms and a release failed on its lock",
  )

  // While a statement runs: its own limit ends it, and the turn with it.
  let ms = {
    use _, _ <- vanished("statement", look)
    served(on, "statement")
  }
  let assert True = ms < soon as int.to_string(ms)
  io.println(
    "Vanished: a host stopped while its statement ran, and another went on after "
    <> int.to_string(ms)
    <> " ms",
  )

  // While PostgreSQL commits. That goes on without the host, and to its end.
  list.each(slow_commit, s.sql(look, _))
  let ms = {
    use _, _ <- vanished("commit", look)
    served(on, "commit")
  }
  s.sql(look, "DROP TRIGGER slow ON bank.accounts")
  let assert 2 = balance(look, "commit")
  io.println(
    "Vanished: a host stopped during a COMMIT of 1500 ms, which went through, and another went on after "
    <> int.to_string(ms)
    <> " ms",
  )

  // A migrator holds the name of the release, which every turn reads.
  let ms = {
    use _, _ <- vanished("migrator", look)
    served(on, "migrator")
  }
  let assert True = ms < soon as int.to_string(ms)
  {
    use _, _ <- vanished("unlimited migrator", look)
    let assert Error(error.Busy) = credit(on, 3 * limit, "beside", "anybody")
    Nil
  }
  io.println(
    "Vanished: a migrator stopped before its COMMIT, and turns went on after "
    <> int.to_string(ms)
    <> " ms; CONTROL, without the file's limit every turn was Busy for 3000 ms",
  )

  ended(pool, look)
}

const slow_commit = [
  "CREATE FUNCTION bank.slow() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN PERFORM pg_sleep(1.5); RETURN NULL; END $$",
  "CREATE CONSTRAINT TRIGGER slow AFTER INSERT ON bank.accounts
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION bank.slow()",
]

/// Stop a host in its turn on the account named after how it stops.
fn vanished(
  how: String,
  look: pog.Connection,
  work: fn(Program, Int) -> a,
) -> a {
  let environment = [
    #("FOLIO_ROLE", how),
    #("FOLIO_SOCKET", check.socket()),
    #("FOLIO_DATABASE", check.own_database()),
  ]
  use program, pid <- beside("adversity_vanished", environment)
  let assert Ok("saved " <> ms) = hear(program, 20_000) as how
  let assert Ok(ms) = int.parse(ms)
  let assert True = how == "unlimited" || ms > 0 && ms <= limit + margin
    as { how <> ": limited to " <> int.to_string(ms) }
  case how {
    "commit" | "statement" ->
      s.until(
        fn() {
          s.scalar(
            look,
            "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'PgSleep'
              AND datname = current_database()",
          )
          == 1
        },
        5000,
        how,
      )
    _ -> Nil
  }
  signal([pid], "STOP")
  work(program, pid)
}

/// The next credit of that account, and how long it took.
fn served(on, how: String) -> Int {
  let from = s.millis()
  let assert Ok(runtime.Accepted(_)) = credit(on, 10_000, how <> " next", how)
    as how
  s.millis() - from
}

fn balance(look: pog.Connection, of: String) -> Int {
  s.scalar(look, "SELECT balance FROM bank.accounts WHERE id = '" <> of <> "'")
}

/// Take the lock of a release, and leave the release as it is.
fn release(look: pog.Connection, limit: String) {
  let done =
    pog.transaction(look, fn(db) {
      use _ <- result.try(
        pog.execute(pog.query("SET LOCAL lock_timeout = '" <> limit <> "'"), db)
        |> result.map_error(Error),
      )
      pog.query("ALTER VIEW bank.folio_revision_1 RENAME TO folio_revision_2")
      |> pog.execute(db)
      |> result.map_error(Error)
      |> result.try(fn(_) { Error(Ok(Nil)) })
    })
  case done {
    Error(pog.TransactionRolledBack(ended)) -> ended
    other -> panic as string.inspect(other)
  }
}

// --- a session that PostgreSQL ended under a host that lives ---------------

/// It happens if a port or the application's own setting has a shorter limit.
/// It is a lost connection: nothing was committed, and the turn runs again.
fn ended(pool, look: pog.Connection) -> Nil {
  let calls = process.new_subject()
  let slow = fn(times: Int) {
    use db <- opened(pool)
    process.send(calls, Nil)
    case s.scalar(look, "SELECT nextval('public.tries')") > times {
      True -> Ok(Nil)
      False -> {
        use _ <- result.try(idle(db, "100"))
        process.sleep(300)
        number(db, "SELECT 1::bigint") |> result.replace(Nil)
      }
    }
  }
  let again = fn() { s.sql(look, "ALTER SEQUENCE public.tries RESTART") }
  s.sql(look, "CREATE SEQUENCE public.tries")
  let assert Ok(runtime.Accepted(1)) = credit(slow(1), 10_000, "once", "once")
  let assert 2 = s.scalar(look, "SELECT last_value FROM public.tries")
  again()
  let assert Error(error.Busy) = credit(slow(1000), limit, "always", "always")
  let assert 0 =
    s.scalar(
      look,
      "SELECT count(*) FROM bank.folio_journal WHERE id = 'input:always'",
    )

  // A worker whose sessions end does not count it against the item.
  again()
  let assert Ok(command) =
    codec.encode(codec.pair(codec.text, codec.integer), #("item", 1))
  s.sql(look, "INSERT INTO bank.folio_pending (id, due, machine, command, depth)
      VALUES ('work:item', 0, 'credit', '" <> command <> "', 0)")
  let #(store, _) = slow(12)
  let assert Ok(run) = runtime.start(store, duration.milliseconds(10))
  s.until(
    fn() { s.scalar(look, "SELECT last_value FROM public.tries") > 10 },
    20_000,
    "ten attempts of the worker",
  )
  let assert 0 =
    s.scalar(look, "SELECT failures::bigint FROM bank.folio_pending")
  s.until(
    fn() { s.scalar(look, "SELECT count(*) FROM bank.folio_pending") == 0 },
    20_000,
    "the item",
  )
  let assert Ok(_) = runtime.stop(run.data)
  let assert 1 = balance(look, "item")
  io.println(
    "Vanished: a living host whose session PostgreSQL ended ran its turn again, or was Busy; an item was delivered after twelve such ends, without a failure counted",
  )
}
