//// Reads used by both entry points to assert durable state.

import folio/runtime.{type Store}
import gleam/list
import gleam/option.{type Option, Some}
import gleam/string
import reservations/inventory.{type Hold, type Inventory}
import reservations/orders.{type LineStatus, type Order, type Orders}

/// Stock, confirmed and held for a SKU, asserting the stock rule.
pub fn within_stock(
  store: Store(m),
  inv: Inventory(mode),
  sku: String,
) -> #(Int, Int, Int) {
  let assert Ok(Some(level)) = runtime.inspect(store, inv.sku(sku))
  let assert Ok(rows) = runtime.inspect(store, inv.holds(sku))
  let used = inventory.usage(list.map(rows, fn(r) { r.1 }))
  let assert Ok(_) = inventory.admit(level.stock, used, 0)
    as { sku <> " oversubscribed: " <> string.inspect(#(level, used)) }
  #(level.stock, used.confirmed, used.held)
}

pub fn hold(
  store: Store(m),
  inv: Inventory(mode),
  sku: String,
  id: String,
) -> Option(Hold) {
  let assert Ok(rows) = runtime.inspect(store, inv.holds(sku))
  option.from_result(list.key_find(rows, id))
}

pub fn holds(
  store: Store(m),
  inv: Inventory(mode),
  sku: String,
) -> List(#(String, Hold)) {
  let assert Ok(rows) = runtime.inspect(store, inv.holds(sku))
  rows
}

pub fn line(
  store: Store(m),
  ord: Orders(mode),
  order: String,
  sku: String,
) -> LineStatus {
  let assert Ok(rows) = runtime.inspect(store, ord.lines(order))
  let assert Ok(l) = list.key_find(rows, sku) as { order <> "/" <> sku }
  l.status
}

pub fn order(store: Store(m), ord: Orders(mode), id: String) -> Order {
  let assert Ok(Some(o)) = runtime.inspect(store, ord.read(id)) as id
  o
}
