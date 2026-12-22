//// How long unrelated work waits behind one item that cannot go on. A worker
//// joins its page before it reads the next, so an item that keeps trying
//// keeps the items that became due meanwhile.
////
//// One reminder is blocked in one of four ways while another item becomes
//// due every 50 ms. Printed is how late those others were delivered, by the
//// database's clock. Before calls had a limit, the most was 3.8 s, 0.03 s,
//// 5.1 s and 20 s. A worker with its own rule keeps within that; the control
//// delivers as a caller does, until the limit of ten seconds.
//// Run on a disposable cluster: `scripts/bench blocked_page`.

import adversity_support as s
import check
import folio/port.{type Postgres}
import folio/runtime
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import gleam/time/duration
import installed
import pog
import reminders

type Bench {
  Bench(
    pool: process.Name(pog.Message),
    look: pog.Connection,
    app: reminders.Reminders(Postgres),
  )
}

/// What holds the item `blocked`.
type Obstacle {
  /// Another session holds its row.
  Held
  /// Its write does this first.
  Writes(body: String)
}

/// What delivers.
type Worker {
  Folios
  /// The control: a page at a time as well, by `runtime.deliver`.
  LikeACaller
}

pub fn main() -> Nil {
  let pool = check.connect()
  let assert Ok(app) = reminders.new(reminders.postgres())
  let on = Bench(pool, pog.named_connection(check.connect()), app)
  let conflicts = Writes("RAISE serialization_failure;")
  let held = measure(on, "a held lock", Held, Folios, 120)
  let assert True = held < 4500
  let conflicting = measure(on, "constant conflicts", conflicts, Folios, 120)
  let assert True = conflicting < 2000
  let working =
    measure(
      on,
      "each attempt works for 1 s, then conflicts",
      Writes("PERFORM pg_sleep(1); RAISE serialization_failure;"),
      Folios,
      120,
    )
  let assert True = working < 6000
  // A slow turn may use its own five seconds, and here it loses the first
  // attempts to conflicts with the others.
  let slow =
    measure(
      on,
      "one turn that takes 4 s",
      Writes("PERFORM pg_sleep(4);"),
      Folios,
      180,
    )
  let assert True = slow < 10_000
  let control =
    measure(on, "the control, constant conflicts", conflicts, LikeACaller, 25)
  let assert True = control > 8000
  Nil
}

/// The most that an unrelated item was late.
fn measure(
  on: Bench,
  label: String,
  obstacle: Obstacle,
  worker: Worker,
  items: Int,
) -> Int {
  installed.emptied(on.pool, "reminders")
  let store = installed.open(on.app.program, on.pool)
  let assert Ok(_) = runtime.submit(store, "blocked", on.app.start, "blocked")
  let release = block(on, obstacle)
  process.sleep(50)
  let stop = case worker {
    Folios -> {
      let assert Ok(worker) = runtime.start(store, duration.milliseconds(20))
      fn() {
        let assert Ok(Nil) = runtime.stop(worker.data)
        Nil
      }
    }
    LikeACaller -> {
      let worker = process.spawn_unlinked(fn() { pages(store) })
      fn() { process.kill(worker) }
    }
  }
  list.each(s.range(1, items), fn(n) {
    let id = "free" <> int.to_string(n)
    process.spawn(fn() {
      let assert Ok(_) = runtime.submit(store, id, on.app.start, id)
    })
    process.sleep(50)
  })
  s.until(fn() { list.length(lateness(on)) == items }, 60_000, label)
  release()
  stop()
  let late = lateness(on)
  let most = percentile(late, 100)
  io.println(
    string.pad_end(label, 44, " ")
    <> "unrelated items late by ms: p50 "
    <> int.to_string(percentile(late, 50))
    <> "  p95 "
    <> int.to_string(percentile(late, 95))
    <> "  most "
    <> int.to_string(most),
  )
  most
}

fn pages(store: runtime.Store(Postgres)) -> Nil {
  let assert Ok(page) = runtime.ready(store, 16)
  list.map(page, fn(ticket) { fn() { runtime.deliver(store, ticket) } })
  |> s.concurrent(60_000)
  process.sleep(20)
  pages(store)
}

fn block(on: Bench, obstacle: Obstacle) -> fn() -> Nil {
  case obstacle {
    Held -> {
      s.sql(on.look, "INSERT INTO reminders.counts VALUES ('blocked', 0)")
      let session = pog.named_connection(check.connect())
      // The driver gives this up after 5 s, and closes the connection. The
      // server goes on with it, so the row stays locked without a gap.
      process.spawn(fn() {
        pog.query(
          "DO $$ BEGIN PERFORM FROM reminders.counts WHERE item = 'blocked' FOR UPDATE; PERFORM pg_sleep(300); END $$",
        )
        |> pog.execute(session)
      })
      process.sleep(100)
      fn() {
        s.sql(
          on.look,
          "SELECT pg_terminate_backend(pid)::text FROM pg_stat_activity WHERE query LIKE 'DO $$ BEGIN PERFORM FROM reminders.counts%'",
        )
      }
    }
    Writes(body) -> {
      s.sql(
        on.look,
        "CREATE OR REPLACE FUNCTION reminders.slow() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN "
          <> body
          <> " RETURN NEW; END $$",
      )
      s.sql(
        on.look,
        "CREATE TRIGGER slow BEFORE INSERT ON reminders.counts FOR EACH ROW WHEN (NEW.item = 'blocked') EXECUTE FUNCTION reminders.slow()",
      )
      fn() { s.sql(on.look, "DROP TRIGGER slow ON reminders.counts") }
    }
  }
}

/// How late each unrelated reminder ran, sorted. It is due 10 ms after the
/// turn that armed it.
fn lateness(on: Bench) -> List(Int) {
  s.texts(
    on.look,
    "SELECT (r.moment - a.moment - 10)::text FROM reminders.folio_journal r JOIN reminders.folio_journal a ON a.command = r.command AND a.machine = 'start' WHERE r.machine = 'reminder' AND r.command NOT LIKE '%blocked%'",
  )
  |> list.filter_map(int.parse)
  |> list.sort(int.compare)
}

fn percentile(sorted: List(Int), pct: Int) -> Int {
  let n = list.length(sorted)
  let assert [value, ..] = list.drop(sorted, int.min(n - 1, n * pct / 100))
  value
}
