//// The poller delivers a page in concurrent lanes, one per workflow
//// instance. Each instance must still see its own work in due order: an item
//// that arrives after a later one is refused and recorded. The one exception
//// is what DESIGN.md states: a later item can overtake one that was
//// postponed, as every item is that finds the database busy.

import check
import folio/codec
import folio/context
import folio/port
import folio/runtime
import folio/telemetry
import folio/workflow
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import installed
import lanes/sql
import pog

const instances = 12

const items = 40

@external(erlang, "delivery_isolation_ffi", "stop")
fn stop_tree(pid: process.Pid) -> Nil

fn upto(n: Int) -> List(Int) {
  list.index_map(list.repeat(Nil, n), fn(_, i) { i + 1 })
}

fn drained(store: runtime.Store(port.Postgres), attempts: Int) -> Nil {
  let assert Ok(runtime.Backlog(pending: pending, ..)) = runtime.backlog(store)
  case pending, attempts {
    0, _ -> Nil
    _, 0 -> panic as "backlog did not drain"
    _, _ -> {
      process.sleep(50)
      drained(store, attempts - 1)
    }
  }
}

fn all_due(store: runtime.Store(port.Postgres), count: Int, attempts: Int) {
  let assert Ok(runtime.Backlog(due: ready, ..)) = runtime.backlog(store)
  case ready >= count, attempts {
    True, _ -> Nil
    _, 0 -> panic as "seeded items did not become due"
    _, _ -> {
      process.sleep(5)
      all_due(store, count, attempts - 1)
    }
  }
}

/// The state is the number the instance logged last, 0 before the first.
fn logged() -> port.Port(port.Postgres, #(String, Int), Int, Nil, Int) {
  port.postgres(
    load: fn(db, c: #(String, Int)) {
      use row <- result.map(port.optional(db, sql.last(_, c.0)))
      case row {
        Some(row) -> #(row.last, Nil)
        None -> #(0, Nil)
      }
    },
    save: fn(db, s) {
      port.wrote(db, sql.put_last(_, s.command.0, s.after), rows: 1)
    },
  )
}

pub fn main() {
  let admin = check.connect()
  let pool = pog.named_connection(admin)
  let ctx = context.rooted("lanes", codec.text) |> context.revision(1)
  let #(ctx, log) =
    workflow.at(
      ctx,
      "log",
      key: fn(c: #(String, Int)) { c.0 },
      command: item(),
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, seed) =
    workflow.at(
      ctx,
      "seed",
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, turns) = {
    use ctx, i <- list.map_fold(upto(items), ctx)
    workflow.deadline(ctx, "item" <> int.to_string(i), of: seed, to: log)
  }
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        log,
        logged(),
        decide: fn(previous, _, c: #(String, Int), _) {
          case c.1 == previous + 1 {
            True -> workflow.Accept(Nil, c.1)
            False -> workflow.Refuse("out of order")
          }
        },
        evolve: fn(_, n) { n },
        react: fn(_, _) { [] },
      ),
    )
    |> context.workflow(workflow.define(
      seed,
      port.none(),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      // Arm the items in reverse so insertion order differs from due order.
      react: fn(s, now) {
        list.index_map(turns, fn(turn, i) {
          workflow.arm(
            turn,
            #(s.command, i + 1),
            due: timestamp.add(now, duration.milliseconds(i + 1)),
          )
        })
        |> list.reverse
      },
    ))
    |> context.build
  let store = runtime.checked(installed.open(definition, admin))
  list.each(upto(instances), fn(n) {
    let k = "k" <> int.to_string(n)
    let assert Ok(#(_, runtime.Accepted(Nil))) =
      runtime.submit(store, "seed-" <> k, seed, k)
  })
  // Every item is due within 40 ms of its seed turn. Start the worker once
  // all are due, so its pages hold many lanes at once.
  all_due(store, instances * items, 400)
  let assert Ok(pog.Returned(rows: queued, ..)) = sql.queued(pool)
  let queued =
    dict.from_list(list.map(queued, fn(q) { #(q.id, read(q.command)) }))
  let events = process.new_subject()
  let assert Ok(worker) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(
      installed.observed(store, process.send(events, _)),
      duration.milliseconds(5),
    ))
    |> supervisor.start
  drained(store, 400)
  stop_tree(worker.pid)
  let delayed =
    list.filter_map(received(events, []), fn(event) {
      case event {
        telemetry.Called(call: telemetry.Deliver(work:, ..), ending:, ..) ->
          case ending {
            telemetry.Accepted | telemetry.Refused | telemetry.Repeated ->
              Error(Nil)
            _ -> dict.get(queued, work)
          }
        telemetry.Called(ending: telemetry.Done, ..)
        | telemetry.WorkerStarted(_) -> Error(Nil)
        _ -> panic as string.inspect(event)
      }
    })
  let assert Ok(pog.Returned(rows: refused, ..)) = sql.refused(pool)
  list.each(refused, fn(r) {
    let #(instance, n) = read(r.command)
    let assert True = list.any(delayed, fn(d) { d.0 == instance && d.1 < n })
      as r.command
  })
  let steady =
    upto(instances)
    |> list.map(fn(n) { "k" <> int.to_string(n) })
    |> list.filter(fn(k) { !list.any(delayed, fn(d) { d.0 == k }) })
  let assert True = steady != [] as "every instance had an item postponed"
  list.each(steady, fn(k) {
    let assert Ok(pog.Returned(rows: [final], ..)) = sql.last(pool, k)
    let assert True = final.last == items as k
  })
  io.println(
    "Concurrent lanes delivered "
    <> int.to_string(instances * items)
    <> " items, each instance in due order; "
    <> int.to_string(list.length(delayed))
    <> " were postponed and "
    <> int.to_string(list.length(refused))
    <> " overtook one of them",
  )
}

/// An instance and a number.
fn item() -> codec.Codec(#(String, Int)) {
  codec.pair(codec.text, codec.integer)
}

fn read(command: String) -> #(String, Int) {
  let assert Ok(item) = codec.decode(item(), command)
  item
}

fn received(
  events: process.Subject(telemetry.Event),
  all: List(telemetry.Event),
) -> List(telemetry.Event) {
  case process.receive(events, 0) {
    Ok(event) -> received(events, [event, ..all])
    Error(Nil) -> all
  }
}
