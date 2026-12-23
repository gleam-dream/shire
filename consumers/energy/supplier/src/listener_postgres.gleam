//// A listener whose table is gone: `gleam run -m listener_postgres`. Its copies
//// of `use_known` are paused, the other listener goes on, and an operator who has
//// repaired the table resumes them. Nothing is lost, and nothing taken twice.

import billing/bill
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import metering/reading.{Correct, Known, Record}
import shire/runtime.{type Quarantined, Subscriber}
import supplier.{type Supplier}
import trial.{accepted, bill, eventually, execute, feb, jan, month, turns}

const households = ["h1", "h2", "h3"]

const to_billing = "use_known/billing"

pub fn main() -> Nil {
  let pool = trial.pool()
  let app = trial.open(pool)
  let read = fn(id, command) {
    accepted(app.stores.metering, id, app.metering.reading, command)
  }
  use <- trial.working(trial.stores(app))
  list.each(households, trial.moves_in(app, _))

  // What came before the failure is billed.
  list.each(households, fn(h) { read(h <> " jan", Record(h, jan, 200, 100)) })
  eventually("January is billed", fn() { up_to_date(app, jan) })

  execute(pool, "ALTER TABLE billing.bills RENAME TO away")
  list.each(households, fn(h) {
    read(h <> " feb", Record(h, feb, 200, 100))
    read(h <> " fixed", Correct(h, feb, 190, 100))
  })
  eventually("six copies are paused", fn() { list.length(paused(app)) == 6 })
  // The operator sees whose they are and why.
  let reason = "rejected storage 42P01"
  let six = paused(app)
  assert list.all(six, fn(item) {
    item.workflow == to_billing && item.reason == reason && item.failures == 3
  })
  // Contracts heard of all nine versions, and only billing is behind.
  eventually("contracts goes on", fn() { turns(pool, "contracts", "use") == 9 })
  let assert Ok(queues) = runtime.queues(app.stores.metering)
  let behind =
    list.filter_map(queues, fn(queued) {
      case queued.paused {
        0 -> Error(Nil)
        paused -> Ok(#(queued.queue, paused))
      }
    })
  assert behind == [#(Subscriber("use_known", "billing"), 6)]
  io.println(
    "listener: billing's six copies were paused with the reason \""
    <> reason
    <> "\", and contracts heard of every version",
  )

  // Too early: they fail again, and none of them is gone.
  assert runtime.resume_all(app.stores.metering, paused_for: reason) == Ok(6)
  eventually("they are paused again", fn() { list.length(paused(app)) == 6 })
  assert ids(paused(app)) == ids(six)

  execute(pool, "ALTER TABLE billing.away RENAME TO bills")
  let assert [first, ..] = six
  assert runtime.resume(app.stores.metering, first.id) == Ok(Nil)
  eventually("one goes alone", fn() { list.length(paused(app)) == 5 })
  assert runtime.resume_all(app.stores.metering, paused_for: reason) == Ok(5)
  eventually("February is billed", fn() { up_to_date(app, feb) })
  eventually("nothing waits", fn() { waiting(app) == 0 })
  assert paused(app) == []
  assert turns(pool, "billing", "bill") == 9
  assert turns(pool, "contracts", "use") == 9
  io.println(
    "listener: after the repair one copy was resumed alone and five together, and billing took each version once",
  )
}

/// Each bill has the use that metering knows, and costs what it says.
fn up_to_date(app: Supplier, of: Int) -> Bool {
  use household <- list.all(households)
  case month(app, household, of), bill(app, household, of) {
    Some(Known(known, _)), Some(billed) ->
      billed.used.version == known.version
      && bill.total(billed) == 1000 + 30 * { known.day_kwh + known.night_kwh }
    None, _ | _, None | Some(reading.Missing), _ -> False
  }
}

fn paused(app: Supplier) -> List(Quarantined) {
  let assert Ok(items) = runtime.quarantined(app.stores.metering, 100)
  items
}

fn ids(items: List(Quarantined)) -> set.Set(String) {
  set.from_list(list.map(items, fn(item) { item.id }))
}

/// What metering has not delivered. It has no deadline here.
fn waiting(app: Supplier) -> Int {
  let assert Ok(backlog) = runtime.backlog(app.stores.metering)
  backlog.pending
}
