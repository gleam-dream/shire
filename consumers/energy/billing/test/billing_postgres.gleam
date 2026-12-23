//// The ports on PostgreSQL do what the ones in memory do, and the tables stop
//// a port that is wrong. Run in the database that `DATABASE_URL` names, with
//// this package's migrations and no rows: see `consumers/energy/run.sh`.

import billing.{type Billing, type Ports, Billing, Ports}
import billing/account.{type Started, type TariffStarted, AskDebt, TariffStarted}
import billing/bill.{
  type Bill, Answered, Billed, Confirmed, Dispute, Heard, Pay, Reprice,
}
import billing/memory
import billing/postgres
import billing/price.{type Tariff, Tariff, Use}
import billing/sql
import envoy
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/duration
import pog
import shire/conformance.{type Step, call, deliver, only_postgres}
import shire/error.{Constraint}
import shire/port.{type Postgres}
import shire/runtime.{type Store}
import shire/workflow.{type Address}

/// January 2026.
const jan = 24_312

const feb = 24_313

const mar = 24_314

const most = 2_147_483_647

const flat = Tariff("flat", 30_000, 30_000, 1000)

const night = Tariff("night", 34_000, 20_000, 1200)

/// Each step, and what it must come to on both stores. A household has 400
/// milliseconds to pay, so at most one bill is open whenever something is
/// delivered.
fn steps(app: Billing(mode)) -> List(#(Step, String)) {
  let Billing(account:, bill:, debt:, closing:, ..) = app
  let next = deliver(within: duration.seconds(5))
  let start = fn(id, month, tariff) {
    call(id, account, TariffStarted("h1", month, tariff))
  }
  let hear = fn(id, month, day, night, version) {
    call(id, bill, Heard("h1", month, Use(day, night, version)))
  }
  let pay = fn(id, month, reference, cents) {
    call(id, bill, Pay("h1", month, reference, cents))
  }
  let most_expensive = Tariff("most", most, most, most)
  [
    // The correction overtakes what it corrects, and both the tariff.
    #(hear("jan 2", jan, 200, 100, 2), "accepted Nil"),
    #(hear("jan 1", jan, 210, 100, 1), "refused Outdated"),
    #(pay("early", jan, "r1", 1), "refused NotBilled"),
    #(start("flat", jan, flat), "accepted Nil"),
    #(next, "accepted Nil"),
    #(start("again", jan, night), "refused AlreadyStarted"),
    #(call("debt before", debt, AskDebt("h1")), "accepted Clear"),
    // Nobody pays, and nobody listens to that.
    #(next, "accepted Nil"),
    #(next, "unheard"),
    #(call("debt 1", debt, AskDebt("h1")), "accepted Small(10000)"),
    #(call("debt 0", debt, AskDebt("h2")), "accepted Clear"),
    #(pay("part", jan, "r1", 4000), "accepted Nil"),
    #(pay("twice", jan, "r1", 4000), "refused KnownReference"),
    #(call("dispute", bill, Dispute("h1", jan)), "accepted Nil"),
    #(call("debt disputed", debt, AskDebt("h1")), "accepted Clear"),
    #(call("dispute 2", bill, Dispute("h1", jan)), "refused NotOpen"),
    #(call("verdict", bill, Answered("h1", jan, Confirmed)), "accepted Nil"),
    #(
      call("verdict 2", bill, Answered("h1", jan, Confirmed)),
      "refused NotDisputed",
    ),
    #(hear("jan 3", jan, 190, 100, 3), "accepted Nil"),
    #(pay("rest", jan, "r2", 6000), "accepted Nil"),
    #(call("same", bill, Reprice("h1", jan)), "refused Unchanged"),
    // A payment for one month does not pay another.
    #(hear("feb 1", feb, 100, 200, 1), "accepted Nil"),
    #(pay("feb twice", feb, "r2", 10_000), "refused KnownReference"),
    #(pay("feb", feb, "r3", 10_000), "accepted Nil"),
    #(start("night", feb, night), "accepted Nil"),
    #(next, "accepted Nil"),
    #(call("debt 2", debt, AskDebt("h1")), "accepted Clear"),
    // The largest numbers fit, and the next ones are refused.
    #(hear("mar 1", mar, most, most, 1), "accepted Nil"),
    #(call("stop", bill, Dispute("h1", mar)), "accepted Nil"),
    #(start("most", mar, most_expensive), "accepted Nil"),
    #(next, "accepted Nil"),
    #(call("verdict 3", bill, Answered("h1", mar, Confirmed)), "accepted Nil"),
    #(next, "accepted Nil"),
    #(next, "unheard"),
    #(pay("most paid", mar, "r4", most), "accepted Nil"),
    #(
      call("debt 3", debt, AskDebt("h1")),
      "accepted Large("
        <> int.to_string({ 2 * most * most + 500 } / 1000 - 1700)
        <> ")",
    ),
    #(pay("too much", mar, "r5", most + 1), "refused InvalidPayment"),
    #(hear("more", mar, most + 1, 0, 2), "refused InvalidUse"),
    #(hear("later", mar, 0, 0, most + 1), "refused InvalidUse"),
    #(hear("none", 24_315, 1, 1, 0), "refused InvalidUse"),
    #(hear("end", 120_000, 1, 1, 1), "refused InvalidMonth"),
    // A month that no column holds fails in `load`, before the rule refuses it.
    #(
      hear("past", most + 1, 1, 1, 1)
        |> only_postgres(fails: error.Port("a parameter does not fit int4")),
      "failed Port(\"a parameter does not fit int4\") on PostgreSQL alone",
    ),
    // Nothing of the household is left, so all of it can come again.
    #(call("closing", closing, "h1"), "accepted Nil"),
    #(hear("back", jan, 200, 100, 1), "accepted Nil"),
    #(start("flat back", jan, flat), "accepted Nil"),
    #(next, "accepted Nil"),
    #(pay("pay back", jan, "r1", 10_000), "accepted Nil"),
  ]
}

