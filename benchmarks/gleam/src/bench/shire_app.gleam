//// The three workloads on Shire's public API. No replay evidence is recorded and
//// the store is not checked, as `examples/src/overhead.gleam` says of
//// production.

import bench/step.{type Reply}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/order
import gleam/result
import gleam/string
import pog
import shire/codec
import shire/context
import shire/error
import shire/migration
import shire/port.{type Postgres}
import shire/runtime
import shire/workflow.{type Address, Accept, Refuse}

pub fn tables() -> List(String) {
  list.flatten([
    statements(["app"]),
    statements(["app", "1"]),
    [
      "CREATE TABLE app.accounts (id text PRIMARY KEY, balance bigint NOT NULL)",
      "INSERT INTO app.accounts SELECT 'k' || n, 0 FROM generate_series(1, 1000) n",
      "CREATE TABLE app.customers (id text PRIMARY KEY, credit bigint NOT NULL)",
      "INSERT INTO app.customers SELECT 'k' || n, 1000 FROM generate_series(1, 100000) n",
      "CREATE TABLE app.invoices (id text PRIMARY KEY, customer text NOT NULL REFERENCES app.customers, amount bigint NOT NULL)",
      "INSERT INTO app.invoices SELECT 'paid-' || n, 'k' || n, 0 FROM generate_series(1, 100000) n",
      "CREATE INDEX ON app.invoices (customer)",
      "CREATE TABLE app.wallets (id text PRIMARY KEY, balance bigint NOT NULL)",
      "INSERT INTO app.wallets SELECT 'k' || n, 100 FROM generate_series(1, 1000) n",
      "ANALYZE",
    ],
  ])
}

// What `shire/migration` writes, without the settings that hold for one
// transaction.
fn statements(file: List(String)) -> List(String) {
  let assert Ok(#(_, text)) = migration.file(file)
  let assert Ok(#(up, _)) = string.split_once(text, "--- migration:down\n")
  string.split(up, "\n")
  |> list.filter(fn(line) { !string.starts_with(line, "--") })
  |> string.join("\n")
  |> string.split(";\n")
  |> list.filter(fn(statement) {
    statement != "" && !string.starts_with(statement, "SET ")
  })
}

pub const deposited =
  "SELECT concat_ws(',', (SELECT count(*) FROM app.shire_pending),
  (SELECT sum(balance) FROM app.accounts),
  (SELECT abs((SELECT count(*) FROM app.shire_journal) - (SELECT count(*) FROM app.shire_pending))))"

pub const invoiced =
  "SELECT concat_ws(',', coalesce(sum(n), 0), count(*) FILTER (WHERE n > 10), count(*) FILTER (WHERE n < 10))
  FROM (SELECT count(*) AS n FROM app.invoices WHERE amount > 0 GROUP BY customer) AS t"

pub const transferred =
  "SELECT concat_ws(',', (SELECT count(*) FROM app.shire_journal WHERE result = 'ok'),
  sum(balance) - 100000, count(*) FILTER (WHERE balance < 0)) FROM app.wallets"

pub fn deposit(pool: process.Name(pog.Message)) -> fn(String, String) -> Reply {
  let ctx = context.new("app") |> context.revision(1)
  let #(ctx, address) =
    workflow.apart(
      ctx,
      "deposit",
      identity: codec.text,
      command: codec.text,
      key: fn(account) { account },
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, notices) = workflow.outlet(ctx, "notices", codec.text)
  let rules =
    workflow.define(
      address,
      port.postgres(
        load: fn(db, account) {
          use balance <- result.map(
            port.one(db, number(
              _,
              "SELECT balance FROM app.accounts WHERE id = $1",
              account,
            )),
          )
          #(balance, Nil)
        },
        save: fn(db, s) {
          port.wrote(db, rows: 1, query: fn(conn) {
            pog.query("UPDATE app.accounts SET balance = $2 WHERE id = $1")
            |> pog.parameter(pog.text(s.command))
            |> pog.parameter(pog.int(s.after))
            |> pog.execute(conn)
          })
        },
      ),
      decide: fn(balance, _, _, _) { Accept(balance + 1, 1) },
      evolve: fn(balance, amount) { balance + amount },
      react: fn(s, _) { [workflow.publish(notices, s.command)] },
    )
  let assert Ok(definition) = ctx |> context.workflow(rules) |> context.build
  let store = open(definition, pool)
  fn(id, account) { submit(store, id, address, account) }
}

/// Whose turns run one after another in this VM. Either way the rule holds.
pub type Instance {
  /// The rule spans instances, and only serializable transactions keep it.
  ByInvoice
  /// The customer is the instance, like the aggregate in Commanded.
  ByCustomer
}

/// An invoice and its customer.
type Issue =
  #(String, String)

