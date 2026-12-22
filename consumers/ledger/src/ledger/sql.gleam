//// This module contains the code to run the sql queries defined in
//// `./src/ledger/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// A row you get from running the `account` query
/// defined in `./src/ledger/sql/account.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type AccountRow {
  AccountRow(limit_cents: Int, credit_cents: Int)
}

/// An account alone, for a decision that no open total can change.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn account(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(AccountRow), pog.QueryError) {
  let decoder = {
    use limit_cents <- decode.field(0, decode.int)
    use credit_cents <- decode.field(1, decode.int)
    decode.success(AccountRow(limit_cents:, credit_cents:))
  }

  "-- An account alone, for a decision that no open total can change.
SELECT limit_cents, credit_cents
FROM ledger.accounts
WHERE id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Record a payment.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn add_payment(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: Int,
  arg_5: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Record a payment.
INSERT INTO ledger.payments
  (account_id, id, invoice_id, amount_cents, applied_cents)
VALUES ($1, $2, $3, $4, $5)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.parameter(pog.int(arg_5))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Delete an account with its settled history.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn close(
  db: pog.Connection,
  account_id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Delete an account with its settled history.
WITH payments AS (
  DELETE FROM ledger.payments WHERE account_id = $1
), invoices AS (
  DELETE FROM ledger.invoices WHERE account_id = $1
)
DELETE FROM ledger.accounts WHERE id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(account_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `invoice` query
/// defined in `./src/ledger/sql/invoice.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type InvoiceRow {
  InvoiceRow(
    amount_cents: Int,
    paid_cents: Int,
    due_at: Int,
    status: InvoiceStatus,
    stage: CollectionStage,
  )
}

/// One invoice.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn invoice(
  db: pog.Connection,
  account_id: String,
  id: String,
) -> Result(pog.Returned(InvoiceRow), pog.QueryError) {
  let decoder = {
    use amount_cents <- decode.field(0, decode.int)
    use paid_cents <- decode.field(1, decode.int)
    use due_at <- decode.field(2, decode.int)
    use status <- decode.field(3, invoice_status_decoder())
    use stage <- decode.field(4, collection_stage_decoder())
    decode.success(InvoiceRow(
      amount_cents:,
      paid_cents:,
      due_at:,
      status:,
      stage:,
    ))
  }

  "-- One invoice.
SELECT amount_cents, paid_cents, due_at, status, stage
FROM ledger.invoices
WHERE account_id = $1 AND id = $2
"
  |> pog.query
  |> pog.parameter(pog.text(account_id))
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `invoices` query
/// defined in `./src/ledger/sql/invoices.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type InvoicesRow {
  InvoicesRow(
    id: String,
    amount_cents: Int,
    paid_cents: Int,
    due_at: Int,
    status: InvoiceStatus,
    stage: CollectionStage,
  )
}

/// Every invoice of an account.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn invoices(
  db: pog.Connection,
  account_id: String,
) -> Result(pog.Returned(InvoicesRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use amount_cents <- decode.field(1, decode.int)
    use paid_cents <- decode.field(2, decode.int)
    use due_at <- decode.field(3, decode.int)
    use status <- decode.field(4, invoice_status_decoder())
    use stage <- decode.field(5, collection_stage_decoder())
    decode.success(InvoicesRow(
      id:,
      amount_cents:,
      paid_cents:,
      due_at:,
      status:,
      stage:,
    ))
  }

  "-- Every invoice of an account.
SELECT id, amount_cents, paid_cents, due_at, status, stage
FROM ledger.invoices
WHERE account_id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(account_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `over_limit` query
/// defined in `./src/ledger/sql/over_limit.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type OverLimitRow {
  OverLimitRow(id: String, limit_cents: Int, open_cents: Int)
}

/// The audit to schedule: every account that owes more than its limit.
/// A row means that some writer did not load the open total. It takes no
/// parameter and writes nothing, so psql can run this file as it is.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn over_limit(
  db: pog.Connection,
) -> Result(pog.Returned(OverLimitRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use limit_cents <- decode.field(1, decode.int)
    use open_cents <- decode.field(2, decode.int)
    decode.success(OverLimitRow(id:, limit_cents:, open_cents:))
  }

  "-- The audit to schedule: every account that owes more than its limit.
-- A row means that some writer did not load the open total. It takes no
-- parameter and writes nothing, so psql can run this file as it is.
SELECT
  accounts.id,
  accounts.limit_cents,
  sum(invoices.amount_cents - invoices.paid_cents)::bigint AS \"open_cents!\"
FROM ledger.accounts
JOIN ledger.invoices ON invoices.account_id = accounts.id
WHERE invoices.status = 'open'
GROUP BY accounts.id
HAVING sum(invoices.amount_cents - invoices.paid_cents) > accounts.limit_cents
ORDER BY accounts.id
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `payment_exists` query
/// defined in `./src/ledger/sql/payment_exists.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type PaymentExistsRow {
  PaymentExistsRow(found: Bool)
}

