//// This module contains the code to run the sql queries defined in
//// `./src/reservations/inventory/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// A row you get from running the `audit` query
/// defined in `./src/reservations/inventory/sql/audit.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type AuditRow {
  AuditRow(sku: String, taken: Int, held: Int)
}

/// The SKUs whose counter is not the sum of their holds: always none. It is
/// one statement, so it sees one moment and may run beside the turns.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn audit(
  db: pog.Connection,
) -> Result(pog.Returned(AuditRow), pog.QueryError) {
  let decoder = {
    use sku <- decode.field(0, decode.string)
    use taken <- decode.field(1, decode.int)
    use held <- decode.field(2, decode.int)
    decode.success(AuditRow(sku:, taken:, held:))
  }

  "-- The SKUs whose counter is not the sum of their holds: always none. It is
-- one statement, so it sees one moment and may run beside the turns.
SELECT s.sku, s.taken, coalesce(sum(h.quantity), 0)::bigint AS \"held!\"
FROM inventory.skus s
LEFT JOIN inventory.holds h
  ON h.sku = s.sku AND h.status IN ('held', 'confirmed')
GROUP BY s.sku
HAVING s.taken <> coalesce(sum(h.quantity), 0)
ORDER BY s.sku
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `confirmed` query
/// defined in `./src/reservations/inventory/sql/confirmed.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ConfirmedRow {
  ConfirmedRow(quantity: Int)
}

/// What the confirmed holds of one SKU take. Only a stock change asks.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn confirmed(
  db: pog.Connection,
  sku: String,
) -> Result(pog.Returned(ConfirmedRow), pog.QueryError) {
  let decoder = {
    use quantity <- decode.field(0, decode.int)
    decode.success(ConfirmedRow(quantity:))
  }

  "-- What the confirmed holds of one SKU take. Only a stock change asks.
SELECT coalesce(sum(quantity), 0)::bigint AS \"quantity!\"
FROM inventory.holds WHERE sku = $1 AND status = 'confirmed'
"
  |> pog.query
  |> pog.parameter(pog.text(sku))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `hold` query
/// defined in `./src/reservations/inventory/sql/hold.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type HoldRow {
  HoldRow(quantity: Int, expires_at: Int, status: String)
}

/// Runs the `hold` query
/// defined in `./src/reservations/inventory/sql/hold.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn hold(
  db: pog.Connection,
  sku: String,
  hold_id: String,
) -> Result(pog.Returned(HoldRow), pog.QueryError) {
  let decoder = {
    use quantity <- decode.field(0, decode.int)
    use expires_at <- decode.field(1, decode.int)
    use status <- decode.field(2, decode.string)
    decode.success(HoldRow(quantity:, expires_at:, status:))
  }

  "SELECT quantity, expires_at, status
FROM inventory.holds WHERE sku = $1 AND hold_id = $2
"
  |> pog.query
  |> pog.parameter(pog.text(sku))
  |> pog.parameter(pog.text(hold_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `holds` query
/// defined in `./src/reservations/inventory/sql/holds.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type HoldsRow {
  HoldsRow(hold_id: String, quantity: Int, expires_at: Int, status: String)
}

/// Runs the `holds` query
/// defined in `./src/reservations/inventory/sql/holds.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn holds(
  db: pog.Connection,
  sku: String,
) -> Result(pog.Returned(HoldsRow), pog.QueryError) {
  let decoder = {
    use hold_id <- decode.field(0, decode.string)
    use quantity <- decode.field(1, decode.int)
    use expires_at <- decode.field(2, decode.int)
    use status <- decode.field(3, decode.string)
    decode.success(HoldsRow(hold_id:, quantity:, expires_at:, status:))
  }

  "SELECT hold_id, quantity, expires_at, status
FROM inventory.holds WHERE sku = $1
"
  |> pog.query
  |> pog.parameter(pog.text(sku))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A new hold, or the next status of one: nothing else about it changes.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_hold(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: Int,
  arg_4: Int,
  arg_5: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- A new hold, or the next status of one: nothing else about it changes.
INSERT INTO inventory.holds (sku, hold_id, quantity, expires_at, status)
VALUES ($1, $2, $3, $4, $5)
ON CONFLICT (sku, hold_id) DO UPDATE SET status = excluded.status
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_stock` query
/// defined in `./src/reservations/inventory/sql/put_stock.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_stock(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO inventory.skus (sku, stock) VALUES ($1, $2)
ON CONFLICT (sku) DO UPDATE SET stock = excluded.stock
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `remove_hold` query
/// defined in `./src/reservations/inventory/sql/remove_hold.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn remove_hold(
  db: pog.Connection,
  sku: String,
  hold_id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "DELETE FROM inventory.holds WHERE sku = $1 AND hold_id = $2
"
  |> pog.query
  |> pog.parameter(pog.text(sku))
  |> pog.parameter(pog.text(hold_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `shelf` query
/// defined in `./src/reservations/inventory/sql/shelf.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ShelfRow {
  ShelfRow(stock: Int, taken: Int)
}

/// One SKU's stock, and what its holds take of it.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn shelf(
  db: pog.Connection,
  sku: String,
) -> Result(pog.Returned(ShelfRow), pog.QueryError) {
  let decoder = {
    use stock <- decode.field(0, decode.int)
    use taken <- decode.field(1, decode.int)
    decode.success(ShelfRow(stock:, taken:))
  }

  "-- One SKU's stock, and what its holds take of it.
SELECT stock, taken FROM inventory.skus WHERE sku = $1
"
  |> pog.query
  |> pog.parameter(pog.text(sku))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Goods that leave with a confirmed hold: they are neither taken nor in stock.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn ship(
  db: pog.Connection,
  sku: String,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Goods that leave with a confirmed hold: they are neither taken nor in stock.
UPDATE inventory.skus SET taken = taken - $2, stock = stock - $2 WHERE sku = $1
"
  |> pog.query
  |> pog.parameter(pog.text(sku))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Move the counter by what a hold takes, or gives back when negative.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn take(
  db: pog.Connection,
  sku: String,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Move the counter by what a hold takes, or gives back when negative.
UPDATE inventory.skus SET taken = taken + $2 WHERE sku = $1
"
  |> pog.query
  |> pog.parameter(pog.text(sku))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
