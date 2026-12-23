//// Timings include admission, serialization retries and caller redelivery.

import bank
import check
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import installed
import pog
import shire/error
import shire/runtime

@external(erlang, "check_ffi", "micros")
fn micros() -> Int

@external(erlang, "contention_ffi", "md5")
fn md5(text: String) -> String

fn repeat(n: Int, f: fn(Int) -> a) -> List(a) {
  list.index_map(list.repeat(Nil, n), fn(_, i) { f(i) })
}

fn submit(
  work: fn() -> Result(a, error.Fault),
  redeliveries: Int,
) -> #(a, Int) {
  case work(), redeliveries {
    Error(error.Busy), n if n < 12 -> {
      process.sleep(n + 1)
      submit(work, n + 1)
    }
    Ok(answer), _ -> #(answer, redeliveries)
    Error(e), _ -> panic as string.inspect(#("submission failed", e))
  }
}

fn concurrent(n: Int, work: fn(Int) -> a) -> List(a) {
  repeat(n, fn(i) {
    let response = process.new_subject()
    process.spawn(fn() { process.send(response, work(i)) })
    response
  })
  |> list.map(fn(subject) {
    let assert Ok(value) = process.receive(subject, 60_000)
    value
  })
}

fn percentile(values: List(Int), pct: Int) -> Int {
  let index = { list.length(values) * pct + 99 } / 100 - 1
  list.sort(values, int.compare)
  |> list.drop(index)
  |> list.first
  |> result.unwrap(0)
}

fn report(label: String, elapsed: Int, results: List(#(Int, Int))) -> Nil {
  let latencies = list.map(results, fn(p) { p.0 })
  let retries = int.sum(list.map(results, fn(p) { p.1 }))
  io.println(
    label
    <> "  calls="
    <> int.to_string(list.length(results))
    <> "  wall_ms="
    <> int.to_string(elapsed / 1000)
    <> "  p50_us="
    <> int.to_string(percentile(latencies, 50))
    <> "  p95_us="
    <> int.to_string(percentile(latencies, 95))
    <> "  p99_us="
    <> int.to_string(percentile(latencies, 99))
    <> "  busy="
    <> int.to_string(retries),
  )
}

fn timed(run: fn() -> Result(a, error.Fault)) -> #(Int, Int) {
  let before = micros()
  let #(_, busy) = submit(run, 0)
  #(micros() - before, busy)
}

/// The message IDs of a flood. IDs that sort next to each other are on the same
/// few pages of the journal's index, however long the journal is, and
/// PostgreSQL then sees conflicts between turns that share nothing.
type Ids {
  Neighbours
  Random
}

