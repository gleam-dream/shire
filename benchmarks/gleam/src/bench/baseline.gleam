//// The three workloads as careful SQL by hand: READ COMMITTED, and a lock on the
//// one row that the rule is about. A statement for each step, as one writes it,
//// and not the least number of round trips.

import bench/step.{type Reply}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import pog

pub fn tables() -> List(String) {
  [
    "CREATE SCHEMA app",
    "CREATE TABLE app.accounts (id text PRIMARY KEY, balance bigint NOT NULL)",
    "INSERT INTO app.accounts SELECT 'k' || n, 0 FROM generate_series(1, 1000) n",
    "CREATE TABLE app.customers (id text PRIMARY KEY, credit bigint NOT NULL)",
    "INSERT INTO app.customers SELECT 'k' || n, 1000 FROM generate_series(1, 100000) n",
    "CREATE TABLE app.invoices (id text PRIMARY KEY, customer text NOT NULL REFERENCES app.customers, amount bigint NOT NULL)",
    "INSERT INTO app.invoices SELECT 'paid-' || n, 'k' || n, 0 FROM generate_series(1, 100000) n",
    "CREATE INDEX ON app.invoices (customer)",
    "CREATE TABLE app.receipts (id text PRIMARY KEY, target text NOT NULL, answer bigint, at timestamptz NOT NULL DEFAULT now())",
    "CREATE TABLE app.outbox (n bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, id text NOT NULL, body text NOT NULL)",
    "CREATE TABLE app.wallets (id text PRIMARY KEY, balance bigint NOT NULL)",
    "INSERT INTO app.wallets SELECT 'k' || n, 100 FROM generate_series(1, 1000) n",
    "ANALYZE",
  ]
}

pub const deposited =
  "SELECT concat_ws(',', (SELECT count(*) FROM app.outbox),
  (SELECT sum(balance) FROM app.accounts),
  (SELECT count(*) FROM app.accounts a WHERE balance <> (SELECT count(*) FROM app.receipts WHERE target = a.id)))"

pub const invoiced =
  "SELECT concat_ws(',', coalesce(sum(n), 0), count(*) FILTER (WHERE n > 10), count(*) FILTER (WHERE n < 10))
  FROM (SELECT count(*) AS n FROM app.invoices WHERE amount > 0 GROUP BY customer) AS t"

pub const locked = "SELECT credit FROM app.customers WHERE id = $1 FOR UPDATE"

/// The control: under this the rule must break.
pub const unlocked = "SELECT credit FROM app.customers WHERE id = $1"

pub const transferred =
  "SELECT concat_ws(',', (SELECT count(*) FROM app.receipts WHERE answer IS NOT NULL),
  sum(balance) - 100000, count(*) FILTER (WHERE balance < 0)) FROM app.wallets"

pub const pair_locked =
  "SELECT id, balance FROM app.wallets WHERE id IN ($1, $2) ORDER BY id FOR UPDATE"

/// The control for `transfer`.
pub const pair_unlocked =
  "SELECT id, balance FROM app.wallets WHERE id IN ($1, $2) ORDER BY id"

type Tx =
  pog.Connection

type Answer =
  Result(Reply, pog.QueryError)

pub fn deposit(db: pog.Connection) -> fn(String, String) -> Reply {
  fn(id, account) {
    once(db, id, account, fn(tx) {
      use balance <- result.try(
        number(tx, "SELECT balance FROM app.accounts WHERE id = $1 FOR UPDATE", [
          pog.text(account),
        ]),
      )
      let after = balance + 1
      use _ <- result.try(
        run(tx, "UPDATE app.accounts SET balance = $2 WHERE id = $1", [
          pog.text(account),
          pog.int(after),
        ]),
      )
      use _ <- result.map(
        run(tx, "INSERT INTO app.outbox (id, body) VALUES ($1, $2)", [
          pog.text(id),
          pog.text(account),
        ]),
      )
      step.Accepted(after)
    })
  }
}

