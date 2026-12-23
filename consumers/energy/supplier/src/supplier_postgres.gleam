//// The three contexts on the database that `DATABASE_URL` names, which
//// `supplier/migrate` has migrated: `gleam run -m supplier_postgres`.

import billing/bill.{
  type Letter, Bill, Billed, Correction, Dispute, Disputed, Heard, Issued, Line,
}
import billing/postgres as bills
import billing/price.{Use}
import contracts/contract.{Begin}
import contracts/ids.{Household, TariffId}
import contracts/month.{Month}
import contracts/postgres as sales
import contracts/tariff.{Open, Prices}
import envoy
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/list
import gleam/option.{type Option, Some}
import gleam/time/duration
import metering/meter.{Install}
import metering/postgres as meters
import metering/reading.{
  type Month, CannotTell, Confirm, Correct, Corrected, Expect, Known, Missing,
  Reading, Record,
}
import pog
import shire/runtime.{type Store, Accepted}
import shire/workflow.{type Address}
import supplier.{type Supplier}

/// January 2026.
const jan = 24_312

const feb = 24_313

/// January 2100: nobody estimates it while this runs.
const later = 25_200

pub fn main() -> Nil {
  let name = process.new_name("supplier")
  let assert Ok(url) = envoy.get("DATABASE_URL")
  let assert Ok(config) = pog.url_config(name, url)
  let assert Ok(_) = pog.start(config)
  let post = process.new_subject()
  // Nothing is killed here, so what this process has got is kept.
  let assert Ok(app) =
    supplier.open(
      name,
      supplier.waits(),
      post: fn(_, letter) { Ok(process.send(post, letter)) },
      order: fn(_, _) { panic as "nobody switches here" },
    )
  let assert Ok(_) = supplier.start(app, poll: duration.milliseconds(50))

  accepted(app.stores.metering, "h1", app.metering.meter, Install("h1", False))
  accepted(app.stores.metering, "h2", app.metering.meter, Install("h2", True))
  let pool = pog.named_connection(name)
  each_version_reaches_both(app, pool)
  a_dispute_is_answered(app)
  letters_are_collected(post)
  a_month_starts_once(app, pool)
}