fn flood(
  pool: process.Name(pog.Message),
  name: String,
  distinct: Bool,
  ids: Ids,
) -> Nil {
  installed.emptied(pool, "bank")
  case distinct {
    // A journal of one page, or accounts that are new, would add conflicts of
    // their own, and hide what random IDs change.
    True -> {
      run(
        pool,
        "INSERT INTO bank.shire_journal
          (id, owner, machine, command, moment, result, detail, trace)
        SELECT 'input:' || md5(n::text), '', '', '', 0, 'ok', '', 'null'
        FROM generate_series(1, 100000) AS n",
      )
      run(
        pool,
        "INSERT INTO bank.accounts (id, balance)
        SELECT n::text, 0 FROM generate_series(0, 63) AS n
        UNION ALL SELECT 'control', 0",
      )
    }
    False -> Nil
  }
  let assert Ok(app) = bank.new(bank.postgres())
  let s = installed.open(app.program, pool)
  let before = micros()
  let results =
    concurrent(65, fn(worker) {
      let key = case worker, distinct {
        64, _ -> "control"
        _, True -> int.to_string(worker)
        _, False -> "shared"
      }
      let n = case worker {
        64 -> 48
        _ -> 8
      }
      repeat(n, fn(i) {
        let id = int.to_string(worker) <> "-" <> int.to_string(i)
        let id = case ids {
          Neighbours -> "order-" <> id
          Random -> md5(id)
        }
        timed(fn() { runtime.submit(s, id, app.credit, #(key, 1)) })
      })
    })
  let elapsed = micros() - before
  let assert [control] = list.drop(results, 64)
  report(name, elapsed, list.flatten(list.take(results, 64)))
  report(name <> " control", elapsed, control)
  let rows = dict.to_list(bank.stored(pool).balances)
  let assert True =
    list.all(rows, fn(row) {
      case row.0, distinct {
        "control", _ -> row.1 == 48
        _, True -> row.1 == 8
        _, False -> row.1 == 512
      }
    })
  let assert 560 = int.sum(list.map(rows, fn(r) { r.1 }))
  Nil
}

fn transfers(pool: process.Name(pog.Message)) -> Nil {
  installed.emptied(pool, "bank")
  let assert Ok(app) = bank.new(bank.postgres())
  let s = installed.open(app.program, pool)
  let _ =
    repeat(8, fn(i) {
      let id = int.to_string(i)
      let assert Ok(_) = runtime.submit(s, id, app.credit, #(id, 1000))
      Nil
    })
  let before = micros()
  let results =
    concurrent(16, fn(i) {
      let from = int.to_string(i % 8)
      let to = int.to_string({ i + 1 } % 8)
      repeat(12, fn(j) {
        let id = "transfer-" <> int.to_string(i % 8) <> "-" <> int.to_string(j)
        timed(fn() { runtime.submit(s, id, app.move, #(from, #(to, 1))) })
      })
    })
    |> list.flatten
  report("overlapping transfers with duplicates", micros() - before, results)
  let rows = dict.to_list(bank.stored(pool).balances)
  let assert 8 = list.length(rows)
  let assert True = list.all(rows, fn(row) { row.1 == 1000 })
  let assert 96 =
    scalar(
      pool,
      "SELECT count(*) FROM bank.shire_journal WHERE machine='move' AND result='ok'",
    )
  Nil
}

fn run(pool: process.Name(pog.Message), statement: String) -> Nil {
  let assert Ok(_) =
    pog.query(statement)
    |> pog.timeout(60_000)
    |> pog.execute(pog.named_connection(pool))
  Nil
}

fn scalar(pool: process.Name(pog.Message), statement: String) -> Int {
  let assert Ok(pog.Returned(rows: [n], ..)) =
    pog.query(statement)
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(pog.named_connection(pool))
  n
}

pub fn main() -> Nil {
  let pool = check.connect()
  flood(pool, "hot", False, Neighbours)
  flood(pool, "spread", True, Neighbours)
  flood(pool, "spread, random IDs", True, Random)
  transfers(pool)
}

pub fn worker(pool: process.Name(pog.Message), role: String) -> Nil {
  let assert Ok(app) = bank.new(bank.postgres())
  let store = installed.open(app.program, pool)
  let _ =
    repeat(48, fn(i) {
      let id =
        case i % 2 {
          0 -> "duplicate"
          _ -> role
        }
        <> int.to_string(i)
      let _ =
        submit(fn() { runtime.submit(store, id, app.credit, #("one", 1)) }, 0)
      Nil
    })
  Nil
}

pub fn restarted(pool: process.Name(pog.Message)) -> Nil {
  let assert Ok(app) = bank.new(bank.postgres())
  let store = installed.open(app.program, pool)
  let assert [#("one", 72)] = dict.to_list(bank.stored(pool).balances)
  let assert Ok(#(_, runtime.Accepted(_))) =
    runtime.submit(store, "duplicate0", app.credit, #("one", 1))
  let assert [#("one", 72)] = dict.to_list(bank.stored(pool).balances)
  io.println(
    "Two VMs and a fresh reader verified 72 distinct IDs across 96 submissions",
  )
}
