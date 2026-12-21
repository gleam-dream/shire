//// The poller delivers a page in concurrent lanes, one per workflow
//// instance. Each instance must still see its own work strictly in due
//// order: an item that arrives after a later one is refused and recorded.

import check
import folio/codec
import folio/context
import folio/port
import folio/runtime
import folio/workflow
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import installed
import lanes/sql
import pog
import stateless

const instances = 12

const items = 40

fn upto(n: Int) -> List(Int) {
  list.index_map(list.repeat(Nil, n), fn(_, i) { i + 1 })
}

fn scalar(pool: pog.Connection, statement: String) -> Int {
  let assert Ok(pog.Returned(_, [n])) =
    pog.query(statement)
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(pool)
  n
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
      use row <- result.map(port.optional(sql.last(db, c.0)))
      case row {
        Some(row) -> #(row.last, Nil)
        None -> #(0, Nil)
      }
    },
    save: fn(db, s) {
      use last <- result.try(port.bigint(s.after))
      port.wrote(sql.put_last(db, s.command.0, last), rows: 1)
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
      command: codec.pair(codec.text, codec.integer),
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
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.workflow(workflow.define(
      seed,
      stateless.postgres(),
      decide: fn(_, _, k, _) { workflow.Accept(Nil, k) },
      evolve: fn(_, _) { Nil },
      // Arm the items in reverse so insertion order differs from due order.
      react: fn(_, k, now) {
        list.reverse(upto(items))
        |> list.map(fn(i) {
          workflow.arm(
            log,
            #(k, i),
            slot: "item" <> int.to_string(i),
            due: now + i,
          )
        })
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
  let assert Ok(runner) = runtime.start(store, 5)
  drained(store, 400)
  let assert Ok(Nil) = runtime.stop(runner.data)
  list.each(upto(instances), fn(n) {
    let k = "k" <> int.to_string(n)
    let assert Ok(pog.Returned(rows: [final], ..)) = sql.last(pool, k)
    let assert True = final.last == items
  })
  let assert 0 =
    scalar(
      pool,
      "SELECT count(*) FROM lanes.folio_journal WHERE machine='log' AND result<>'ok'",
    )
  io.println(
    "Concurrent lanes delivered "
    <> int.to_string(instances * items)
    <> " items with every instance in strict due order",
  )
}
