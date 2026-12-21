//// The poller delivers a page in concurrent lanes, one per workflow
//// instance. Each instance must still see its own work strictly in due
//// order: an item that arrives after a later one is refused and recorded.

import check
import folio/codec
import folio/context
import folio/data
import folio/port
import folio/runtime
import folio/storage
import folio/workflow
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option
import pog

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

pub fn main() {
  let admin = check.connect()
  let pool = pog.named_connection(admin)
  let ctx = context.rooted("lanes", codec.text)
  let #(ctx, last) = storage.table(ctx, "last", codec.text, codec.integer)
  let #(ctx, seeded) = storage.table(ctx, "seeded", codec.text, codec.boolean)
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
        storage.value(last, fn(c: #(String, Int)) { c.0 }, 0),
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
      storage.value(seeded, fn(k) { k }, False),
      decide: fn(_, _, k, _) { workflow.Accept(Nil, k) },
      evolve: fn(_, _) { True },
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
  let assert Ok(Nil) = runtime.migrate(definition, admin)
  let assert Ok(store) = runtime.open(definition, admin)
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
    let assert Ok(option.Some(final)) =
      runtime.inspect(store, data.reader(last)(k))
    let assert True = final == items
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
