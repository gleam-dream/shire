//// Metering's next release: `use_known` says one thing more, while events of the
//// first release still wait. `run.sh` makes the next release in a copy, by
//// `metering_2.patch`, and runs this program in both, on one database:
////
////     first:  release_postgres -- leave     two of three versions wait
////     next:   release_postgres -- ask       before the migration
////     next:   supplier/migrate
////     first:  release_postgres -- refused   it can do nothing any more
////     next:   release_postgres -- take

import argv
import billing/bill
import gleam/dynamic/decode
import gleam/erlang/process.{type Name}
import gleam/io
import gleam/list
import gleam/option.{Some}
import metering
import metering/postgres as meters
import metering/reading.{type Command, Correct, Record}
import pog
import shire/error.{SchemaChanged}
import shire/event.{Announced}
import shire/runtime.{Comparison, Revision}
import supplier.{type Supplier}
import trial.{accepted, eventually, jan, turns}

pub fn main() -> Nil {
  let pool = trial.pool()
  case argv.load().arguments {
    ["leave"] -> leave(pool)
    ["ask"] -> ask(pool)
    ["refused"] -> refused(pool)
    ["take"] -> take(pool)
    _ -> panic as "usage: release_postgres leave | ask | refused | take"
  }
}

/// One version waits to be copied, and one has a copy waiting for each listener.
fn leave(pool: Name(pog.Message)) -> Nil {
  let app = trial.open(pool)
  trial.working([app.stores.contracts], fn() {
    list.each(["h1", "h2"], trial.moves_in(app, _))
  })
  trial.working(trial.stores(app), fn() {
    read(app, "h1 jan", Record("h1", jan, 200, 100))
    eventually("January is billed", fn() { turns(pool, "billing", "bill") == 1 })
    eventually("contracts knows", fn() { turns(pool, "contracts", "use") == 1 })
  })
  read(app, "h2 jan", Record("h2", jan, 200, 100))
  let assert Ok([copying]) = runtime.ready(app.stores.metering, 10)
  let assert Ok(_) = runtime.deliver(app.stores.metering, copying)
  read(app, "h1 fixed", Correct("h1", jan, 190, 100))
  assert waiting(app) == #(1, [1, 1])
}

fn ask(pool: Name(pog.Message)) -> Nil {
  let assert Ok(next) = metering.new(meters.ports(), metering.waits())
  let assert Ok(Comparison(differences:, ..)) =
    runtime.compare(next.definition, pool, turns: 100)
  // An item that it could not read would be named here.
  assert differences == [Revision(1)]
  refused(pool)
  io.println(
    "release: asked before the migration, the next release reads all that waits, and serves nothing yet",
  )
}

fn refused(pool: Name(pog.Message)) -> Nil {
  let assert Ok(metering) = metering.new(meters.ports(), metering.waits())
  let assert Error(SchemaChanged) = runtime.open(metering.definition, pool)
  Nil
}

fn take(pool: Name(pog.Message)) -> Nil {
  let app = trial.open(pool)
  assert waiting(app) == #(1, [1, 1])
  read(app, "h1 fixed again", Correct("h1", jan, 180, 100))
  trial.working(trial.stores(app), fn() {
    eventually("billing heard of each version", fn() {
      turns(pool, "billing", "bill") == 4
    })
    eventually("contracts heard of each version", fn() {
      turns(pool, "contracts", "use") == 4
    })
    eventually("nothing waits", fn() { waiting(app) == #(0, [0, 0]) })
  })
  let kwh = fn(household) {
    let assert Some(billed) = trial.bill(app, household, jan)
    #(billed.used.version, bill.total(billed))
  }
  assert list.map(["h1", "h2"], kwh) == [#(3, 9400), #(1, 10_000)]
  assert forms(pool) == [#("1", 3), #("2", 1)]
  io.println(
    "release: what waited from the first release was billed once, and so was a version that the next one announced",
  )
}

fn read(app: Supplier, id: String, command: Command) -> Nil {
  accepted(app.stores.metering, id, app.metering.reading, command)
}

/// The versions that wait to be copied, and the copies for each listener.
fn waiting(app: Supplier) -> #(Int, List(Int)) {
  let assert Ok([Announced(queued:, subscribers:, ..)]) =
    event.overview(app.stores.metering)
  #(queued.pending, list.map(subscribers, fn(one) { one.queued.pending }))
}

/// How many versions were announced in each form of the codec.
fn forms(pool: Name(pog.Message)) -> List(#(String, Int)) {
  let assert Ok(pog.Returned(rows:, ..)) =
    pog.query(
      "SELECT split_part(command, '.', 1), count(*) FROM metering.shire_journal
       WHERE machine = 'use_known' GROUP BY 1 ORDER BY 1",
    )
    |> pog.returning({
      use form <- decode.field(0, decode.string)
      use count <- decode.field(1, decode.int)
      decode.success(#(form, count))
    })
    |> pog.execute(pog.named_connection(pool))
  rows
}
