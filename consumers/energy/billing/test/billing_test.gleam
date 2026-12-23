import billing.{type Billing}
import billing/account.{
  AlreadyStarted, AskDebt, Clear, InvalidTariff, Large, Small, TariffStarted,
}
import billing/bill.{
  type Bill, type Letter, Answered, Bill, Billed, CannotTell, Changed, Confirmed,
  Correction, CreditNote, Dispute, Disputed, Heard, Issued, KnownReference, Line,
  Overdue, Paid, Pay, Waiting,
}
import billing/memory.{type Books}
import billing/price.{Tariff, Use, price}
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import gleeunit
import shire/codec
import shire/context
import shire/link
import shire/port.{type Memory}
import shire/runtime.{type Outcome, type Store, Accepted, Refused}
import shire/schedule.{type Run}
import shire/simulation
import shire/workflow.{type Address}

pub fn main() -> Nil {
  gleeunit.main()
}

/// January 2026.
const jan = 24_312

const feb = 24_313

const mar = 24_314

/// 30 cents for a kWh, and 10 euros a month.
const flat = Tariff("flat", 30_000, 30_000, 1000)

/// 34 cents by day and 20 by night, and 12 euros a month.
const night = Tariff("night", 34_000, 20_000, 1200)

// --- the price -----------------------------------------------------------------

pub fn a_price_is_rounded_once_test() {
  assert price(Use(200, 100, 1), flat) == 10_000
  assert price(Use(200, 100, 1), night) == 10_000
  // Four tenths and four tenths of a cent are one, and rounded apart nothing.
  assert price(Use(1, 1, 1), Tariff("t", 400, 400, 0)) == 1
  assert price(Use(1, 0, 1), Tariff("t", 499, 0, 7)) == 7
  assert price(Use(1, 0, 1), Tariff("t", 500, 0, 7)) == 8
  assert price(Use(0, 0, 1), flat) == 1000
}

// --- one bill --------------------------------------------------------------------

type Kept =
  Store(Memory(Books))

fn day(n: Int) -> Timestamp {
  timestamp.add(timestamp.unix_epoch, duration.hours(24 * n))
}

fn begin() -> #(Billing(Memory(Books)), Kept) {
  let assert Ok(app) = billing.new(memory.ports(), billing.to_pay())
  let store = runtime.memory(app.definition, memory.no_books())
  #(app, runtime.checked(store))
}