pub fn invoice(
  pool: process.Name(pog.Message),
  instance: Instance,
) -> fn(String, String) -> Reply {
  let ctx = context.new("app") |> context.revision(1)
  let #(ctx, address) =
    workflow.apart(
      ctx,
      "invoice",
      identity: codec.text,
      command: codec.pair(codec.text, codec.text),
      key: fn(issue: Issue) {
        case instance {
          ByInvoice -> issue.0
          ByCustomer -> issue.1
        }
      },
      answer: codec.integer,
      refusal: codec.unit,
    )
  let rules =
    workflow.define(
      address,
      port.postgres(
        load: fn(db, issue: Issue) {
          use credit <- result.try(
            port.one(db, number(
              _,
              "SELECT credit FROM app.customers WHERE id = $1",
              issue.1,
            )),
          )
          use open <- result.map(
            port.one(db, number(
              _,
              "SELECT coalesce(sum(amount), 0)::bigint FROM app.invoices WHERE customer = $1",
              issue.1,
            )),
          )
          #(open, credit)
        },
        save: fn(db, s) {
          port.wrote(db, rows: 1, query: fn(conn) {
            pog.query(
              "INSERT INTO app.invoices (id, customer, amount) VALUES ($1, $2, 100)",
            )
            |> pog.parameter(pog.text(s.command.0))
            |> pog.parameter(pog.text(s.command.1))
            |> pog.execute(conn)
          })
        },
      ),
      decide: fn(open, credit, _, _) {
        case open + 100 <= credit {
          True -> Accept(open + 100, 100)
          False -> Refuse(Nil)
        }
      },
      evolve: fn(open, amount) { open + amount },
      react: fn(_, _) { [] },
    )
  let assert Ok(definition) = ctx |> context.workflow(rules) |> context.build
  let store = open(definition, pool)
  fn(id, customer) { submit(store, id, address, #(id, customer)) }
}

/// The payer is the instance, and the turn writes both accounts.
pub fn transfer(
  pool: process.Name(pog.Message),
) -> fn(String, String) -> Reply {
  let ctx = context.new("app") |> context.revision(1)
  let #(ctx, address) =
    workflow.apart(
      ctx,
      "transfer",
      identity: codec.text,
      command: codec.pair(codec.text, codec.text),
      key: fn(pair: #(String, String)) { pair.0 },
      answer: codec.integer,
      refusal: codec.unit,
    )
  let balance = fn(db, id) {
    port.one(db, number(_, "SELECT balance FROM app.wallets WHERE id = $1", id))
  }
  let put = fn(db, id, balance) {
    port.wrote(db, rows: 1, query: fn(conn) {
      pog.query("UPDATE app.wallets SET balance = $2 WHERE id = $1")
      |> pog.parameter(pog.text(id))
      |> pog.parameter(pog.int(balance))
      |> pog.execute(conn)
    })
  }
  let rules =
    workflow.define(
      address,
      port.postgres(
        load: fn(db, pair: #(String, String)) {
          use has <- result.try(balance(db, pair.0))
          use gets <- result.map(balance(db, pair.1))
          #(#(has, gets), Nil)
        },
        // In one order, so that two that cross do not wait for each other.
        save: fn(db, s) {
          let from = #(s.command.0, s.after.0)
          let to = #(s.command.1, s.after.1)
          let #(first, second) = case string.compare(from.0, to.0) {
            order.Gt -> #(to, from)
            _ -> #(from, to)
          }
          use _ <- result.try(put(db, first.0, first.1))
          put(db, second.0, second.1)
        },
      ),
      decide: fn(balances: #(Int, Int), _, _, _) {
        case balances.0 < 10 {
          True -> Refuse(Nil)
          False -> Accept(balances.0 - 10, 10)
        }
      },
      evolve: fn(balances: #(Int, Int), amount) {
        #(balances.0 - amount, balances.1 + amount)
      },
      react: fn(_, _) { [] },
    )
  let assert Ok(definition) = ctx |> context.workflow(rules) |> context.build
  let store = open(definition, pool)
  fn(id, pair) {
    let assert Ok(pair) = string.split_once(pair, " ")
    submit(store, id, address, pair)
  }
}

fn open(
  definition: context.Definition(Postgres),
  pool: process.Name(pog.Message),
) -> runtime.Store(Postgres) {
  let assert Ok(store) = runtime.open(definition, pool)
  store
}

fn submit(
  store: runtime.Store(Postgres),
  id: String,
  address: Address(c, Int, Nil),
  command: c,
) -> Reply {
  case runtime.submit(store, id, address, command) {
    Ok(#(_, runtime.Accepted(n))) -> step.Accepted(n)
    Ok(#(_, runtime.Refused(_))) -> step.Refused
    Ok(#(_, runtime.Owed)) -> step.Failed("owed")
    Error(error.Busy) -> step.Busy
    Error(fault) -> step.Failed(string.inspect(fault))
  }
}

fn number(
  db: pog.Connection,
  sql: String,
  id: String,
) -> Result(pog.Returned(Int), pog.QueryError) {
  pog.query(sql)
  |> pog.parameter(pog.text(id))
  |> pog.returning(decode.at([0], decode.int))
  |> pog.execute(db)
}
