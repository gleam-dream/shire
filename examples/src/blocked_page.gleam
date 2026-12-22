//// How long unrelated work waits behind one item that cannot go on. A worker
//// joins its page before it reads the next, so an item that keeps trying
//// keeps the items that became due meanwhile.
////
//// One reminder is blocked in one of four ways while another item becomes
//// due every 50 ms. Printed is how late those others were delivered, by the
//// database's clock.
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
import installed
import pog
import reminders

const items = 240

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

pub fn main() -> Nil {
  let pool = check.connect()
  let assert Ok(app) = reminders.new(reminders.postgres())
  let on = Bench(pool, pog.named_connection(check.connect()), app)
  measure(on, "a held lock", Held)
  measure(on, "constant conflicts", Writes("RAISE serialization_failure;"))
  measure(
    on,
    "each attempt works for 1 s, then conflicts",
    Writes("PERFORM pg_sleep(1); RAISE serialization_failure;"),
  )
  measure(on, "one turn that takes 4 s", Writes("PERFORM pg_sleep(4);"))
}

fn measure(on: Bench, label: String, obstacle: Obstacle) -> Nil {
  installed.emptied(on.pool, "reminders")
  let store = installed.open(on.app.program, on.pool)
  let assert Ok(_) = runtime.submit(store, "blocked", on.app.start, "blocked")
  let release = block(on, obstacle)
  process.sleep(50)
  let assert Ok(worker) = runtime.start(store, 20)
  list.each(s.range(1, items), fn(n) {
    let id = "free" <> int.to_string(n)
    process.spawn(fn() {
      let assert Ok(_) = runtime.submit(store, id, on.app.start, id)
    })
    process.sleep(50)
  })
  s.until(fn() { list.length(lateness(on)) == items }, 60_000, label)
  release()
  let assert Ok(Nil) = runtime.stop(worker.data)
  let late = lateness(on)
  io.println(
    string.pad_end(label, 44, " ")
    <> "unrelated items late by ms: p50 "
    <> int.to_string(percentile(late, 50))
    <> "  p95 "
    <> int.to_string(percentile(late, 95))
    <> "  most "
    <> int.to_string(percentile(late, 100)),
  )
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