pub fn invoice(
  db: pog.Connection,
  reading: String,
) -> fn(String, String) -> Reply {
  fn(id, customer) {
    once(db, id, customer, fn(tx) {
      use credit <- result.try(number(tx, reading, [pog.text(customer)]))
      use open <- result.try(
        number(
          tx,
          "SELECT coalesce(sum(amount), 0)::bigint FROM app.invoices WHERE customer = $1",
          [pog.text(customer)],
        ),
      )
      case open + 100 <= credit {
        False -> Ok(step.Refused)
        True -> {
          use _ <- result.map(
            run(
              tx,
              "INSERT INTO app.invoices (id, customer, amount) VALUES ($1, $2, 100)",
              [pog.text(id), pog.text(customer)],
            ),
          )
          step.Accepted(open + 100)
        }
      }
    })
  }
}

pub fn transfer(
  db: pog.Connection,
  reading: String,
) -> fn(String, String) -> Reply {
  fn(id, pair) {
    let assert Ok(#(from, to)) = string.split_once(pair, " ")
    once(db, id, pair, fn(tx) {
      use found <- result.try(
        pog.query(reading)
        |> pog.parameter(pog.text(from))
        |> pog.parameter(pog.text(to))
        |> pog.returning({
          use id <- decode.field(0, decode.string)
          use balance <- decode.field(1, decode.int)
          decode.success(#(id, balance))
        })
        |> pog.execute(tx),
      )
      let assert Ok(has) = list.key_find(found.rows, from)
      let assert Ok(gets) = list.key_find(found.rows, to)
      let put = fn(id, balance) {
        run(tx, "UPDATE app.wallets SET balance = $2 WHERE id = $1", [
          pog.text(id),
          pog.int(balance),
        ])
      }
      case has < 10 {
        True -> Ok(step.Refused)
        False -> {
          // In one order, or two that cross without a lock would deadlock.
          use _ <- result.try(case string.compare(from, to) {
            order.Gt -> put(to, gets + 10)
            _ -> put(from, has - 10)
          })
          use _ <- result.map(case string.compare(from, to) {
            order.Gt -> put(from, has - 10)
            _ -> put(to, gets + 10)
          })
          step.Accepted(has - 10)
        }
      }
    })
  }
}

// Answer from the receipt, or do the work and leave one in the same transaction.
fn once(
  db: pog.Connection,
  id: String,
  target: String,
  work: fn(Tx) -> Answer,
) -> Reply {
  let done =
    pog.transaction(db, fn(tx) {
      use found <- result.try(receipt(tx, id))
      case found {
        Some(reply) -> Ok(reply)
        None -> {
          use reply <- result.try(work(tx))
          let answer = case reply {
            step.Accepted(n) -> pog.int(n)
            _ -> pog.null()
          }
          run(
            tx,
            "INSERT INTO app.receipts (id, target, answer) VALUES ($1, $2, $3)",
            [pog.text(id), pog.text(target), answer],
          )
          |> result.replace(reply)
        }
      }
    })
  case done {
    Ok(reply) -> reply
    Error(pog.TransactionRolledBack(pog.ConstraintViolated(..)))
    | Error(pog.TransactionQueryError(pog.ConstraintViolated(..))) -> step.Busy
    Error(error) -> step.Failed(string.inspect(error))
  }
}

fn receipt(tx: Tx, id: String) -> Result(Option(Reply), pog.QueryError) {
  use returned <- result.map(
    pog.query("SELECT answer FROM app.receipts WHERE id = $1")
    |> pog.parameter(pog.text(id))
    |> pog.returning(decode.at([0], decode.optional(decode.int)))
    |> pog.execute(tx),
  )
  case returned.rows {
    [Some(n), ..] -> Some(step.Accepted(n))
    [None, ..] -> Some(step.Refused)
    [] -> None
  }
}

fn number(
  tx: Tx,
  sql: String,
  values: List(pog.Value),
) -> Result(Int, pog.QueryError) {
  use returned <- result.map(
    with(pog.query(sql), values)
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(tx),
  )
  let assert [n] = returned.rows
  n
}

fn run(
  tx: Tx,
  sql: String,
  values: List(pog.Value),
) -> Result(Nil, pog.QueryError) {
  with(pog.query(sql), values) |> pog.execute(tx) |> result.replace(Nil)
}

fn with(query: pog.Query(a), values: List(pog.Value)) -> pog.Query(a) {
  case values {
    [] -> query
    [value, ..rest] -> with(pog.parameter(query, value), rest)
  }
}
