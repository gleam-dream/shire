import check
import folio
import folio/runtime
import gleam/erlang/process
import gleam/io
import gleam/option.{None, Some}
import pog
import reminders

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

@external(erlang, "check_ffi", "kill_poller")
fn kill_poller(pid: process.Pid) -> Bool

pub fn main() {
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  let #(definition, start, read) = reminders.app("automatic")
  let assert Ok(_) = runtime.migrate(definition, pool)
  let assert Ok(db) = runtime.open(definition, pool)
  let assert Ok(_) =
    pog.execute(
      pog.query("INSERT INTO automatic.counts VALUES ('','bad','broken')"),
      admin,
    )
  let assert Ok(_) = runtime.submit(db, "a", 0, start, "bad")
  let assert Ok(_) = runtime.submit(db, "b", 1, start, "ok")
  let assert Ok(run) = runtime.start(db, 20)
  let assert True = kill_poller(run.pid)
  until(fn() { runtime.inspect(db, read("ok")) == Ok(Some(1)) }, 300)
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
  let assert "corrupt" = stuck.reason
  let assert Ok(_) = runtime.stop(run)
  let assert Ok(_) =
    pog.execute(
      pog.query("UPDATE automatic.counts SET value='0' WHERE item='bad'"),
      admin,
    )
  let assert Ok(_) = runtime.resume(db, stuck.id)
  let assert Ok(_) = runtime.submit(db, "c", 2, start, "restart")
  let assert Ok(None) = runtime.inspect(db, read("restart"))
  let assert Ok(reopened) = runtime.open(definition, pool)
  let assert Ok(one) = runtime.start(reopened, 20)
  let assert Ok(two) = runtime.start(reopened, 20)
  until(
    fn() {
      runtime.inspect(db, read("bad")) == Ok(Some(1))
      && runtime.inspect(db, read("restart")) == Ok(Some(1))
    },
    300,
  )
  let assert Ok(_) = runtime.stop(one)
  let assert Ok(_) = runtime.stop(two)
  let assert Ok(stats) = runtime.backlog(db)
  let assert 0 = stats.pending
  let assert Ok(folio.Reproduced) = folio.replay(db, "a")
  io.println(
    "Worker restart, durable quarantine, repair and dual-poller recovery passed",
  )
}