/// Whether an account's payment is recorded.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn payment_exists(
  db: pog.Connection,
  account_id: String,
  id: String,
) -> Result(pog.Returned(PaymentExistsRow), pog.QueryError) {
  let decoder = {
    use found <- decode.field(0, decode.bool)
    decode.success(PaymentExistsRow(found:))
  }

  "-- Whether an account's payment is recorded.
SELECT EXISTS (
  SELECT FROM ledger.payments WHERE account_id = $1 AND id = $2
) AS \"found!\"
"
  |> pog.query
  |> pog.parameter(pog.text(account_id))
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `payments` query
/// defined in `./src/ledger/sql/payments.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type PaymentsRow {
  PaymentsRow(
    id: String,
    invoice_id: String,
    amount_cents: Int,
    applied_cents: Int,
  )
}

/// Every payment of an account.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn payments(
  db: pog.Connection,
  account_id: String,
) -> Result(pog.Returned(PaymentsRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use invoice_id <- decode.field(1, decode.string)
    use amount_cents <- decode.field(2, decode.int)
    use applied_cents <- decode.field(3, decode.int)
    decode.success(PaymentsRow(id:, invoice_id:, amount_cents:, applied_cents:))
  }

  "-- Every payment of an account.
SELECT id, invoice_id, amount_cents, applied_cents
FROM ledger.payments
WHERE account_id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(account_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Open an account, or change its limit and credit.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_account(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Open an account, or change its limit and credit.
INSERT INTO ledger.accounts (id, limit_cents, credit_cents)
VALUES ($1, $2, $3)
ON CONFLICT (id) DO UPDATE
SET limit_cents = excluded.limit_cents, credit_cents = excluded.credit_cents
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Issue an invoice, or change what has been paid and where it stands.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_invoice(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: Int,
  arg_4: Int,
  arg_5: Int,
  arg_6: InvoiceStatus,
  arg_7: CollectionStage,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Issue an invoice, or change what has been paid and where it stands.
INSERT INTO ledger.invoices
  (account_id, id, amount_cents, paid_cents, due_at, status, stage)
VALUES ($1, $2, $3, $4, $5, $6, $7)
ON CONFLICT (account_id, id) DO UPDATE
SET paid_cents = excluded.paid_cents, status = excluded.status,
  stage = excluded.stage
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.parameter(pog.int(arg_5))
  |> pog.parameter(invoice_status_encoder(arg_6))
  |> pog.parameter(collection_stage_encoder(arg_7))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `standing` query
/// defined in `./src/ledger/sql/standing.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type StandingRow {
  StandingRow(limit_cents: Int, credit_cents: Int, open_cents: Int)
}

/// An account and what it still owes: the read behind the credit limit.
/// The sum of bigints is a numeric, which Squirrel would decode as a float,
/// so it goes back to bigint here.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn standing(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(StandingRow), pog.QueryError) {
  let decoder = {
    use limit_cents <- decode.field(0, decode.int)
    use credit_cents <- decode.field(1, decode.int)
    use open_cents <- decode.field(2, decode.int)
    decode.success(StandingRow(limit_cents:, credit_cents:, open_cents:))
  }

  "-- An account and what it still owes: the read behind the credit limit.
-- The sum of bigints is a numeric, which Squirrel would decode as a float,
-- so it goes back to bigint here.
SELECT limit_cents, credit_cents, (
  SELECT coalesce(sum(amount_cents - paid_cents), 0)::bigint
  FROM ledger.invoices
  WHERE account_id = accounts.id AND status = 'open'
) AS \"open_cents!\"
FROM ledger.accounts
WHERE id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

// --- Enums -------------------------------------------------------------------

/// Corresponds to the Postgres `collection_stage` enum.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CollectionStage {
  Overdue
  Reminded
  Current
}

fn collection_stage_decoder() -> decode.Decoder(CollectionStage) {
  use collection_stage <- decode.then(decode.string)
  case collection_stage {
    "overdue" -> decode.success(Overdue)
    "reminded" -> decode.success(Reminded)
    "current" -> decode.success(Current)
    _ -> decode.failure(Overdue, "CollectionStage")
  }
}

fn collection_stage_encoder(collection_stage) -> pog.Value {
  case collection_stage {
    Overdue -> "overdue"
    Reminded -> "reminded"
    Current -> "current"
  }
  |> pog.text
}

/// Corresponds to the Postgres `invoice_status` enum.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type InvoiceStatus {
  Cancelled
  Paid
  Open
}

fn invoice_status_decoder() -> decode.Decoder(InvoiceStatus) {
  use invoice_status <- decode.then(decode.string)
  case invoice_status {
    "cancelled" -> decode.success(Cancelled)
    "paid" -> decode.success(Paid)
    "open" -> decode.success(Open)
    _ -> decode.failure(Cancelled, "InvoiceStatus")
  }
}

fn invoice_status_encoder(invoice_status) -> pog.Value {
  case invoice_status {
    Cancelled -> "cancelled"
    Paid -> "paid"
    Open -> "open"
  }
  |> pog.text
}
