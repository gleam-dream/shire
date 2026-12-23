//// One household is erased from all three contexts, and another stays whole:
//// `gleam run -m erasure_postgres`. Nothing is erased while the grid operator has
//// an order or billing is owed an answer. A letter, a doubt, an overdue event and
//// a use are still under way when it begins. Then every table is looked through.

import billing
import billing/bill.{type Bill, Dispute, Heard, Pay}
import billing/postgres as bills
import billing/price.{Use}
import contracts/contract.{type Period}
import contracts/ids.{Household, OfferId, TariffId}
import contracts/month.{type Month, Month}
import contracts/offer.{type Offer, Accept, Save, Terms, Used}
import contracts/postgres as sales
import contracts/switch.{
  type Switch, AskingGrid, GoOn, GridAnswered, GridRefused, Switch, Switching,
  Withdraw,
}
import gleam/dynamic/decode
import gleam/erlang/process.{type Name}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/time/duration
import metering/meter.{Booked, Exchanged}
import metering/postgres as meters
import metering/reading.{Confirm, Known, Record}
import pog
import shire/error
import shire/runtime.{Erasure}
import supplier.{type Supplier}
import supplier/erasure.{Erased, Refused}
import trial.{accepted, eventually, feb, jan}

const gone = "Quarrington"

const stays = "Okonkwo"

