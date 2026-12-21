//// What both entry points assert about durable state, however they read it.

import gleam/dict
import gleam/list
import gleam/option.{type Option, Some}
import gleam/string
import reservations/inventory.{type Hold, type Sku}
import reservations/orders.{type LineStatus, type Order, type View}

/// Stock, confirmed and held for a SKU, asserting the stock rule.
pub fn within_stock(sku: Option(Sku)) -> #(Int, Int, Int) {
  let assert Some(sku) = sku
  let used = inventory.usage(sku.holds)
  let assert Ok(_) = inventory.admit(sku.stock, used.taken, 0)
    as { "oversubscribed: " <> string.inspect(#(sku.stock, used)) }
  #(sku.stock, used.confirmed, used.taken - used.confirmed)
}

pub fn hold(sku: Option(Sku), id: String) -> Option(Hold) {
  use sku <- option.then(sku)
  dict.get(sku.holds, id) |> option.from_result
}

pub fn line(view: View, sku: String) -> LineStatus {
  let assert Ok(line) = list.key_find(view.lines, sku) as sku
  line.status
}

pub fn order(view: View) -> Order {
  let assert Some(order) = view.order
  order
}
