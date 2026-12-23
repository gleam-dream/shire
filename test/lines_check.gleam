//// A state of many rows on PostgreSQL, run by `postgres_check`: the memory
//// scenario with matching audits, the rows a save leaves alone, and
//// concurrent inserts of absent rows that only reading the whole order keeps
//// within its capacity.

import folio/runtime.{Accepted, Refused}
import gleam/bit_array
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import installed
import lines
import pog
import race
import timing

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  installed.new(pool, "shop", 1, lines.tables)
  let app = lines.new(lines.postgres())
  let store = installed.open(app.definition, pool)
  let pg =
    lines.scenario(store, app, fn(_) {
      let assert Ok(found) = lines.select(pog.named_connection(pool), "o")
      found.rows
    })
  let twin = lines.new(lines.memory())
  let mem =
    lines.scenario(runtime.memory(twin.definition, dict.new()), twin, fn(s) {
      dict.get(runtime.data(s), "o") |> result.unwrap([])
    })
  list.each(lines.recorded, fn(id) {
    // PostgreSQL stamps its own time; everything else matches memory.
    let assert True =
      timing.untimed(runtime.audit(pg, id))
      == timing.untimed(runtime.audit(mem, id))
      as id
  })
  // The second turn named é with the quantity it had. That row is still the
  // version the first turn wrote: only b and d are of the second.
  let assert 2 =
    installed.number(
      pool,
      "SELECT count(DISTINCT xmin::text) FROM shop.lines WHERE order_id = 'o'",
    )
  let assert 1 =
    installed.number(
      pool,
      "SELECT count(*) FROM shop.lines WHERE order_id = 'o' AND xmin::text <> (SELECT xmin::text FROM shop.lines WHERE order_id = 'o' AND sku = 'b')",
    )
  io.println(
    "postgres: a state of many rows was changed, extended and cut row by row, one row left untouched; named-twice and unstorable rows were refused; audits matched memory and replayed",
  )

  // An older release accepted such a command and may have left it pending. It
  // is still read and run; here the order is full before anything is written.
  let part = fn(s) {
    bit_array.base64_url_encode(bit_array.from_string(s), False)
  }
  let change = fn(sku) { part(part(sku) <> "." <> part("some.1")) <> "." }
  installed.execute(
    pool,
    "INSERT INTO shop.folio_pending (id, due, machine, command, depth) VALUES ('old', 0, 'edit', '"
      <> part("o")
      <> "."
      <> part(change("x\u{0000}") <> change("y"))
      <> "', 0)",
  )
  let assert Ok([ticket]) = runtime.ready(pg, 1)
  let assert Ok(#(_, runtime.Recorded("edit", Refused("full")))) =
    runtime.deliver(pg, ticket)

  let orders = 20
  let adds = 6
  let outcomes =
    race.together({
      use order <- list.flat_map(race.upto(orders))
      use sku <- list.map(race.upto(adds))
      let order = "race" <> int.to_string(order)
      let sku = "sku" <> int.to_string(sku)
      fn() {
        use <- race.settled
        runtime.submit(store, order <> "-" <> sku, app.add, #(order, sku))
      }
    })
    |> list.map(fn(answer) {
      let assert Ok(#(_, outcome)) = answer
      outcome
    })
  // Each order answered 1, 2 and 3, the lines it had after each add.
  let accepted =
    list.map(race.upto(lines.capacity), fn(n) {
      list.count(outcomes, fn(o) { o == Accepted(n) })
    })
  let refused = list.count(outcomes, fn(o) { o == Refused("full") })
  let over =
    installed.number(
      pool,
      "SELECT count(*) FROM (SELECT FROM shop.lines GROUP BY order_id HAVING count(*) > "
        <> int.to_string(lines.capacity)
        <> ") o",
    )
  io.println(
    "postgres: "
    <> int.to_string(orders)
    <> " orders of capacity "
    <> int.to_string(lines.capacity)
    <> ", "
    <> int.to_string(adds)
    <> " concurrent adds of new lines each -> accepted="
    <> int.to_string(int.sum(accepted))
    <> " refused="
    <> int.to_string(refused)
    <> " over_capacity="
    <> int.to_string(over),
  )
  let assert True =
    accepted == list.repeat(orders, lines.capacity)
    && refused == orders * { adds - lines.capacity }
    && over == 0
    as string.inspect(#(accepted, refused, over))
  Nil
}