pub fn main() -> Nil {
  let pool = trial.pool()
  let app = trial.open(pool)
  let contexts = erasure.contexts(app)
  let read = fn(id, command) {
    accepted(app.stores.metering, id, app.metering.reading, command)
  }
  let to_switch = fn(id, command) {
    accepted(app.stores.contracts, id, app.contracts.switch, command)
  }
  let to_bill = fn(id, command) {
    accepted(app.stores.billing, id, app.billing.bill, command)
  }

  trial.working(trial.stores(app), fn() {
    use household <- list.each([gone, stays])
    trial.moves_in(app, household)
    asks_for_a_switch(app, household)
    read(household <> "/jan", Record(household, jan, 200, 100))
    eventually("January is billed", fn() {
      trial.bill(app, household, jan) != None
    })
    to_bill(household <> "/doubt", Dispute(household, jan))
    to_bill(
      household <> "/paid",
      Pay(household, jan, household <> "/r", 10_000),
    )
    eventually("somebody goes to look", fn() {
      case trial.month(app, household, jan) {
        Some(Known(verifying:, ..)) -> verifying
        _ -> False
      }
    })
  })
  read(stays <> "/seen", Confirm(stays, jan))

  // The grid operator has the order, and may still carry it out, also when the
  // household has changed its mind. Nothing is erased before it has answered.
  to_switch("stays refused", GridAnswered(Household(stays), 1, GridRefused))
  let whole = rows(app, gone)
  let refused = erasure.pass(contexts, gone, under: _)
  assert refused("early/0") == Ok(Refused(by: "contracts"))
  to_switch("gone withdraws", Withdraw(Household(gone), 1))
  assert refused("early/1") == Ok(Refused(by: "contracts"))
  to_switch("gone refused", GridAnswered(Household(gone), 1, GridRefused))
  // Billing is owed an answer, and nothing is erased before it has it.
  assert refused("early/2") == Ok(Refused(by: "metering"))
  let rest = fn(rows: Rows) { #(rows.bills, rows.month, rows.periods) }
  assert rest(rows(app, gone)) == rest(whole)
  read(gone <> "/seen", Confirm(gone, jan))
  trial.settle(app)
  let other = #(named(pool, stays), rows(app, stays))

  // March has to be paid at once. Nobody has yet taken its letter, that it is
  // overdue, and that the household doubts it, or the use of February.
  let assert Ok(hasty) = billing.new(bills.ports(), duration.seconds(0))
  let assert Ok(store) = runtime.open(hasty.definition, pool)
  let heard = Heard(gone, feb + 1, Use(200, 100, 1))
  accepted(store, gone <> "/mar", hasty.bill, heard)
  let assert Ok(due) = runtime.ready(store, 10)
  let assert [fall_due] =
    list.filter(due, fn(ticket) { runtime.workflow(ticket) == "bill" })
  let assert Ok(_) = runtime.deliver(store, fall_due)
  to_bill(gone <> "/doubt 2", Dispute(gone, feb + 1))
  read(gone <> "/feb", Record(gone, feb, 200, 100))

  let assert Ok(first) = erasure.pass(contexts, gone, under: "erasure-17/1")
  assert !erasure.is_over(first)
  let assert Erased([
    #("contracts", Erasure(_, [], [])),
    #("metering", Erasure(_, [_], [])),
    #("billing", Erasure(_, [_, _, _], [])),
  ]) = first
  assert know_of_it(contexts) == []
  // The use of February comes to the other two after their rows were deleted.
  trial.settle(app)
  assert know_of_it(contexts) == ["contracts", "billing"]

  let passes = until_over(app, contexts, 2)
  assert named(pool, gone) == []
  assert #(named(pool, stays), rows(app, stays)) == other
  // Whoever sends an old command again changes nothing.
  assert runtime.submit(
      app.stores.metering,
      gone <> "/jan",
      app.metering.reading,
      Record(gone, jan, 200, 100),
    )
    == Error(error.Erased)
  assert named(pool, gone) == []
  io.println(
    "erasure: after "
    <> int.to_string(passes)
    <> " passes no table of the three contexts names the household, and the other one has all it had",
  )
}

/// It accepts an offer, gets its meter, and the grid operator is asked.
fn asks_for_a_switch(app: Supplier, name: String) -> Nil {
  let store = app.stores.contracts
  let #(household, offer) = #(Household(name), OfferId("night"))
  let to_offer = fn(id, command) {
    accepted(store, name <> id, app.contracts.offer, command)
  }
  let terms =
    Terms(TariffId("flat"), present: 1, offered: 1, months: [
      Used(Month(jan), 1),
    ])
  to_offer("/save", Save(household, offer, terms))
  to_offer("/accept", Accept(household, offer))
  eventually("a visit is booked", fn() {
    case runtime.read(app.stores.metering, meters.meter(_, name)) {
      Ok(Some(Booked(..))) -> True
      _ -> False
    }
  })
  let exchanged = Exchanged(name)
  accepted(app.stores.metering, name <> "/new", app.metering.meter, exchanged)
  use <- eventually("the grid operator is asked")
  let assert Ok(switch) = sales.stored_switch(store, household)
  switch == Some(Switch(1, AskingGrid(Switching(GoOn))))
}

/// The contexts that have rows of the household.
fn know_of_it(contexts: List(erasure.Context)) -> List(String) {
  use context <- list.filter_map(contexts)
  case context.look(gone) {
    Ok(#(True, _)) -> Ok(context.name)
    _ -> Error(Nil)
  }
}

/// Gives the number of the last pass.
fn until_over(
  app: Supplier,
  contexts: List(erasure.Context),
  number: Int,
) -> Int {
  let id = "erasure-17/" <> int.to_string(number)
  let assert Ok(pass) = erasure.pass(contexts, gone, under: id)
  case erasure.is_over(pass) {
    True -> number
    False if number < 6 -> {
      trial.settle(app)
      until_over(app, contexts, number + 1)
    }
    False -> panic as string.inspect(pass)
  }
}

type Rows {
  Rows(
    bills: List(#(Int, Bill)),
    month: Option(reading.Month),
    periods: List(Period),
    versions: List(#(Month, Int)),
    offer: Option(Offer),
    switch: Option(Switch),
  )
}

fn rows(app: Supplier, name: String) -> Rows {
  let #(store, household) = #(app.stores.contracts, Household(name))
  let assert Ok(bills) = bills.bills(app.stores.billing, name)
  let assert Ok(periods) = sales.periods(store, household)
  let assert Ok(versions) = sales.versions(store, household)
  let assert Ok(offer) = sales.stored_offer(store, household, OfferId("night"))
  let assert Ok(switch) = sales.stored_switch(store, household)
  let month = trial.month(app, name, jan)
  Rows(bills:, month:, periods:, versions:, offer:, switch:)
}

/// The tables with rows that name the household, and how many: see
/// `scripts/named.sql`.
fn named(pool: Name(pog.Message), household: String) -> List(#(String, Int)) {
  let row = {
    use name <- decode.field(0, decode.string)
    use holding <- decode.field(1, decode.int)
    decode.success(#(name, holding))
  }
  let assert Ok(found) =
    pog.query("SELECT name, holding FROM public.named($1)")
    |> pog.parameter(pog.text(household))
    |> pog.returning(row)
    |> pog.execute(pog.named_connection(pool))
  found.rows
}
