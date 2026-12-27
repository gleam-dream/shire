//// The client of the systems written in Gleam. BENCH_SYSTEM names one.

import bench/baseline
import bench/shire_app
import bench/step.{type Reply}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{Some}
import gleam/otp/actor
import gleam/string
import pog

@external(erlang, "bench_load", "env")
fn env(name: String) -> String

@external(erlang, "bench_load", "run")
fn load(
  step: fn(String, String) -> Reply,
  query: fn(String) -> String,
  check: String,
  settled: String,
) -> Nil

pub fn main() -> Nil {
  let name = process.new_name("bench")
  let assert Ok(actor.Started(..)) =
    pog.default_config(name)
    |> pog.host(env("BENCH_HOST"))
    |> pog.user("postgres")
    |> pog.password(Some("bench"))
    |> pog.database("postgres")
    |> pog.ssl(pog.SslDisabled)
    |> pog.pool_size(16)
    |> pog.start
  let db = pog.named_connection(name)
  let workload = env("BENCH_WORKLOAD")
  let #(tables, step, check) = case env("BENCH_SYSTEM"), workload {
    "sql", "guarantee" -> #(
      baseline.tables,
      fn() { baseline.deposit(db) },
      baseline.deposited,
    )
    "sql", "rule" -> #(
      baseline.tables,
      fn() { baseline.invoice(db, baseline.locked) },
      baseline.invoiced,
    )
    "sql_unlocked", "rule" -> #(
      baseline.tables,
      fn() { baseline.invoice(db, baseline.unlocked) },
      baseline.invoiced,
    )
    "sql", "transfer" -> #(
      baseline.tables,
      fn() { baseline.transfer(db, baseline.pair_locked) },
      baseline.transferred,
    )
    "sql_unlocked", "transfer" -> #(
      baseline.tables,
      fn() { baseline.transfer(db, baseline.pair_unlocked) },
      baseline.transferred,
    )
    "shire", "transfer" -> #(
      shire_app.tables,
      fn() { shire_app.transfer(name) },
      shire_app.transferred,
    )
    "shire", "guarantee" -> #(
      shire_app.tables,
      fn() { shire_app.deposit(name) },
      shire_app.deposited,
    )
    "shire", "rule" -> #(
      shire_app.tables,
      fn() { shire_app.invoice(name, shire_app.ByInvoice) },
      shire_app.invoiced,
    )
    "shire_keyed", "rule" -> #(
      shire_app.tables,
      fn() { shire_app.invoice(name, shire_app.ByCustomer) },
      shire_app.invoiced,
    )
    _, _ -> panic as "no such system for this workload"
  }
  // BENCH_SETUP is SQL to run on the new tables, to try what a cost comes from.
  let more =
    string.split(env("BENCH_SETUP"), ";") |> list.filter(fn(s) { s != "" })
  list.each(list.append(tables(), more), fn(statement) {
    let assert Ok(_) = pog.query(statement) |> pog.execute(db) as statement
  })
  // One transaction carries a command through.
  load(step(), text(db, _), check, "SELECT '0,0'")
}

fn text(db: pog.Connection, sql: String) -> String {
  let assert Ok(returned) =
    pog.query(sql)
    |> pog.returning(decode.at([0], decode.string))
    |> pog.timeout(120_000)
    |> pog.execute(db)
  case returned.rows {
    [text, ..] -> text
    [] -> ""
  }
}
