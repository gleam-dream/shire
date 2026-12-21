//// The local admission manager is killed repeatedly under load.
////
//// Admission is a throughput heuristic: PostgreSQL stays the authority.
//// Callers waiting in a killed manager must get a transient fault, never a
//// wrong outcome; holders already admitted finish against the database;
//// the manager restarts on the next call and every request settles exactly
//// once when redelivered with its original ID.

import adversity_support as s
import check
import folio/data
import folio/error
import folio/runtime
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import installed
import mapped_bank as bank
import pog

@external(erlang, "adversity_ffi", "kill_admission")
fn kill_admission() -> Bool

@external(erlang, "adversity_ffi", "admission_alive")
fn admission_alive() -> Bool

const workers = 64

const per_worker = 12

fn killer(kills: Int, done: process.Subject(Int), count: Int) -> Nil {
  case kills {
    0 -> process.send(done, count)
    _ -> {
      process.sleep(15)
      let count = case kill_admission() {
        True -> count + 1
        False -> count
      }
      killer(kills - 1, done, count)
    }
  }
}

pub fn main() -> Nil {
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  let app = bank.bank("adv_admission")
  let assert Ok(store) = installed.store(app.program, pool)
  let key = fn(w: Int) {
    case w % 2 {
      0 -> "hot"
      _ -> "own" <> int.to_string(w)
    }
  }
  let id = fn(w: Int, i: Int) {
    "w" <> int.to_string(w) <> "-" <> int.to_string(i)
  }
  let killed = process.new_subject()
  process.spawn(fn() { killer(20, killed, 0) })
  // One attempt per request: this records what a caller would observe.
  let first =
    s.concurrent(
      s.repeat(workers, fn(w) {
        fn() {
          s.repeat(per_worker, fn(i) {
            #(
              id(w, i),
              runtime.submit(store, id(w, i), app.credit, #(key(w), 1)),
            )
          })
        }
      }),
      120_000,
    )
    |> list.flatten
  let assert Ok(kills) = process.receive(killed, 10_000)
  s.check(kills > 0, "the manager was killed at least once")
  let faults =
    list.filter_map(first, fn(pair) {
      case pair.1 {
        Ok(_) -> Error(Nil)
        Error(fault) -> Ok(fault)
      }
    })
  // Only transient faults are allowed: no refusal, no ID conflict.
  list.each(faults, fn(fault) {
    s.check(
      fault == error.Busy,
      "a killed manager returned " <> string.inspect(fault),
    )
  })
  // Every acknowledged answer is what the journal recorded.
  let recorded =
    s.pairs(
      admin,
      "SELECT substr(id,7),detail FROM adv_admission.folio_journal",
    )
  list.each(first, fn(pair) {
    case pair.1 {
      Ok(#(_, runtime.Accepted(n))) ->
        s.check(
          list.key_find(recorded, pair.0) == Ok(int.to_string(n)),
          "acknowledged answer matches the receipt for " <> pair.0,
        )
      Ok(other) -> panic as { "unexpected " <> string.inspect(other) }
      Error(_) -> Nil
    }
  })
  // Redeliver everything with the original IDs.
  let settled =
    s.concurrent(
      list.map(first, fn(pair) {
        let w = case string.split(string.drop_start(pair.0, 1), "-") {
          [w, _] -> {
            let assert Ok(w) = int.parse(w)
            w
          }
          _ -> panic as "bad id"
        }
        fn() {
          let assert Ok(#(_, runtime.Accepted(n))) =
            s.settle_for(
              fn() { runtime.submit(store, pair.0, app.credit, #(key(w), 1)) },
              30_000,
              s.Contention,
            )
          case pair.1 {
            Ok(#(_, runtime.Accepted(m))) ->
              s.check(m == n, "redelivery returned the original answer")
            _ -> Nil
          }
          #(key(w), n)
        }
      }),
      120_000,
    )
  s.check(admission_alive(), "the manager restarted on demand")
  // Exactly once: per key the answers are the serial balances 1..n.
  let assert Ok(balances) = runtime.inspect(store, data.all(app.balances))
  list.each(balances, fn(row) {
    let answers =
      list.filter_map(settled, fn(p) {
        case p.0 == row.0 {
          True -> Ok(p.1)
          False -> Error(Nil)
        }
      })
    s.check(row.1 == list.length(answers), "balance equals requests")
    s.check(
      list.sort(answers, int.compare) == s.range(1, row.1),
      "answers are serial for " <> row.0,
    )
  })
  s.check(
    s.scalar(admin, "SELECT count(*) FROM adv_admission.folio_journal")
      == workers * per_worker,
    "one receipt per request",
  )
  io.println(
    "Admission manager killed "
    <> int.to_string(kills)
    <> " times under "
    <> int.to_string(workers * per_worker)
    <> " calls: "
    <> int.to_string(list.length(faults))
    <> " callers got Busy, none a wrong outcome; all settled once with serial answers after redelivery",
  )
  s.report("Adversity admission")
}
