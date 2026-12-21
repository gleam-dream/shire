//// Runtime hardening checks against a fresh unique schema:
//// - startup validation of poll_ms,
//// - a crashing observer neither stops delivery nor crash-loops the tree,
//// - a poisoned item is retried and quarantined while the backlog keeps
////   growing (no cursor starvation), and all other work completes.

import check
import folio/runtime
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/option.{Some}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import pog
import reminders

@external(erlang, "os", "system_time")
fn system_time(unit: Int) -> Int

fn until(probe: fn() -> Bool, attempts: Int, what: String) -> Nil {
  case probe(), attempts {
    True, _ -> Nil
    False, 0 -> panic as what
    False, _ -> {
      process.sleep(10)
      until(probe, attempts - 1, what)
    }
  }
}

fn produce(db, start, n: Int, limit: Int, stop, done: process.Subject(Int)) {
  case process.receive(stop, 0), n >= limit {
    Ok(Nil), _ | _, True -> process.send(done, n)
    _, False -> {
      let assert Ok(t) = runtime.now(db)
      let assert Ok(_) =
        runtime.submit(
          db,
          "p" <> int.to_string(n),
          t,
          start,
          "k" <> int.to_string(n),
        )
      let assert Ok(_) =
        runtime.submit(
          db,
          "q" <> int.to_string(n),
          t,
          start,
          "j" <> int.to_string(n),
        )
      produce(db, start, n + 1, limit, stop, done)
    }
  }
}

fn drain(events: process.Subject(runtime.Event), n: Int) -> Int {
  case process.receive(events, 0) {
    Ok(_) -> drain(events, n + 1)
    Error(_) -> n
  }
}

pub fn main() -> Nil {
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  let name = "runtime_" <> int.to_string(system_time(1000))
  let #(definition, start, read) = reminders.app(name)
  let assert Ok(_) = runtime.migrate(definition, pool)
  let assert Ok(db) = runtime.open(definition, pool)

  // Startup refuses invalid polling intervals before spawning anything.
  let assert Error(actor.InitFailed(_)) = runtime.start(db, 0)
  let assert Error(actor.InitFailed(_)) = runtime.start(db, 60_001)

  // Poisoned row: delivering its reminder fails with a corrupt value.
  let assert Ok(_) =
    pog.execute(
      pog.query("INSERT INTO " <> name <> ".counts VALUES ('','bad','broken')"),
      admin,
    )
  let assert Ok(t0) = runtime.now(db)
  let assert Ok(_) = runtime.submit(db, "bad", t0 - 100, start, "bad")
  // Preload a backlog behind the poisoned item.
  let done = process.new_subject()
  let _ = produce(db, start, 0, 100, process.new_subject(), done)
  let assert Ok(100) = process.receive(done, 0)

  // Every observer call reports, then raises. Without isolation the worker
  // would exceed the default restart intensity and take down the tree.
  let events = process.new_subject()
  let observe = fn(event: runtime.Event) {
    process.send(events, event)
    panic as "observer failure"
  }
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(db, 5, observe))
    |> supervisor.start

  // Keep growing the backlog while the runner works through it.
  let feeder = process.new_subject()
  let producer =
    process.spawn(fn() {
      let stop = process.new_subject()
      process.send(feeder, stop)
      produce(db, start, 100, 5000, stop, done)
    })
  let assert Ok(stop) = process.receive(feeder, 1000)

  // The poisoned item is revisited (backoff, then paused) while new work is
  // still arriving: the cursor does not starve older due items.
  until(
    fn() {
      case runtime.quarantined(db, 10) {
        Ok([_]) -> True
        _ -> False
      }
    },
    1500,
    "poisoned item was not quarantined under a growing backlog",
  )
  let assert True = process.is_alive(producer)
  process.send(stop, Nil)
  let produced =
    2
    * case process.receive(done, 5000) {
      Ok(n) -> n
      Error(_) -> panic as "producer did not stop"
    }
  let assert Ok([stuck]) = runtime.quarantined(db, 10)
  let assert "corrupt" = stuck.reason

  // Everything else drains; only the quarantined item remains.
  until(
    fn() {
      case runtime.backlog(db) {
        Ok(runtime.Backlog(pending: 1, paused: 1, ..)) -> True
        _ -> False
      }
    },
    3000,
    "backlog did not drain past the poisoned item",
  )
  let assert Ok(Some(1)) = runtime.inspect(db, read("k0"))
  let assert Ok(Some(1)) = runtime.inspect(db, read("j99"))
  let observed = drain(events, 0)
  let assert True = observed >= produced
  let assert True = process.is_alive(tree.pid)

  process.unlink(tree.pid)
  process.kill(tree.pid)
  io.println(
    "Runtime: startup checks, observer isolation ("
    <> int.to_string(observed)
    <> " raising callbacks) and quarantine under a growing backlog of "
    <> int.to_string(produced)
    <> " items passed",
  )
}
