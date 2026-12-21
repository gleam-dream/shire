//// This module contains the code to run the sql queries defined in
//// `./src/billing/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// Runs the `add_invoice` query
/// defined in `./src/billing/sql/add_invoice.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn add_invoice(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO billing.invoices (customer_id, id, title, cents, paid)
VALUES ($1, $2, $3, $4, false)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `balance` query
/// defined in `./src/billing/sql/balance.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type BalanceRow {
  BalanceRow(balance_cents: Int)
}

/// Runs the `balance` query
/// defined in `./src/billing/sql/balance.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn balance(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(BalanceRow), pog.QueryError) {
  let decoder = {
    use balance_cents <- decode.field(0, decode.int)
    decode.success(BalanceRow(balance_cents:))
  }

  "SELECT balance_cents FROM billing.customers WHERE id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `customers` query
/// defined in `./src/billing/sql/customers.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CustomersRow {
  CustomersRow(id: String, balance_cents: Int)
}

/// Every balance, for a reader outside any turn.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn customers(
  db: pog.Connection,
) -> Result(pog.Returned(CustomersRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use balance_cents <- decode.field(1, decode.int)
    decode.success(CustomersRow(id:, balance_cents:))
  }

  "-- Every balance, for a reader outside any turn.
SELECT id, balance_cents FROM billing.customers
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `invoice` query
/// defined in `./src/billing/sql/invoice.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type InvoiceRow {
  InvoiceRow(title: String, cents: Int, paid: Bool)
}

/// Runs the `invoice` query
/// defined in `./src/billing/sql/invoice.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn invoice(
  db: pog.Connection,
  customer_id: String,
  id: String,
) -> Result(pog.Returned(InvoiceRow), pog.QueryError) {
  let decoder = {
    use title <- decode.field(0, decode.string)
    use cents <- decode.field(1, decode.int)
    use paid <- decode.field(2, decode.bool)
    decode.success(InvoiceRow(title:, cents:, paid:))
  }

  "SELECT title, cents, paid FROM billing.invoices
WHERE customer_id = $1 AND id = $2
"
  |> pog.query
  |> pog.parameter(pog.text(customer_id))
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `invoices` query
/// defined in `./src/billing/sql/invoices.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type InvoicesRow {
  InvoicesRow(
    customer_id: String,
    id: String,
    title: String,
    cents: Int,
    paid: Bool,
  )
}

/// Every invoice, for a reader outside any turn.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn invoices(
  db: pog.Connection,
) -> Result(pog.Returned(InvoicesRow), pog.QueryError) {
  let decoder = {
    use customer_id <- decode.field(0, decode.string)
    use id <- decode.field(1, decode.string)
    use title <- decode.field(2, decode.string)
    use cents <- decode.field(3, decode.int)
    use paid <- decode.field(4, decode.bool)
    decode.success(InvoicesRow(customer_id:, id:, title:, cents:, paid:))
  }

  "-- Every invoice, for a reader outside any turn.
SELECT customer_id, id, title, cents, paid FROM billing.invoices
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_balance` query
/// defined in `./src/billing/sql/put_balance.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_balance(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO billing.customers (id, balance_cents) VALUES ($1, $2)
ON CONFLICT (id) DO UPDATE SET balance_cents = excluded.balance_cents
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `retitle_invoice` query
/// defined in `./src/billing/sql/retitle_invoice.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn retitle_invoice(
  db: pog.Connection,
  customer_id: String,
  id: String,
  title: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "UPDATE billing.invoices SET title = $3
WHERE customer_id = $1 AND id = $2
"
  |> pog.query
  |> pog.parameter(pog.text(customer_id))
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.text(title))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `settle_invoice` query
/// defined in `./src/billing/sql/settle_invoice.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn settle_invoice(
  db: pog.Connection,
  customer_id: String,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "UPDATE billing.invoices SET paid = true
WHERE customer_id = $1 AND id = $2
"
  |> pog.query
  |> pog.parameter(pog.text(customer_id))
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `unbalanced` query
/// defined in `./src/billing/sql/unbalanced.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UnbalancedRow {
  UnbalancedRow(id: String)
}

/// The audit of the total: the customers whose balance is not the sum of their
/// open invoices.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn unbalanced(
  db: pog.Connection,
) -> Result(pog.Returned(UnbalancedRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(UnbalancedRow(id:))
  }

  "-- The audit of the total: the customers whose balance is not the sum of their
-- open invoices.
SELECT c.id
FROM billing.customers c
LEFT JOIN billing.invoices i ON i.customer_id = c.id AND NOT i.paid
GROUP BY c.id, c.balance_cents
HAVING c.balance_cents <> coalesce(sum(i.cents), 0)
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}