pub fn main() -> Nil {
  let name = process.new_name("billing")
  let assert Ok(url) = envoy.get("DATABASE_URL")
  let assert Ok(config) = pog.url_config(name, url)
  let assert Ok(_) = pog.start(config)
  both_stores_agree(name)
  the_tables_stop_a_wrong_port(name)
  the_past_is_what_is_overdue(name)
}

fn both_stores_agree(name: process.Name(pog.Message)) -> Nil {
  let to_pay = duration.milliseconds(400)
  let assert Ok(app) = billing.new(postgres.ports(), to_pay)
  let assert Ok(store) = runtime.open(app.definition, name)
  let assert Ok(model) = billing.new(memory.ports(), to_pay)
  let empty = runtime.memory(model.definition, memory.no_books())
  let #(ours, outcomes) = list.unzip(steps(app))
  let #(theirs, _) = list.unzip(steps(model))
  let read = fn(store) {
    let assert Ok(bills) = postgres.bills(store, "h1")
    bills
  }
  let model_read = fn(store) {
    let books: memory.Books = runtime.data(store)
    dict.to_list(books.bills)
    |> list.map(fn(entry) { #(entry.0.1, entry.1) })
    |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
  }
  let came =
    conformance.run(
      postgres: conformance.side(runtime.checked(store), read, ours),
      memory: conformance.side(runtime.checked(empty), model_read, theirs),
    )
  case came {
    Error(difference) -> panic as difference
    Ok(came) -> {
      use #(came, expected) <- list.each(list.zip(came, outcomes))
      let assert True = came == expected as { came <> ", not " <> expected }
      Nil
    }
  }
  io.println("billing: both stores came to the same after each step")
}

/// Ports that forget something, each with the constraint that it breaks.
fn the_tables_stop_a_wrong_port(name: process.Name(pog.Message)) -> Nil {
  let good = postgres.ports()
  let #(store, app) = opened(name, good)
  let hear = fn(version, day) { Heard("h2", jan, Use(day, 0, version)) }
  let start = TariffStarted("h2", _, flat)
  submitted(store, app.account, "h2 flat", start(jan))
  submitted(store, app.bill, "h2 jan", hear(1, 100))

  // It does not see the earlier lines, and bills the month from nothing again.
  let blind =
    port.postgres(
      load: fn(db, c) {
        use #(bill, tariff) <- result.map(postgres.load_bill(db, c))
        let bill = {
          use bill <- option.map(bill)
          let assert Billed(..) = bill
          Billed(..bill, lines: [])
        }
        #(bill, tariff)
      },
      save: postgres.save_bill,
    )
  let #(store, app) = opened(name, Ports(..good, bill: blind))
  assert runtime.submit(store, "wrong 1", app.bill, hear(2, 90))
    == Error(Constraint("lines_number_once"))

  // It issues a bill and forgets when it is due.
  let forgetful =
    port.postgres(
      load: postgres.load_bill,
      save: fn(db, s: port.Step(bill.Command, Option(Bill), Bill)) {
        let Use(day, night, version) = s.change.used
        let #(household, month) = #(s.command.household, s.command.month)
        port.wrote(
          db,
          sql.put_bill(_, household, month, day, night, version, sql.Issued, []),
          rows: 1,
        )
      },
    )
  let #(store, app) = opened(name, Ports(..good, bill: forgetful))
  assert runtime.submit(store, "wrong 2", app.bill, hear(2, 90))
    == Error(Constraint("bills_due_if_open"))

  // It does not see that a tariff has started in this month.
  let careless =
    port.postgres(
      load: fn(_, _) { Ok(#(None, [])) },
      save: fn(db, s: port.Step(TariffStarted, Option(Tariff), Started)) {
        let Tariff(name, day, night, fee) = s.change.tariff
        port.wrote(
          db,
          sql.add_period(
            _,
            s.command.household,
            s.command.month,
            name,
            day,
            night,
            fee,
          ),
          rows: 1,
        )
      },
    )
  let #(store, app) = opened(name, Ports(..good, account: careless))
  assert runtime.submit(store, "wrong 3", app.account, start(jan))
    == Error(Constraint("periods_one_a_month"))

  // None of them kept anything.
  let assert Ok([#(_, bill)]) = postgres.bills(store, "h2")
  assert bill.used == Use(100, 0, 1)
  assert bill.total(bill) == 4000
  io.println("billing: the tables stopped three wrong ports")
}

/// `event.import_past` is given each bill that is overdue, once.
fn the_past_is_what_is_overdue(name: process.Name(pog.Message)) -> Nil {
  let assert Ok(app) = billing.new(postgres.ports(), duration.seconds(0))
  let assert Ok(store) = runtime.open(app.definition, name)
  let months = [#("h3", jan), #("h3", feb), #("h4", jan)]
  {
    use #(household, month) <- list.each(months)
    let id = household <> int.to_string(month)
    submitted(store, app.account, id, TariffStarted(household, month, flat))
    submitted(store, app.bill, id <> "u", Heard(household, month, Use(1, 1, 1)))
  }
  // These deadlines are due at once. `h1` has paid, and `h2` has time.
  let assert Ok(ready) = runtime.ready(store, 100)
  {
    use ticket <- list.each(ready)
    case runtime.workflow(ticket) {
      "bill" -> {
        let assert Ok(_) = runtime.deliver(store, ticket)
        Nil
      }
      _ -> Nil
    }
  }
  let page = fn(after) {
    let assert Ok(page) = runtime.read(store, postgres.overdue(_, after))
    page
  }
  let all = page(None)
  assert list.map(all, fn(overdue) { #(overdue.household, overdue.month) })
    == months
  let assert [first, ..rest] = all
  let assert Ok(last) = list.last(all)
  assert page(Some(first)) == rest
  assert page(Some(last)) == []
  io.println("billing: the past has each bill that is overdue, once")
}

fn opened(
  name: process.Name(pog.Message),
  ports: Ports(Postgres),
) -> #(Store(Postgres), Billing(Postgres)) {
  let assert Ok(app) = billing.new(ports, billing.to_pay())
  let assert Ok(store) = runtime.open(app.definition, name)
  #(store, app)
}

fn submitted(
  store: Store(Postgres),
  address: Address(c, a, r),
  id: String,
  command: c,
) -> Nil {
  let assert Ok(#(_, runtime.Accepted(_))) =
    runtime.submit(store, id, address, command)
  Nil
}
