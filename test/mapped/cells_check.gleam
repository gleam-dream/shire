//// Writable child sets on PostgreSQL, run by `postgres_check`: the memory
//// scenario with matching audits and replays, and concurrent inserts of
//// absent keys that only the group read keeps within an order's capacity.

import folio/data
import folio/error
import folio/port
import folio/runtime
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import mapped/installed
import mapped/order_lines.{type Lines}
import pog
import timing

fn redeliver(work: fn() -> Result(a, error.Fault)) -> Result(a, error.Fault) {
  case work() {
    Error(error.Busy) -> {
      process.sleep(1 + int.random(5))
      redeliver(work)
    }
    other -> other
  }
}

fn upto(n: Int) -> List(Int) {
  int.range(from: n, to: 0, with: [], run: fn(acc, i) { [i, ..acc] })
}

/// Every order gets `adds` concurrent adds of distinct new lines, each a
/// different workflow instance. Returns accepted and refused counts and
/// the orders left above capacity.
fn race(
  store: runtime.Store(port.Postgres),
  app: Lines(mode),
  orders: Int,
  adds: Int,
) -> #(Int, Int, Int) {
  let names = list.map(upto(orders), fn(i) { "race" <> int.to_string(i) })
  let replies =
    list.flat_map(names, fn(order) {
      list.map(upto(adds), fn(i) {
        let sku = "sku" <> int.to_string(i)
        let reply = process.new_subject()
        let ready = process.new_subject()
        process.spawn(fn() {
          let start = process.new_subject()
          process.send(ready, start)
          let assert Ok(Nil) = process.receive(start, 60_000)
          process.send(
            reply,
            redeliver(fn() {
              runtime.submit(store, order <> "-" <> sku, app.add, #(order, sku))
            }),
          )
        })
        let assert Ok(start) = process.receive(ready, 60_000)
        #(start, reply)
      })
    })
  list.each(replies, fn(pair) { process.send(pair.0, Nil) })
  let outcomes =
    list.map(replies, fn(pair) {
      let assert Ok(Ok(#(_, outcome))) = process.receive(pair.1, 120_000)
      outcome
    })
  let accepted =
    list.count(outcomes, fn(o) {
      case o {
        runtime.Accepted(_) -> True
        _ -> False
      }
    })
  let refused = list.count(outcomes, fn(o) { o == runtime.Refused("full") })
  let over =
    list.count(names, fn(order) {
      let assert Ok(rows) =
        runtime.inspect(store, data.all(data.within(app.lines, order)))
      list.length(rows) > order_lines.capacity
    })
  #(accepted, refused, over)
}

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  let assert Ok(app) = order_lines.new("shop")
  let assert Ok(store) = installed.store(app.definition, pool)
  let pg = order_lines.scenario(store, app)
  let assert Ok(twin) = order_lines.new("shop")
  let mem = order_lines.scenario(runtime.memory(twin.definition, Nil), twin)
  list.each(order_lines.audited, fn(id) {
    // PostgreSQL stamps its own time; everything else matches memory.
    let assert True =
      timing.untimed(runtime.audit(pg, id))
      == timing.untimed(runtime.audit(mem, id))
      as id
    let assert Ok(runtime.Reproduced) = runtime.replay(pg, id)
  })
  io.println(
    "postgres: child cells changed, added and deleted lines, left one untouched, refused duplicate and invalid writes; audits matched memory and replayed",
  )
  let orders = 20
  let adds = 6
  let #(accepted, refused, over) = race(store, app, orders, adds)
  io.println(
    "postgres: "
    <> int.to_string(orders)
    <> " orders of capacity "
    <> int.to_string(order_lines.capacity)
    <> ", "
    <> int.to_string(adds)
    <> " concurrent adds of new lines each -> accepted="
    <> int.to_string(accepted)
    <> " refused="
    <> int.to_string(refused)
    <> " over_capacity="
    <> int.to_string(over),
  )
  let assert True =
    accepted == orders * order_lines.capacity
    && refused == orders * { adds - order_lines.capacity }
    && over == 0
    as string.inspect(#(accepted, refused, over))
  Nil
}
