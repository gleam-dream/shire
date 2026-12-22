//// This module contains the code to run the sql queries defined in
//// `./src/reservations/orders/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// A row you get from running the `lines` query
/// defined in `./src/reservations/orders/sql/lines.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type LinesRow {
  LinesRow(sku: String, quantity: Int, status: String)
}

/// In the order that `evolve` keeps.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn lines(
  db: pog.Connection,
  order_id: String,
) -> Result(pog.Returned(LinesRow), pog.QueryError) {
  let decoder = {
    use sku <- decode.field(0, decode.string)
    use quantity <- decode.field(1, decode.int)
    use status <- decode.field(2, decode.string)
    decode.success(LinesRow(sku:, quantity:, status:))
  }

  "-- In the order that `evolve` keeps.
SELECT sku, quantity, status
FROM orders.lines WHERE order_id = $1 ORDER BY sku COLLATE \"C\"
"
  |> pog.query
  |> pog.parameter(pog.text(order_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `of_customer` query
/// defined in `./src/reservations/orders/sql/of_customer.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type OfCustomerRow {
  OfCustomerRow(order_id: String)
}

/// What a customer ordered. Take it down before the first `RemoveOrder`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn of_customer(
  db: pog.Connection,
  customer: String,
) -> Result(pog.Returned(OfCustomerRow), pog.QueryError) {
  let decoder = {
    use order_id <- decode.field(0, decode.string)
    decode.success(OfCustomerRow(order_id:))
  }

  "-- What a customer ordered. Take it down before the first `RemoveOrder`.
SELECT order_id FROM orders.orders WHERE customer = $1 ORDER BY order_id
"
  |> pog.query
  |> pog.parameter(pog.text(customer))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `order` query
/// defined in `./src/reservations/orders/sql/order.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type OrderRow {
  OrderRow(customer: String, expires_at: Int, status: String)
}

/// Runs the `order` query
/// defined in `./src/reservations/orders/sql/order.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn order(
  db: pog.Connection,
  order_id: String,
) -> Result(pog.Returned(OrderRow), pog.QueryError) {
  let decoder = {
    use customer <- decode.field(0, decode.string)
    use expires_at <- decode.field(1, decode.int)
    use status <- decode.field(2, decode.string)
    decode.success(OrderRow(customer:, expires_at:, status:))
  }

  "SELECT customer, expires_at, status FROM orders.orders WHERE order_id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(order_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A new line, or the next status of one: nothing else about it changes.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_line(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: Int,
  arg_4: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- A new line, or the next status of one: nothing else about it changes.
INSERT INTO orders.lines (order_id, sku, quantity, status)
VALUES ($1, $2, $3, $4)
ON CONFLICT (order_id, sku) DO UPDATE SET status = excluded.status
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A new order, or the next status of one: nothing else about it changes.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_order(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: Int,
  arg_4: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- A new order, or the next status of one: nothing else about it changes.
INSERT INTO orders.orders (order_id, customer, expires_at, status)
VALUES ($1, $2, $3, $4)
ON CONFLICT (order_id) DO UPDATE SET status = excluded.status
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Delete an order with its lines.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn remove(
  db: pog.Connection,
  order_id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Delete an order with its lines.
WITH lines AS (DELETE FROM orders.lines WHERE order_id = $1)
DELETE FROM orders.orders WHERE order_id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(order_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