/// The same command twice is another submission.
fn submit(
  store: Kept,
  address: Address(c, a, r),
  command: c,
  expected: Outcome(a, r),
) -> Kept {
  let assert Ok(now) = runtime.now(store)
  let id = string.inspect(#(now, command))
  let assert Ok(#(store, came)) = runtime.submit(store, id, address, command)
  assert #(command, came) == #(command, expected)
  store |> wake
}

/// Deliver what is due inside the context, and leave what goes out.
fn wake(store: Kept) -> Kept {
  let assert Ok(ready) = runtime.ready(store, 100)
  case list.find(ready, fn(ticket) { runtime.workflow(ticket) == "bill" }) {
    Error(Nil) -> store
    Ok(ticket) -> {
      let assert Ok(#(store, _)) = runtime.deliver(store, ticket)
      wake(store)
    }
  }
}

fn wait(store: Kept, until: Timestamp) -> Kept {
  let assert Ok(store) = runtime.at(store, until)
  wake(store)
}

fn bill(store: Kept, month: Int) -> Bill {
  let assert Ok(bill) = dict.get(runtime.data(store).bills, #("h", month))
  bill
}

fn start(month: Int, tariff: price.Tariff) {
  TariffStarted("h", month, tariff)
}

fn heard(month: Int, day_kwh: Int, night_kwh: Int, version: Int) {
  Heard("h", month, Use(day_kwh, night_kwh, version))
}

/// January is billed on day 0: 200 and 100 kWh for 100 euros.
fn billed() -> #(Billing(Memory(Books)), Kept) {
  let #(app, store) = begin()
  let store =
    submit(store, app.account, start(jan, flat), Accepted(Nil))
    |> submit(app.bill, heard(jan, 200, 100, 1), Accepted(Nil))
  #(app, store)
}

const first = Line(1, "flat", 10_000)

pub fn a_bill_needs_a_use_and_a_tariff_in_any_order_test() {
  let #(_, store) = billed()
  let expected =
    Billed(Use(200, 100, 1), [first], paid: 0, stage: Issued(day(14)))
  assert bill(store, jan) == expected

  let #(app, store) = begin()
  let store = submit(store, app.bill, heard(jan, 200, 100, 1), Accepted(Nil))
  assert bill(store, jan) == Waiting(Use(200, 100, 1))
  // A tariff from February on is not January's.
  let store = submit(store, app.account, start(feb, night), Accepted(Nil))
  assert bill(store, jan) == Waiting(Use(200, 100, 1))
  let store = submit(store, app.account, start(jan, flat), Accepted(Nil))
  assert bill(store, jan) == expected
}

pub fn an_older_version_changes_nothing_test() {
  let #(app, store) = begin()
  // The corrections overtake each other, first without a tariff.
  let store =
    submit(store, app.bill, heard(jan, 190, 100, 2), Accepted(Nil))
    |> submit(app.bill, heard(jan, 200, 100, 1), Refused(bill.Outdated))
    |> submit(app.account, start(jan, flat), Accepted(Nil))
    |> submit(app.bill, heard(jan, 170, 100, 4), Accepted(Nil))
    |> submit(app.bill, heard(jan, 180, 100, 3), Refused(bill.Outdated))
  assert bill(store, jan)
    == Billed(
      Use(170, 100, 4),
      [Line(2, "flat", 9700), Line(4, "flat", -600)],
      paid: 0,
      stage: Issued(day(14)),
    )
}

pub fn a_correction_of_an_open_bill_gives_the_whole_time_again_test() {
  let #(app, store) = billed()
  let store =
    wait(store, day(10))
    |> submit(app.bill, heard(jan, 190, 100, 2), Accepted(Nil))
  let lines = [first, Line(2, "flat", -300)]
  assert bill(store, jan)
    == Billed(Use(190, 100, 2), lines, paid: 0, stage: Issued(day(24)))
  // The deadline has moved with it.
  let assert Billed(stage: Issued(_), ..) = bill(wait(store, day(23)), jan)
  let assert Billed(stage: Overdue(_), ..) = bill(wait(store, day(24)), jan)
}

pub fn a_new_version_at_the_same_price_adds_no_line_test() {
  let #(app, store) = billed()
  let store =
    wait(store, day(10))
    |> submit(app.bill, heard(jan, 100, 200, 2), Accepted(Nil))
  assert bill(store, jan)
    == Billed(Use(100, 200, 2), [first], paid: 0, stage: Issued(day(14)))
}

pub fn a_correction_of_a_paid_bill_test() {
  let #(app, store) = billed()
  let paid = submit(store, app.bill, Pay("h", jan, "r1", 10_000), Accepted(Nil))
  let assert Billed(stage: Paid, ..) = bill(paid, jan)
  // Cheaper: the household has a credit.
  let cheaper = submit(paid, app.bill, heard(jan, 190, 100, 2), Accepted(Nil))
  assert bill.owed(bill(cheaper, jan)) == -300
  let assert Billed(stage: Paid, ..) = bill(cheaper, jan)
  // Dearer: the rest is due.
  let dearer =
    wait(paid, day(30))
    |> submit(app.bill, heard(jan, 210, 100, 2), Accepted(Nil))
  assert bill(dearer, jan)
    == Billed(
      Use(210, 100, 2),
      [first, Line(2, "flat", 300)],
      paid: 10_000,
      stage: Issued(day(44)),
    )
}

pub fn a_correction_of_a_disputed_bill_test() {
  let #(app, store) = billed()
  let store =
    submit(store, app.bill, Dispute("h", jan), Accepted(Nil))
    |> submit(app.bill, heard(jan, 190, 100, 2), Accepted(Nil))
  let lines = [first, Line(2, "flat", -300)]
  assert bill(store, jan)
    == Billed(Use(190, 100, 2), lines, paid: 0, stage: Disputed)
  // The verdict sets the time going again, for what the bill is now.
  let store =
    wait(store, day(40))
    |> submit(app.bill, Answered("h", jan, Changed(2)), Accepted(Nil))
  assert bill(store, jan)
    == Billed(Use(190, 100, 2), lines, paid: 0, stage: Issued(day(54)))
}

pub fn a_tariff_that_arrives_late_corrects_its_months_test() {
  let #(app, store) = billed()
  let store =
    submit(store, app.bill, heard(feb, 100, 200, 1), Accepted(Nil))
    |> submit(app.bill, Pay("h", feb, "r1", 10_000), Accepted(Nil))
    |> submit(app.bill, heard(mar, 100, 200, 1), Accepted(Nil))
    |> submit(app.account, start(feb, night), Accepted(Nil))
  // 34 and 40 euros, and 12 for the month.
  let lines = [first, Line(1, "night", -1400)]
  let used = Use(100, 200, 1)
  assert bill(store, jan)
    == Billed(Use(200, 100, 1), [first], paid: 0, stage: Issued(day(14)))
  assert bill(store, feb) == Billed(used, lines, paid: 10_000, stage: Paid)
  assert bill(store, mar)
    == Billed(used, lines, paid: 0, stage: Issued(day(14)))
}

pub fn tariffs_may_arrive_in_the_wrong_order_test() {
  let #(app, store) = begin()
  let store =
    submit(store, app.account, start(mar, night), Accepted(Nil))
    |> submit(app.bill, heard(feb, 200, 100, 1), Accepted(Nil))
    |> submit(app.bill, heard(mar, 100, 200, 1), Accepted(Nil))
    |> submit(app.account, start(jan, flat), Accepted(Nil))
    |> submit(app.account, start(jan, night), Refused(AlreadyStarted))
  assert bill.lines(bill(store, feb)) == [first]
  assert bill.lines(bill(store, mar)) == [Line(1, "night", 8600)]
}

// --- money -------------------------------------------------------------------------

pub fn a_reference_is_recorded_once_test() {
  let #(app, store) = billed()
  let store =
    submit(store, app.bill, heard(feb, 200, 100, 1), Accepted(Nil))
    |> submit(app.bill, Pay("h", jan, "r1", 4000), Accepted(Nil))
    |> submit(app.bill, Pay("h", jan, "r1", 6000), Refused(KnownReference))
    |> submit(app.bill, Pay("h", feb, "r1", 4000), Refused(KnownReference))
  let assert Billed(paid: 4000, stage: Issued(_), ..) = bill(store, jan)
  let assert Billed(paid: 0, stage: Issued(_), ..) = bill(store, feb)
  // More than is owed stays as a credit.
  let store = submit(store, app.bill, Pay("h", jan, "r2", 6500), Accepted(Nil))
  let assert Billed(paid: 10_500, stage: Paid, ..) = bill(store, jan)
}

pub fn a_debt_is_what_is_overdue_test() {
  let #(app, store) = billed()
  let ask = AskDebt("h")
  submit(store, app.debt, AskDebt("x"), Accepted(Clear))
  // A bill within its time is none, and neither is one in dispute.
  |> submit(app.debt, ask, Accepted(Clear))
  |> wait(day(14))
  |> submit(app.debt, ask, Accepted(Small(10_000)))
  |> submit(app.bill, Dispute("h", jan), Accepted(Nil))
  |> wait(day(15))
  |> submit(app.debt, ask, Accepted(Clear))
  |> submit(app.bill, Answered("h", jan, Confirmed), Accepted(Nil))
  |> submit(app.bill, heard(feb, 200, 100, 1), Accepted(Nil))
  |> submit(app.bill, heard(mar, 0, 0, 1), Accepted(Nil))
  |> wait(day(29))
  |> submit(app.debt, ask, Accepted(Large(21_000)))
  |> submit(app.bill, Pay("h", mar, "r1", 1000), Accepted(Nil))
  |> wait(day(30))
  |> submit(app.debt, ask, Accepted(Small(account.small_debt)))
  // A credit of one month counts for another.
  |> submit(app.bill, Pay("h", jan, "r2", 20_000), Accepted(Nil))
  |> wait(day(31))
  |> submit(app.debt, ask, Accepted(Clear))
}

pub fn numbers_that_make_no_sense_are_refused_test() {
  let #(app, store) = billed()
  let most = 2_147_483_647
  let wrong = Tariff("wrong", 1, 1, _)
  store
  |> submit(app.bill, heard(-1, 1, 1, 1), Refused(bill.InvalidMonth))
  |> submit(app.bill, heard(120_000, 1, 1, 1), Refused(bill.InvalidMonth))
  |> submit(app.bill, heard(feb, -1, 1, 1), Refused(bill.InvalidUse))
  |> submit(app.bill, heard(feb, 1, 1, 0), Refused(bill.InvalidUse))
  |> submit(app.bill, heard(feb, 1, most + 1, 1), Refused(bill.InvalidUse))
  |> submit(app.bill, Pay("h", jan, "r", 0), Refused(bill.InvalidPayment))
  |> submit(app.bill, Pay("h", jan, "r", -1), Refused(bill.InvalidPayment))
  |> submit(app.bill, Pay("h", feb, "r", 1), Refused(bill.NotBilled))
  |> submit(app.account, start(-1, flat), Refused(account.InvalidMonth))
  |> submit(app.account, start(feb, wrong(-1)), Refused(InvalidTariff))
  |> submit(app.account, start(feb, wrong(most + 1)), Refused(InvalidTariff))
}

// --- time ----------------------------------------------------------------------------

pub fn a_dispute_asks_metering_once_test() {
  let #(app, store) = billed()
  let asked = fn(store) {
    let assert Ok(ready) = runtime.ready(store, 100)
    list.count(ready, fn(ticket) { runtime.workflow(ticket) == "doubts" })
  }
  assert asked(store) == 0
  let store = submit(store, app.bill, Dispute("h", jan), Accepted(Nil))
  assert asked(store) == 1
  // What happens meanwhile is no second question.
  let store =
    submit(store, app.bill, heard(jan, 190, 100, 2), Accepted(Nil))
    |> submit(app.bill, Pay("h", jan, "r1", 100), Accepted(Nil))
  assert asked(store) == 1
}

/// How often `payment_overdue` is queued.
fn announced(store: Kept) -> Int {
  let assert Ok(ready) = runtime.ready(store, 100)
  list.count(ready, fn(ticket) {
    !list.contains(["bill", "letters", "doubts"], runtime.workflow(ticket))
  })
}

/// No deadline is left, however long one waits.
fn nothing_due(store: Kept) -> Nil {
  let assert Ok(store) = runtime.at(store, day(9999))
  let assert Ok(ready) = runtime.ready(store, 100)
  assert !list.any(ready, fn(ticket) { runtime.workflow(ticket) == "bill" })
}

pub fn a_bill_is_overdue_after_two_weeks_test() {
  let #(app, store) = billed()
  let early = timestamp.add(day(14), duration.milliseconds(-1))
  let assert Billed(stage: Issued(_), ..) = bill(wait(store, early), jan)
  let late = wait(store, day(14))
  let assert Billed(stage: Overdue(_), ..) = bill(late, jan)
  assert announced(late) == 1
  let paid = submit(late, app.bill, Pay("h", jan, "r1", 10_000), Accepted(Nil))
  let assert Billed(stage: Paid, ..) = bill(paid, jan)
  // A bill that is paid in time never is.
  submit(store, app.bill, Pay("h", jan, "r1", 10_000), Accepted(Nil))
  |> nothing_due
}

pub fn a_dispute_stops_the_time_until_the_verdict_test() {
  let #(app, store) = billed()
  let dispute = Dispute("h", jan)
  let store =
    submit(store, app.bill, dispute, Accepted(Nil))
    |> wait(day(50))
  let assert Billed(stage: Disputed, ..) = bill(store, jan)
  nothing_due(store)
  let store =
    submit(store, app.bill, dispute, Refused(bill.NotOpen))
    |> submit(app.bill, Answered("h", jan, CannotTell), Accepted(Nil))
    |> submit(
      app.bill,
      Answered("h", jan, Confirmed),
      Refused(bill.NotDisputed),
    )
  let assert Billed(stage: Issued(due), ..) = bill(store, jan)
  assert due == day(64)
  // Overdue, disputed and overdue again: each time is announced.
  let store =
    wait(store, day(64))
    |> submit(app.bill, dispute, Accepted(Nil))
    |> submit(app.bill, Answered("h", jan, Confirmed), Accepted(Nil))
    |> wait(day(78))
  assert announced(store) == 2
}

pub fn a_disputed_bill_that_was_paid_ends_as_paid_test() {
  let #(app, store) = billed()
  let store =
    submit(store, app.bill, Dispute("h", jan), Accepted(Nil))
    |> submit(app.bill, Pay("h", jan, "r1", 10_000), Accepted(Nil))
  // Metering still owes its answer, and there is no second question before it.
  let assert Billed(stage: Disputed, ..) = bill(store, jan)
  let store =
    submit(store, app.bill, Answered("h", jan, Confirmed), Accepted(Nil))
  let assert Billed(stage: Paid, ..) = bill(store, jan)
}

// --- a simulation of a year -------------------------------------------------------------

/// What twelve months cost under a tariff, by the rules above and with nothing
/// delivered.
fn year(tariff: price.Tariff) -> Int {
  let assert Ok(app) = billing.new(memory.ports(), billing.to_pay())
  let empty = runtime.memory(app.definition, memory.no_books())
  let assert Ok(#(store, Accepted(Nil))) =
    runtime.submit(empty, "tariff", app.account, start(jan, tariff))
  let store = {
    use store, month <- list.fold(numbers(12), store)
    let id = int.to_string(month)
    let used = heard(jan + month, 100 + 10 * month, 200, 1)
    let assert Ok(#(store, Accepted(Nil))) =
      runtime.submit(store, id, app.bill, used)
    store
  }
  dict.values(runtime.data(store).bills) |> list.map(bill.total) |> int.sum
}

pub fn a_year_is_compared_under_two_tariffs_test() {
  assert year(flat) == 12 * { 1000 + 9000 } + 66 * 300
  assert year(night) == 12 * { 1200 + 3400 + 4000 } + 66 * 340
}

/// From 0 on.
fn numbers(count: Int) -> List(Int) {
  list.repeat(Nil, count) |> list.index_map(fn(_, n) { n })
}

// --- any order ---------------------------------------------------------------------------

type World {
  World(books: Books, post: List(Letter))
}

/// A context that takes the letters, the last one first.
fn post() {
  let #(ctx, take) =
    workflow.apart(
      context.new("post") |> context.revision(1),
      "take",
      identity: codec.unit,
      command: bill.letter(),
      key: fn(_) { Nil },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let taking =
    workflow.define(
      take,
      port.memory(load: fn(_, _) { #(Nil, Nil) }, save: fn(post, s) {
        [s.change, ..post]
      }),
      decide: fn(_, _, letter, _) { workflow.Accept(Nil, letter) },
      evolve: fn(_, _) { Nil },
      react: fn(_, _) { [] },
    )
  let assert Ok(definition) = ctx |> context.workflow(taking) |> context.build
  #(definition, take)
}

/// After every turn: a bill is paid exactly if nothing is owed.
fn always(world: World) -> Result(Nil, String) {
  use #(_, bill) <- list.try_each(dict.to_list(world.books.bills))
  case bill {
    Waiting(_) | Billed(stage: Disputed, ..) -> Ok(Nil)
    Billed(stage:, ..) ->
      case { stage == Paid } == { bill.owed(bill) <= 0 } {
        True -> Ok(Nil)
        False -> Error("a bill is paid and open")
      }
  }
}

/// When nothing is due: every bill has the price of its use and tariff.
fn idle(world: World) -> Result(Nil, String) {
  use #(#(household, month), bill) <- list.try_each(dict.to_list(
    world.books.bills,
  ))
  case memory.tariff(world.books, household, month), bill {
    None, Waiting(_) -> Ok(Nil)
    Some(tariff), Billed(used:, ..) ->
      case bill.total(bill) == price(used, tariff) {
        True -> Ok(Nil)
        False -> Error("the lines do not add up to the price")
      }
    _, _ -> Error("a bill waits for a tariff that has started")
  }
}

/// At the end every letter has arrived, and no bill is still within its time.
fn settled(world: World) -> Result(Nil, String) {
  let said =
    list.map(world.post, fn(letter) {
      case letter {
        Bill(cents:, ..) | Correction(cents:, ..) -> cents
        CreditNote(..) -> 0
      }
    })
  let bills = dict.values(world.books.bills)
  use _ <- result.try(
    case int.sum(said) == int.sum(list.map(bills, bill.total)) {
      True -> Ok(Nil)
      False -> Error("the letters do not add up to the bills")
    },
  )
  use bill <- list.try_each(bills)
  case bill {
    Billed(stage: Issued(_), ..) -> Error("an open bill was forgotten")
    _ -> Ok(Nil)
  }
}

/// Take many orders of these calls and of what follows them.
fn explored(
  app: Billing(Memory(Books)),
  store: Kept,
  calls: List(simulation.Call),
  always: fn(World) -> Result(Nil, String),
) -> List(Run(World)) {
  let #(post, take) = post()
  let assert Ok(sim) =
    simulation.new(
      world: World(memory.no_books(), []),
      contexts: [
        simulation.context(store, fn(world, store) {
          World(..world, books: runtime.data(store))
        }),
        simulation.context(runtime.memory(post, []), fn(world, store) {
          World(..world, post: runtime.data(store))
        }),
      ],
      links: [
        link.forward(from: app.letters, to: take, command: fn(letter) { letter }),
        simulation.outside(app.doubts),
      ],
      calls:,
      always:,
      idle:,
      settled:,
    )
  use seed <- list.map(numbers(400))
  case simulation.explore(sim, seed, 60) {
    Ok(run) -> run
    Error(failure) -> panic as schedule.show(failure)
  }
}

pub fn a_credit_note_follows_its_correction_test() {
  let #(app, store) = billed()
  let store =
    submit(store, app.bill, Pay("h", jan, "r1", 10_000), Accepted(Nil))
  let cheaper = heard(jan, 190, 100, 2)
  let runs = {
    use world: World <- explored(app, store, [
      simulation.call("cheaper", app.bill, cheaper),
    ])
    let has = list.contains(world.post, _)
    case has(CreditNote("h", jan, 300)), has(Correction("h", jan, -300)) {
      True, False -> Error("a credit note came before its correction")
      _, _ -> Ok(Nil)
    }
  }
  assert list.any(runs, fn(run) { list.length(run.world.post) == 3 })
}

pub fn the_lines_add_up_in_any_order_test() {
  let #(app, store) = begin()
  let bill = fn(id, command) { simulation.call(id, app.bill, command) }
  let account = fn(id, command) { simulation.call(id, app.account, command) }
  let calls = [
    account("flat", start(jan, flat)),
    account("night", start(feb, night)),
    bill("jan 1", heard(jan, 200, 100, 1)),
    bill("jan 2", heard(jan, 150, 100, 2)),
    bill("jan 3", heard(jan, 180, 100, 3)),
    bill("feb 1", heard(feb, 100, 200, 1)),
    bill("feb 2", heard(feb, 90, 200, 2)),
    bill("pay jan", Pay("h", jan, "r1", 9000)),
    bill("pay feb", Pay("h", feb, "r2", 8600)),
    bill("pay again", Pay("h", feb, "r1", 9000)),
    bill("dispute", Dispute("h", jan)),
    bill("dispute 2", Dispute("h", jan)),
    bill("verdict", Answered("h", jan, Confirmed)),
  ]
  let runs = explored(app, store, calls, always)
  // Runs that never came to these would prove nothing.
  use outcome <- list.each([
    "refused Outdated", "refused Unchanged", "refused KnownReference",
    "refused NotOpen", "refused NotDisputed", "refused NotBilled",
  ])
  assert #(outcome, list.any(runs, came(_, outcome))) == #(outcome, True)
}

fn came(run: Run(w), outcome: String) -> Bool {
  use frame <- list.any(run.trace)
  use commit <- list.any(frame.commits)
  commit.outcome == outcome
}
