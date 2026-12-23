//// Message IDs that sort by arrival meet no more conflicts than random ones
//// would: the journal's key begins with a number from 0 to 255 that follows
//// from the ID, so they go to many pages of its index. It counts conflicts and
//// measures no time.
////
//// The control has IDs that all have the same number. They sort next to each
//// other in the key, as all ordered IDs would without it, and must show many
//// conflicts: the test sees turns that meet on one page.

import bank
import check
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import installed
import pog
import shire/port.{type Postgres}
import shire/runtime
import shire/telemetry

const workers = 16

const each = 64

pub fn main() -> Nil {
  let assert Ok(app) = bank.new(bank.postgres())
  let pool = check.connect()
  filled(app, pool)
  let ordered =
    flood(app, pool, fn(i) {
      "order-" <> string.pad_start(int.to_string(i), 9, "0")
    })
  let same = same_number(0, workers * each, [])
  let control =
    flood(app, pool, fn(i) {
      let assert [id, ..] = list.drop(same, i)
      id
    })
  io.println(
    "Ordered IDs met "
    <> int.to_string(ordered)
    <> " conflicts in "
    <> int.to_string(workers * each)
    <> " turns that share nothing, and CONTROL, IDs with one number in the key, "
    <> int.to_string(control),
  )
  let assert True = control * 20 >= workers * each
    as "the test sees turns that meet on one page"
  let assert True = ordered * 3 < control as "ordered IDs do not meet there"
  Nil
}

/// A journal so long that turns at one moment seldom share a page of its
/// index, and accounts for as many turns.
fn filled(app: bank.Bank(Postgres), pool: process.Name(pog.Message)) -> Nil {
  installed.emptied(pool, "bank")
  let sql = fn(statement) {
    let assert Ok(_) =
      pog.query(statement)
      |> pog.timeout(120_000)
      |> pog.execute(pog.named_connection(pool))
      as statement
    Nil
  }
  sql(
    "INSERT INTO bank.shire_journal
      (id, owner, machine, command, moment, result, detail, trace)
    SELECT 'input:' || md5(n::text), '', '', '', 0, 'ok', '', 'null'
    FROM generate_series(1, 300000) AS n",
  )
  sql(
    "INSERT INTO bank.accounts (id, balance)
    SELECT md5(n::text), 0 FROM generate_series(0, 100000) AS n",
  )
  sql("VACUUM ANALYZE")
  // Every account's instance is there before the count begins.
  let store = installed.open(app.program, pool)
  use w <- list.each(numbers(workers))
  let assert Ok(_) =
    runtime.submit(store, "first" <> int.to_string(w), app.credit, #(
      account(w),
      1,
    ))
}

fn numbers(n: Int) -> List(Int) {
  list.repeat(Nil, n) |> list.index_map(fn(_, i) { i })
}

@external(erlang, "contention_ffi", "md5")
fn md5(text: String) -> String

fn account(worker: Int) -> String {
  md5(int.to_string(worker))
}

/// Each worker credits an account of its own, one call after another, and all
/// take the next ID in order. The answer is how many conflicts they met.
fn flood(
  app: bank.Bank(Postgres),
  pool: process.Name(pog.Message),
  id: fn(Int) -> String,
) -> Int {
  let events = process.new_subject()
  let store =
    installed.open(app.program, pool)
    |> installed.observed(process.send(events, _))
  list.each(numbers(workers), fn(w) {
    process.spawn(fn() {
      use i <- list.each(numbers(each))
      let assert Ok(_) =
        runtime.submit(store, id(i * workers + w), app.credit, #(account(w), 1))
    })
  })
  list.fold(numbers(workers * each), 0, fn(sum, _) {
    let assert Ok(telemetry.Called(ending: telemetry.Accepted, conflicts:, ..)) =
      process.receive(events, 60_000)
    sum + conflicts.serialization + conflicts.overtaken
  })
}

/// So many IDs with the number 0, found by trying, in order.
fn same_number(i: Int, wanted: Int, ids: List(String)) -> List(String) {
  let id = "near" <> string.pad_start(int.to_string(i), 9, "0")
  case wanted, sha256("input:" <> id) {
    0, _ -> list.reverse(ids)
    _, <<0, _:bits>> -> same_number(i + 1, wanted - 1, [id, ..ids])
    _, _ -> same_number(i + 1, wanted, ids)
  }
}

@external(erlang, "contention_ffi", "sha256")
fn sha256(text: String) -> BitArray