/// Recorded, sent once more under the same ID, and corrected.
fn each_version_reaches_both(app: Supplier, pool: pog.Connection) -> Nil {
  let read = fn(id, command) {
    accepted(app.stores.metering, id, app.metering.reading, command)
  }
  let flat = TariffId("flat")
  let open = Open(flat, Prices(day: 30_000, night: 30_000, monthly_fee: 1000))
  accepted(app.stores.contracts, "flat", app.contracts.tariff, open)
  let begin = Begin(Household("h1"), flat, Month(jan))
  accepted(app.stores.contracts, "begin", app.contracts.contract, begin)
  eventually("billing has the tariff", fn() {
    turns(pool, "billing", "account") == 1
  })
  let both_have = fn(version) {
    eventually("both listeners have a version", fn() {
      let known = sales.versions(app.stores.contracts, Household("h1"))
      let billed = option.map(bill(app, jan), fn(bill) { bill.used.version })
      known == Ok([#(Month(jan), version)]) && billed == Some(version)
    })
  }
  read("jan", Record("h1", jan, 210, 100))
  read("jan", Record("h1", jan, 210, 100))
  both_have(1)
  read("fixed", Correct("h1", jan, 190, 100))
  both_have(2)
  let assert Some(Billed(Use(190, 100, _), lines, 0, Issued(_))) =
    bill(app, jan)
  assert lines == [Line(1, "flat", 10_300), Line(2, "flat", -600)]
  assert month(app, "h1", jan)
    == Some(Known(Reading(190, 100, Corrected, version: 2), False))
  assert turns(pool, "contracts", "use") == 2
  assert turns(pool, "billing", "bill") == 2
  io.println(
    "postgres: a month that was recorded, recorded again under the same ID and corrected reached each listener as two events",
  )
}

fn a_dispute_is_answered(app: Supplier) -> Nil {
  let to_bill = fn(id, command) {
    accepted(app.stores.billing, id, app.billing.bill, command)
  }
  to_bill("dispute", Dispute("h1", jan))
  eventually("metering is asked", fn() {
    let assert Some(Known(_, verifying)) = month(app, "h1", jan)
    verifying
  })
  let assert Some(Billed(stage: Disputed, ..)) = bill(app, jan)
  accepted(
    app.stores.metering,
    "seen",
    app.metering.reading,
    Confirm("h1", jan),
  )
  eventually("the bill is due again", fn() { is_issued(app, jan) })

  // Metering refuses the question, because it does not have this month.
  to_bill("feb", Heard("h1", feb, Use(1, 1, version: 1)))
  to_bill("dispute feb", Dispute("h1", feb))
  eventually("a refusal is an answer", fn() { is_issued(app, feb) })
  io.println(
    "postgres: a dispute was answered when somebody had looked, and one about an unknown month at once",
  )
}

fn letters_are_collected(post: Subject(Letter)) -> Nil {
  let take = fn() {
    let assert Ok(letter) = process.receive(post, within: 10_000)
    letter
  }
  assert take() == Bill("h1", jan, 10_300)
  assert take() == Correction("h1", jan, -600)
  assert take() == Bill("h1", feb, 1060)
  assert process.receive(post, within: 200) == Error(Nil)
  io.println("postgres: each letter was posted once, in order")
}

fn a_month_starts_once(app: Supplier, pool: pog.Connection) -> Nil {
  let asked = fn(households) {
    Ok(list.map(households, fn(h) { #(h, Accepted(CannotTell)) }))
  }
  assert supplier.expect_month(app, later) == asked(["h1", "h2"])
  assert month(app, "h1", later) == Some(Missing)
  assert month(app, "h2", later) == Some(Missing)
  let before = turns(pool, "metering", "reading")
  assert supplier.expect_month(app, later) == asked(["h1", "h2"])
  assert turns(pool, "metering", "reading") == before

  // The next month is another one, and under another ID the same is refused.
  assert supplier.expect_month(app, later + 1) == asked(["h1", "h2"])
  let assert Ok(#(_, runtime.Refused(reading.AlreadyExpected))) =
    runtime.submit(
      app.stores.metering,
      "by hand",
      app.metering.reading,
      Expect("h1", later),
    )
  accepted(app.stores.metering, "h3", app.metering.meter, Install("h3", False))
  assert supplier.expect_month(app, later) == asked(["h1", "h2", "h3"])
  assert month(app, "h3", later) == Some(Missing)
  io.println(
    "postgres: a month was started twice and changed nothing the second time",
  )
}

fn accepted(
  store: Store(m),
  id: String,
  address: Address(c, a, r),
  command: c,
) -> Nil {
  let assert Ok(#(_, Accepted(_))) = runtime.submit(store, id, address, command)
  Nil
}

fn month(app: Supplier, household: String, month: Int) -> Option(Month) {
  let assert Ok(month) =
    runtime.read(app.stores.metering, meters.month(_, household, month))
  month
}

fn bill(app: Supplier, month: Int) -> Option(bill.Bill) {
  let assert Ok(bill) =
    runtime.read(app.stores.billing, bills.bill(_, "h1", month))
  bill
}

fn is_issued(app: Supplier, month: Int) -> Bool {
  case bill(app, month) {
    Some(Billed(stage: Issued(_), ..)) -> True
    _ -> False
  }
}

/// The workers have ten seconds.
fn eventually(what: String, holds: fn() -> Bool) -> Nil {
  wait(what, holds, 200)
}

fn wait(what: String, holds: fn() -> Bool, tries: Int) -> Nil {
  case holds() {
    True -> Nil
    False if tries > 0 -> {
      process.sleep(50)
      wait(what, holds, tries - 1)
    }
    False -> panic as { "not after ten seconds: " <> what }
  }
}

/// How many turns a workflow has recorded. An application has no need to ask.
fn turns(pool: pog.Connection, context: String, workflow: String) -> Int {
  let assert Ok(pog.Returned(rows: [count], ..)) =
    pog.query(
      "SELECT count(*) FROM " <> context <> ".shire_journal WHERE machine = $1",
    )
    |> pog.parameter(pog.text(workflow))
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(pool)
  count
}
