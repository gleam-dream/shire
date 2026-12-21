//// Slow, raising and hanging observers.
////
//// An observer runs in a process of its own, fed by the worker. A raising
//// observer must not stop or restart delivery, a slow one sees every event
//// late but slows no delivery, and a worker whose observer hangs must not
//// hold back a second worker. In every case each item is applied exactly
//// once.

import adversity_support as s
import check
import folio/runtime
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/otp/static_supervisor as supervisor
import pog
import reminders

fn submit_batch(db, start, prefix: String, n: Int) -> List(String) {
  s.repeat(n, fn(i) {
    let key = prefix <> int.to_string(i)
    let assert Ok(_) = runtime.submit(db, key, start, key)
    key
  })
}

fn delivered_once(db, read, keys: List(String)) -> Bool {
  list.all(keys, fn(key) { runtime.inspect(db, read(key)) == Ok(Some(1)) })
}

fn observed(
  events: process.Subject(runtime.Event),
  n: Int,
  want: Int,
  deadline: Int,
) -> Int {
  case n >= want, process.receive(events, int.max(0, deadline - s.millis())) {
    True, _ -> n + drain(events, 0)
    False, Ok(_) -> observed(events, n + 1, want, deadline)
    False, Error(_) -> n
  }
}

fn drain(events: process.Subject(a), n: Int) -> Int {
  case process.receive(events, 0) {
    Ok(_) -> drain(events, n + 1)
    Error(_) -> n
  }
}

pub fn main() -> Nil {
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  let #(definition, start, read) = reminders.app("adv_observe")
  let assert Ok(_) = runtime.migrate(definition, pool)
  let assert Ok(db) = runtime.open(definition, pool)

  // A slow observer that raises after every event.
  let events = process.new_subject()
  let slow = fn(event: runtime.Event) {
    process.send(events, event)
    process.sleep(20)
    panic as "observer failure"
  }
  let first = submit_batch(db, start, "slow", 60)
  let began = s.millis()
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(db, 5, slow))
    |> supervisor.start
  s.until(fn() { delivered_once(db, read, first) }, 20_000, "slow observer")
  let slow_ms = s.millis() - began
  // The observer runs behind the worker: wait for it to catch up.
  let seen = observed(events, 0, 60, s.millis() + 10_000)
  s.check(seen >= 60, "every delivery was observed")
  s.check(process.is_alive(tree.pid), "raising observer did not stop it")
  process.unlink(tree.pid)
  process.kill(tree.pid)

  // One worker hangs 1.5 s in its observer on every event; a second
  // worker on the same store keeps delivering.
  let hang = fn(_: runtime.Event) { process.sleep(1500) }
  let assert Ok(stuck) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(db, 5, hang))
    |> supervisor.start
  let assert Ok(other) = runtime.start(db, 5)
  let second = submit_batch(db, start, "hang", 60)
  let began = s.millis()
  s.until(
    fn() { delivered_once(db, read, second) },
    20_000,
    "a hung observer held back the other worker",
  )
  let hang_ms = s.millis() - began
  s.check(hang_ms < 1500 * 10, "delivery did not wait for the hung observer")
  let assert Ok(_) = runtime.stop(other.data)
  process.unlink(stuck.pid)
  process.kill(stuck.pid)
  let assert Ok(runtime.Backlog(pending: 0, ..)) = runtime.backlog(db)
  s.check(
    s.scalar(
      admin,
      "SELECT count(*) FROM adv_observe.folio_journal WHERE machine='reminder'",
    )
      == 120,
    "one delivery receipt per item",
  )
  s.check(delivered_once(db, read, list.append(first, second)), "no repeats")
  io.println(
    "Observers: a 20 ms raising observer delivered 60 items once in "
    <> int.to_string(slow_ms)
    <> " ms with "
    <> int.to_string(seen)
    <> " observed events and no restart; with one worker hanging 1.5 s per event a second worker delivered 60 more once in "
    <> int.to_string(hang_ms)
    <> " ms",
  )
}
