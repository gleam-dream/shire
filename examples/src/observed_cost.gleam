//// What an observer costs turns and deliveries, whatever its handler does.
//// The stores take turns in one process, one call each per round, so the
//// machine's load falls on all of them. The control runs the slow handler
//// where the call runs, as an observer without a process of its own would.
//// Run on a disposable cluster: `scripts/bench observed_cost`.

import adversity_support as s
import check
import folio/port.{type Postgres}
import folio/runtime.{type Store}
import folio/telemetry
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import gleam/time/duration
import installed
import pog
import reminders

@external(erlang, "check_ffi", "micros")
fn micros() -> Int

const rounds = 400

/// Due items that a worker delivers at once.
const batch = 400

type Listener {
  Listener(label: String, store: Store(Postgres), after: fn() -> Nil)
}

type Cost {
  Cost(turn: Int, delivery: Int, worker: Int, quickest: Int)
}

pub fn main() -> Nil {
  let pool = check.connect()
  let assert Ok(app) = reminders.new(reminders.postgres())
  let plain = installed.open(app.program, pool)
  let nothing = fn() { Nil }
  let by = fn(label, handle) {
    Listener(label, observed(plain, handle), nothing)
  }
  let slow = fn(_) { process.sleep(5) }
  let listeners = [
    Listener("nobody listens", plain, nothing),
    Listener("nobody listens, again", plain, nothing),
    by("a handler that does nothing", fn(_) { Nil }),
    by("one that raises", fn(_) { panic as "handler" }),
    by("one that takes 5 ms, always behind", slow),
    by("one that hangs", fn(_) { process.sleep_forever() }),
    by("one that computes without end", fn(_) { spin() }),
    Listener(
      "no process under the name",
      runtime.observed(plain, by: process.new_name("nobody")),
      nothing,
    ),
    Listener("CONTROL: 5 ms in the caller", plain, fn() {
      slow(telemetry.Dropped(0))
    }),
  ]
  let one = fn(listener: Listener, id) {
    let from = micros()
    let assert Ok(_) = runtime.submit(listener.store, id, app.start, id)
    listener.after()
    let turned = micros()
    let assert Ok([ticket]) = due(plain)
    let ready = micros()
    let assert Ok(_) = runtime.deliver(listener.store, ticket)
    listener.after()
    #(turned - from, micros() - ready)
  }
  let assert [quiet, ..] = listeners
  s.repeat(200, fn(i) { one(quiet, "warm" <> int.to_string(i)) })
  let single =
    s.repeat(rounds, fn(i) {
      list.index_map(listeners, fn(listener, n) {
        one(listener, int.to_string(i) <> "-" <> int.to_string(n))
      })
    })
    |> list.transpose
  let worker =
    s.repeat(3, fn(i) {
      use listener, n <- list.index_map(listeners)
      let prefix = "batch" <> int.to_string(i) <> "-" <> int.to_string(n) <> "-"
      drained(pool, app, plain, listener, prefix)
    })
    |> list.transpose
  let costs =
    list.map2(single, worker, fn(times, worker) {
      Cost(
        percentile(list.map(times, fn(t) { t.0 }), 50),
        percentile(list.map(times, fn(t) { t.1 }), 50),
        percentile(worker, 50),
        percentile(worker, 0),
      )
    })
  list.map2(listeners, costs, fn(listener, cost) {
    io.println(
      string.pad_end(listener.label, 36, " ")
      <> "turn "
      <> int.to_string(cost.turn)
      <> "  delivery "
      <> int.to_string(cost.delivery)
      <> "  a worker's item "
      <> int.to_string(cost.worker)
      <> " us",
    )
  })
  let assert [base, ..others] = costs
  let near = fn(cost: Cost) {
    cost.turn < base.turn * 3 / 2 && cost.delivery < base.delivery * 3 / 2
  }
  let assert Ok(control) = list.last(others)
  let assert True = list.all(list.take(others, 7), near)
  let assert False = near(control)
  // A worker's items are few, so only a delay for each of them shows. It would
  // be in the quickest batch too, and a busy machine is not in all of them.
  let assert True =
    list.all(list.take(others, 7), fn(cost) { cost.quickest < base.worker * 3 })
  Nil
}

fn spin() -> Nil {
  spin()
}

fn observed(store, handle) -> Store(Postgres) {
  let name = process.new_name("cost_observer")
  let assert Ok(_) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(telemetry.observer(name, handle))
    |> supervisor.start
  runtime.observed(store, by: name)
}

/// The one item that the last submission left, once it is due.
fn due(store: Store(Postgres)) -> Result(List(runtime.Ticket), a) {
  let assert Ok(found) = runtime.ready(store, 2)
  case found {
    [] -> {
      process.sleep(1)
      due(store)
    }
    _ -> Ok(found)
  }
}

/// How long a worker takes for an item of a full batch, in microseconds.
fn drained(
  pool: process.Name(pog.Message),
  app: reminders.Reminders(Postgres),
  plain: Store(Postgres),
  listener: Listener,
  prefix: String,
) -> Int {
  let ids = s.repeat(batch, fn(i) { prefix <> int.to_string(i) })
  list.each(ids, fn(id) {
    let assert Ok(_) = runtime.submit(plain, id, app.start, id)
  })
  process.sleep(20)
  let from = micros()
  let assert Ok(worker) =
    runtime.start(listener.store, duration.milliseconds(1))
  let empty = fn() {
    let assert Ok(backlog) = runtime.backlog(plain)
    backlog.pending == 0
  }
  s.until(empty, 60_000, listener.label)
  let took = micros() - from
  let assert Ok(Nil) = runtime.stop(worker.data)
  let assert True =
    list.all(ids, fn(id) { reminders.reminded(pool, id) == Some(1) })
  took / batch
}

fn percentile(values: List(Int), pct: Int) -> Int {
  list.sort(values, int.compare)
  |> list.drop(list.length(values) * pct / 100)
  |> list.first
  |> result.unwrap(0)
}
