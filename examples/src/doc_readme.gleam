//// The README's first example at work, over the context in `loans`. `main`
//// runs the memory part, then the PostgreSQL part against the disposable
//// cluster that `scripts/check` starts (SHIRE_SOCKET).

import check
import gleam/dict
import gleam/erlang/process
import gleam/set
import gleam/time/duration
import gleam/time/timestamp
import loans.{Lend, Loan, Return, Shelves}
import loans/sql
import pog
import shire/runtime

pub fn memory() -> Nil {
  let assert Ok(app) = loans.new(loans.memory())
  let shelves = Shelves(members: set.from_list(["ana"]), loans: dict.new())
  let s = runtime.checked(runtime.memory(app.definition, shelves))
  let day = fn(n) {
    timestamp.add(timestamp.unix_epoch, duration.hours(24 * n))
  }
  let assert Ok(#(s, runtime.Refused("unknown member"))) =
    runtime.submit(s, "zero", app.loan, Lend("emma", "bob", due: day(10)))
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "first", app.loan, Lend("emma", "ana", due: day(10)))
  let assert Ok(#(s, runtime.Refused("already lent"))) =
    runtime.submit(s, "second", app.loan, Lend("emma", "ana", due: day(10)))
  // The same ID and command returns the recorded outcome.
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "first", app.loan, Lend("emma", "ana", due: day(10)))
  // A memory store's clock starts with 1970 and only moves forward.
  let assert Ok(s) = runtime.at(s, day(9))
  let assert Ok([]) = runtime.ready(s, 10)
  let assert Ok(s) = runtime.at(s, day(10))
  let assert Ok([due]) = runtime.ready(s, 10)
  // A delivery returns what its turn recorded, as encoded text.
  let assert Ok(#(s, runtime.Recorded("loan", runtime.Accepted(_)))) =
    runtime.deliver(s, due)
  let assert Ok(Loan(late: True, ..)) = dict.get(runtime.data(s).loans, "emma")
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "back", app.loan, Return("emma"))
  let assert True = dict.is_empty(runtime.data(s).loans)
  Nil
}

pub fn postgres(pool: process.Name(pog.Message)) -> Nil {
  let assert Ok(app) = loans.new(loans.postgres())
  // Checks Shire's tables and the revision, and runs no DDL.
  let assert Ok(store) = runtime.open(app.definition, pool)
  let db = pog.named_connection(pool)
  let assert Ok(_) = sql.add_member(db, "ana")
  let assert Ok(started) = runtime.start(store, duration.milliseconds(50))
  // The database stamps each turn with its own clock.
  let assert Ok(now) = runtime.now(store)
  let due = timestamp.add(now, duration.seconds(1))
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(store, "first", app.loan, Lend("emma", "ana", due:))
  let late = fn() {
    let assert Ok(pog.Returned(rows: [loan], ..)) = sql.loan(db, "emma")
    loan.late
  }
  let delivered = wait(late, 500)
  let assert Ok(Nil) = runtime.stop(started.data)
  let assert True = delivered
  Nil
}

fn wait(done: fn() -> Bool, attempts: Int) -> Bool {
  case done(), attempts {
    True, _ -> True
    False, 0 -> False
    False, _ -> {
      process.sleep(10)
      wait(done, attempts - 1)
    }
  }
}

pub fn main() -> Nil {
  memory()
  postgres(check.connect())
}
