import check
import gleam/erlang/process
import gleam/io
import gleam/option.{None, Some}
import gleam/time/duration
import installed
import pog
import reminders
import shire/runtime

fn until(probe: fn() -> Bool, attempts: Int) {
  case probe(), attempts {
    True, _ -> Nil
    False, 0 -> panic as "runtime did not progress"
    False, _ -> {
      process.sleep(10)
      until(probe, attempts - 1)
    }
  }
}

fn sql(admin: pog.Connection, statement: String) -> Nil {
  let assert Ok(_) = pog.execute(pog.query(statement), admin)
  Nil
}

@external(erlang, "check_ffi", "kill_poller")
fn kill_poller(pid: process.Pid) -> Bool

pub fn main() {
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  let assert Ok(app) = reminders.new(reminders.postgres())
  let db = installed.open(app.program, pool) |> runtime.checked
  let assert Ok(_) = runtime.submit(db, "a", app.start, "bad")
  // A hand edit leaves a row the port cannot read.
  sql(admin, "ALTER TABLE reminders.counts ALTER COLUMN count DROP NOT NULL")
  sql(admin, "INSERT INTO reminders.counts (item, count) VALUES ('bad', NULL)")
  let assert Ok(_) = runtime.submit(db, "b", app.start, "ok")
  let assert Ok(run) = runtime.start(db, duration.milliseconds(20))
  let assert True = kill_poller(run.pid)
  until(fn() { reminders.reminded(pool, "ok") == Some(1) }, 300)
  until(
    fn() {
      case runtime.quarantined(db, 10) {
        Ok([_]) -> True
        _ -> False
      }
    },
    500,
  )
  let assert Ok([stuck]) = runtime.quarantined(db, 10)
  let assert "corrupt sql row" = stuck.reason
  let assert Ok(_) = runtime.stop(run.data)
  sql(admin, "UPDATE reminders.counts SET count = 0 WHERE item = 'bad'")
  sql(admin, "ALTER TABLE reminders.counts ALTER COLUMN count SET NOT NULL")
  let assert Ok(_) = runtime.resume(db, stuck.id)
  let assert Ok(_) = runtime.submit(db, "c", app.start, "restart")
  let assert None = reminders.reminded(pool, "restart")
  let reopened = installed.open(app.program, pool) |> runtime.checked
  let assert Ok(one) = runtime.start(reopened, duration.milliseconds(20))
  let assert Ok(two) = runtime.start(reopened, duration.milliseconds(20))
  until(
    fn() {
      reminders.reminded(pool, "bad") == Some(1)
      && reminders.reminded(pool, "restart") == Some(1)
    },
    300,
  )
  let assert Ok(_) = runtime.stop(one.data)
  let assert Ok(_) = runtime.stop(two.data)
  let assert Ok(stats) = runtime.backlog(db)
  let assert 0 = stats.pending
  let assert Ok(runtime.Reproduced) = runtime.replay(db, "a")
  io.println(
    "Worker restart, durable quarantine, repair and dual-poller recovery passed",
  )
}
