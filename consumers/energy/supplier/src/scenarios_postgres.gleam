//// What happens to eleven households that try another tariff. The three contexts
//// run together on the database that `DATABASE_URL` names, which
//// `supplier/migrate` has migrated: `gleam run -m scenarios_postgres`.
////
//// Each story opens the supplier with waits of its own, so that no story waits
//// for weeks, and ends with what all three contexts have of the household.

import billing/bill
import billing/postgres as bills
import contracts.{SwitchOver, Undo, Waits}
import contracts/contract.{Begin, Period}
import contracts/ids.{type Household, Household, OfferId, TariffId}
import contracts/month.{type Month, Month}
import contracts/offer.{Accept, Discard, NotSaved, Save, Terms, Used}
import contracts/postgres as sales
import contracts/switch.{
  type Stage, Active, Approve, Checking, GridAccepted, GridTooLate, GridUndone,
  LargeDebt, LatePayment, NoNightMeter, Refused, Review, Reviewed, Scheduled,
  SmallDebt, Switching, Unclear, Withdraw, Withdrawn,
}
import contracts/tariff.{Open, Prices}
import envoy
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/erlang/reference
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/set
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import metering/meter.{type Meter, Basic, Booked, Exchanged, Install, Missed}
import metering/postgres as meters
import metering/reading.{Correct, Record}
import pog
import shire/port.{type Postgres}
import shire/runtime.{type Store, Accepted}
import shire/workflow.{type Address}
import supplier.{type Supplier}
import supplier/grid.{type Grid, AtOnce, Silent}
import supplier/simulate.{simulate}

const day = TariffId("day")

const night = TariffId("night")

/// What a month of 200 kWh by day and 100 by night costs.
const by_day = 9900

const by_night = 9300

type Run {
  Run(
    pool: process.Name(pog.Message),
    grid: Grid,
    /// The month in which this runs, and the one in which a switch counts.
    now: Month,
    next: Month,
  )
}

/// What metering, contracts and billing have of a household.
type Standing {
  Standing(
    meter: Meter,
    /// The versions of its months, which contracts knows as well.
    months: List(#(Month, Int)),
    switch: Option(Stage),
    /// The newest first, with the month in which it started.
    tariffs: List(contract.Period),
    /// What each month costs.
    billed: List(#(Int, Int)),
  )
}

pub fn main() -> Nil {
  let pool = process.new_name("scenarios")
  let assert Ok(url) = envoy.get("DATABASE_URL")
  let assert Ok(config) = pog.url_config(pool, url)
  let assert Ok(_) = pog.start(config)
  let grid = {
    use order <- grid.start
    case order {
      SwitchOver(Household("mia"), _) | Undo(Household("leo"), _) -> Silent
      SwitchOver(..) -> AtOnce(GridAccepted)
      Undo(..) -> AtOnce(GridUndone)
    }
  }
  let next = month.after(timestamp.system_time())
  let run = Run(pool:, grid:, now: Month(next.count - 1), next:)

  let app = open(run, waits(has_come))
  let store = app.stores.contracts
  let sell = fn(tariff, prices) {
    submit(store, app.contracts.tariff, Open(tariff, prices))
  }
  sell(day, Prices(day: 30_000, night: 30_000, monthly_fee: 900))
  sell(night, Prices(day: 32_000, night: 18_000, monthly_fee: 1100))

  simulated_and_discarded(run)
  switched_and_billed(run)
  corrected_before_accepting(run)
  meter_exchanged(run)
  meter_not_exchanged(run)
  small_debt_reviewed(run)
  large_debt_refused(run)
  withdrawn_in_time(run)
  withdrawn_too_late(run)
  overdue_while_scheduled(run)
  grid_silent(run)
}

fn simulated_and_discarded(run: Run) -> Nil {
  let ana = moves_in(run, "ana", counts_night: True)
  // Without workers, so that nobody else writes either.
  let app = open(run, waits(has_come))
  let before = tables(run)
  let assert Ok(terms) = try_night(run, app, ana)
  assert terms.present == 3 * by_day && terms.offered == 3 * by_night
  assert tables(run) == before

  let offer = OfferId("ana's")
  submit(app.stores.contracts, app.contracts.offer, Save(ana, offer, terms))
  submit(app.stores.contracts, app.contracts.offer, Discard(ana, offer))
  let assert Ok(Some(offer.Offer(standing: offer.Discarded, ..))) =
    sales.stored_offer(app.stores.contracts, ana, offer)
  comes_to(app, ana, unchanged(run, None))
  told("ana simulated, which wrote nothing, and discarded what she had saved")
}

fn switched_and_billed(run: Run) -> Nil {
  let ben = moves_in(run, "ben", counts_night: True)
  use app <- running(run, waits(has_come))
  accepts_night(run, app, ben, "ben's")
  let had = unchanged(run, Some(Active(run.next)))
  let tariffs = [Period(run.next, night), ..had.tariffs]
  comes_to(app, ben, Standing(..had, tariffs:))

  read(app, ben, run.next)
  let months = list.append(had.months, [#(run.next, 1)])
  let billed = list.append(had.billed, [#(run.next.count, by_night)])
  comes_to(app, ben, Standing(..had, tariffs:, months:, billed:))
  assert set.contains(grid.switched(run.grid), #(ben, 1))

  // From now on he compares with the tariff that he has switched to.
  let supplier.Stores(metering:, contracts:, ..) = app.stores
  let after = Month(run.next.count + 1)
  let assert Ok(back) =
    simulate(metering:, contracts:, household: ben, tariff: day, before: after)
  assert back.present == 4 * by_night && back.offered == 4 * by_day
  told("ben switched on the first of the month and is billed at the new price")
}

fn corrected_before_accepting(run: Run) -> Nil {
  let eva = moves_in(run, "eva", counts_night: True)
  use app <- running(run, waits(has_come))
  let store = app.stores.contracts
  let assert Ok(terms) = try_night(run, app, eva)
  let first = OfferId("eva's first")
  submit(store, app.contracts.offer, Save(eva, first, terms))

  let last = Month(run.now.count - 1)
  let correct = Correct(eva.id, last.count, 100, 200)
  submit(app.stores.metering, app.metering.reading, correct)
  eventually("the offer is outdated", fn() {
    let assert Ok(Some(offer)) = sales.stored_offer(store, eva, first)
    offer.standing == offer.Outdated
  })
  assert runtime.submit(store, "eva", app.contracts.offer, Accept(eva, first))
    |> outcome
    == runtime.Refused(NotSaved(offer.Outdated))

  let assert Ok(again) = try_night(run, app, eva)
  let assert Ok(Used(month, version: 2)) = list.last(again.months)
  // The night costs less now, and as much as the day before.
  assert month == last && again.present == terms.present
  assert again.offered == terms.offered - 1400
  accepts_night(run, app, eva, "eva's second")
  let had = unchanged(run, Some(Active(run.next)))
  let months =
    list.map(had.months, fn(known) {
      case known.0 == last {
        True -> #(last, 2)
        False -> known
      }
    })
  let tariffs = [Period(run.next, night), ..had.tariffs]
  comes_to(app, eva, Standing(..had, months:, tariffs:))
  told("eva's month was corrected, so she simulated again and accepted that")
}

fn meter_exchanged(run: Run) -> Nil {
  let tom = moves_in(run, "tom", counts_night: False)
  use app <- running(run, waits(has_come))
  let store = app.stores.metering
  accepts_night(run, app, tom, "tom's")
  let first = visit(app, tom, missed_before: False)
  submit(store, app.metering.meter, Missed(tom.id, first))
  let second = visit(app, tom, missed_before: True)
  assert timestamp.difference(first, second) == duration.hours(24 * 14)
  assert !set.contains(grid.switched(run.grid), #(tom, 1))
  submit(store, app.metering.meter, Exchanged(tom.id))
  comes_to(app, tom, switched(run))
  told("tom's switch waited for a second visit, two weeks after the first")
}

fn meter_not_exchanged(run: Run) -> Nil {
  let joe = moves_in(run, "joe", counts_night: False)
  use app <- running(run, waits(has_come))
  accepts_night(run, app, joe, "joe's")
  list.each([False, True], fn(missed_before) {
    let missed = Missed(joe.id, visit(app, joe, missed_before:))
    submit(app.stores.metering, app.metering.meter, missed)
  })
  let had = unchanged(run, Some(Refused(NoNightMeter)))
  comes_to(app, joe, Standing(..had, meter: meter.Unable))
  told("joe missed two visits, so he keeps his meter and his tariff")
}

/// When the visit is that the household and its switch wait for.
fn visit(
  app: Supplier,
  household: Household,
  missed_before missed_before: Bool,
) -> Timestamp {
  let waiting = Checking(switch.AwaitingMeter(small_debt: None), overdue: None)
  eventually(household.id <> " waits for a visit", fn() {
    case standing(app, household) {
      Standing(meter: Booked(missed_before: missed, ..), switch:, ..) ->
        missed == missed_before && switch == Some(waiting)
      _ -> False
    }
  })
  let assert Booked(visit:, ..) = standing(app, household).meter
  visit
}

fn small_debt_reviewed(run: Run) -> Nil {
  let kim = moves_in(run, "kim", counts_night: True)
  let had = is_late_with(run, kim, unchanged(run, None), [run.now])
  {
    use app <- running(run, waits(has_come))
    accepts_night(run, app, kim, "kim's")
    let review = Some(Review(SmallDebt(by_day)))
    comes_to(app, kim, Standing(..had, switch: review))
  }
  // Before anybody looks, the next bill is late as well.
  let had = is_late_with(run, kim, had, [run.next])
  use app <- running(run, waits(has_come))
  let review = Review(LatePayment(run.next))
  comes_to(app, kim, Standing(..had, switch: Some(review)))
  let assert Ok(waiting) = sales.open_switches(app.stores.contracts)
  assert waiting == [#(kim, switch.Switch(1, review))]

  submit(app.stores.contracts, app.contracts.switch, Reviewed(kim, 1, Approve))
  let tariffs = [Period(run.next, night), ..had.tariffs]
  let billed =
    list.append(unchanged(run, None).billed, [
      #(run.now.count, by_day),
      #(run.next.count, by_night),
    ])
  let switch = Some(Active(run.next))
  comes_to(app, kim, Standing(..had, tariffs:, billed:, switch:))
  told("kim was late with two bills, and a person let the switch go on")
}

fn large_debt_refused(run: Run) -> Nil {
  let max = moves_in(run, "max", counts_night: True)
  let late = [run.now, run.next, Month(run.next.count + 1)]
  let had = is_late_with(run, max, unchanged(run, None), late)
  use app <- running(run, waits(has_come))
  accepts_night(run, app, max, "max's")
  let refused = Some(Refused(LargeDebt(3 * by_day)))
  comes_to(app, max, Standing(..had, switch: refused))
  assert !set.contains(grid.switched(run.grid), #(max, 1))
  told("max owed three months and was refused")
}

fn withdrawn_in_time(run: Run) -> Nil {
  let zoe = moves_in(run, "zoe", counts_night: True)
  use app <- running(run, waits(is_far))
  accepts_night(run, app, zoe, "zoe's")
  comes_to(app, zoe, unchanged(run, Some(Scheduled(run.next))))
  assert set.contains(grid.switched(run.grid), #(zoe, 1))
  submit(app.stores.contracts, app.contracts.switch, Withdraw(zoe, 1))
  comes_to(app, zoe, unchanged(run, Some(Withdrawn)))
  assert !set.contains(grid.switched(run.grid), #(zoe, 1))
  told("zoe withdrew in time, and the grid operator undid the switch")
}

fn withdrawn_too_late(run: Run) -> Nil {
  let leo = moves_in(run, "leo", counts_night: True)
  {
    use app <- running(run, waits(is_far))
    accepts_night(run, app, leo, "leo's")
    comes_to(app, leo, unchanged(run, Some(Scheduled(run.next))))
    submit(app.stores.contracts, app.contracts.switch, Withdraw(leo, 1))
    eventually("the grid operator has the order", fn() {
      grid.has(run.grid, Undo(leo, 1))
    })
  }
  // The first of the month comes a second after the operator's answer.
  let first_day = timestamp.add(timestamp.system_time(), duration.seconds(1))
  use app <- running(run, waits(fn(_) { first_day }))
  assert grid.decide(run.grid, Undo(leo, 1), GridTooLate) == Ok(Nil)
  comes_to(app, leo, switched(run))
  assert timestamp.compare(timestamp.system_time(), first_day) != order.Lt
  told("leo withdrew too late, and was switched on the first of the month")
}

fn overdue_while_scheduled(run: Run) -> Nil {
  let ida = moves_in(run, "ida", counts_night: True)
  {
    use app <- running(run, waits(is_far))
    accepts_night(run, app, ida, "ida's")
    comes_to(app, ida, unchanged(run, Some(Scheduled(run.next))))
  }
  let had = is_late_with(run, ida, unchanged(run, None), [run.now])
  use app <- running(run, waits(is_far))
  comes_to(app, ida, Standing(..had, switch: Some(Withdrawn)))
  assert !set.contains(grid.switched(run.grid), #(ida, 1))
  told("ida was late with a bill while scheduled, and the switch was undone")
}

fn grid_silent(run: Run) -> Nil {
  let waits = waits(has_come)
  let ten_days = duration.milliseconds(100)
  let contracts = Waits(..waits.contracts, grid: ten_days)
  let mia = moves_in(run, "mia", counts_night: True)
  use app <- running(run, supplier.Waits(..waits, contracts:))
  accepts_night(run, app, mia, "mia's")
  let unclear = Unclear(Switching(switch.GoOn))
  comes_to(app, mia, unchanged(run, Some(unclear)))
  let assert Ok(waiting) = sales.open_switches(app.stores.contracts)
  assert waiting == [#(mia, switch.Switch(1, unclear))]

  assert grid.decide(run.grid, SwitchOver(mia, 1), GridAccepted) == Ok(Nil)
  comes_to(app, mia, switched(run))
  told("mia's switch went on when the grid operator answered after ten days")
}

// --- what a story is made of ------------------------------------------------

fn has_come(_: Month) -> Timestamp {
  timestamp.unix_epoch
}

/// January 2100.
fn is_far(_: Month) -> Timestamp {
  month.start(Month(25_200))
}

fn waits(first_day: fn(Month) -> Timestamp) -> supplier.Waits {
  let waits = supplier.waits()
  supplier.Waits(..waits, contracts: Waits(..waits.contracts, first_day:))
}

fn open(run: Run, waits: supplier.Waits) -> Supplier {
  let assert Ok(app) =
    supplier.open(
      run.pool,
      waits,
      post: fn(_, _) { Ok(Nil) },
      order: fn(id, order) { grid.ask(run.grid, id, order) },
    )
  app
}

/// With a worker for each context, until the end of the function.
fn running(run: Run, waits: supplier.Waits, story: fn(Supplier) -> a) -> a {
  let app = open(run, waits)
  grid.call_back(run.grid, grid.webhook(app.stores.contracts, app.contracts))
  let assert Ok(started) = supplier.start(app, poll: duration.milliseconds(20))
  let ended = process.monitor(started.pid)
  let result = story(app)
  process.send_exit(started.pid)
  process.new_selector()
  |> process.select_specific_monitor(ended, fn(_) { Nil })
  |> process.selector_receive_forever
  result
}

/// It has the day tariff, and three months that are read and billed.
fn moves_in(
  run: Run,
  name: String,
  counts_night counts_night: Bool,
) -> Household {
  use app <- running(run, waits(has_come))
  let household = Household(name)
  submit(app.stores.metering, app.metering.meter, Install(name, counts_night))
  let begin = Begin(household, day, Month(run.now.count - 3))
  submit(app.stores.contracts, app.contracts.contract, begin)
  let had = unchanged(run, None)
  list.each(had.months, fn(known) { read(app, household, known.0) })
  let meter = case counts_night {
    True -> meter.Ready
    False -> Basic
  }
  comes_to(app, household, Standing(..had, meter:))
  household
}

fn read(app: Supplier, household: Household, month: Month) -> Nil {
  let record = Record(household.id, month.count, 200, 100)
  submit(app.stores.metering, app.metering.reading, record)
}

fn try_night(run: Run, app: Supplier, household: Household) {
  let supplier.Stores(metering:, contracts:, ..) = app.stores
  simulate(metering:, contracts:, household:, tariff: night, before: run.now)
}

/// It simulates, saves and accepts.
fn accepts_night(
  run: Run,
  app: Supplier,
  household: Household,
  name: String,
) -> Nil {
  let assert Ok(Terms(..) as terms) = try_night(run, app, household)
  let offer = OfferId(name)
  let store = app.stores.contracts
  submit(store, app.contracts.offer, Save(household, offer, terms))
  submit(store, app.contracts.offer, Accept(household, offer))
}

/// These months are due as soon as they are billed, and nobody pays them. It
/// says how a household stands then that stood at `had`, but for its switch.
fn is_late_with(
  run: Run,
  household: Household,
  had: Standing,
  late: List(Month),
) -> Standing {
  let at_once = duration.milliseconds(0)
  use app <- running(run, supplier.Waits(..waits(is_far), to_pay: at_once))
  let heard = switch_turns(run)
  list.each(late, read(app, household, _))
  eventually("contracts has heard of each", fn() {
    switch_turns(run) >= heard + list.length(late)
  })
  Standing(
    ..had,
    months: list.append(had.months, list.map(late, fn(month) { #(month, 1) })),
    billed: list.append(
      had.billed,
      list.map(late, fn(month) { #(month.count, by_day) }),
    ),
  )
}

/// How a household stands that has moved in and kept its tariff.
fn unchanged(run: Run, switch: Option(Stage)) -> Standing {
  let first = run.now.count - 3
  let months = [first, first + 1, first + 2]
  Standing(
    meter: meter.Ready,
    months: list.map(months, fn(month) { #(Month(month), 1) }),
    switch:,
    tariffs: [Period(Month(first), day)],
    billed: list.map(months, fn(month) { #(month, by_day) }),
  )
}

fn switched(run: Run) -> Standing {
  let had = unchanged(run, Some(Active(run.next)))
  Standing(..had, tariffs: [Period(run.next, night), ..had.tariffs])
}

fn standing(app: Supplier, household: Household) -> Standing {
  let supplier.Stores(metering:, contracts:, billing:) = app.stores
  let assert Ok(Some(meter)) =
    runtime.read(metering, meters.meter(_, household.id))
  let assert Ok(months) = sales.versions(contracts, household)
  let assert Ok(switch) = sales.stored_switch(contracts, household)
  let assert Ok(tariffs) = sales.periods(contracts, household)
  let assert Ok(bills) = bills.bills(billing, household.id)
  Standing(
    meter:,
    months:,
    switch: option.map(switch, fn(switch) { switch.stage }),
    tariffs:,
    billed: list.map(bills, fn(month) { #(month.0, bill.total(month.1)) }),
  )
}

fn comes_to(app: Supplier, household: Household, end: Standing) -> Nil {
  case holds_soon(fn() { standing(app, household) == end }, 500) {
    True -> Nil
    False -> {
      let stands = string.inspect(standing(app, household))
      panic as { household.id <> " stands at " <> stands }
    }
  }
}

fn submit(
  store: Store(Postgres),
  address: Address(command, answer, refusal),
  command: command,
) -> Nil {
  let id = string.inspect(reference.new())
  let assert Accepted(_) = outcome(runtime.submit(store, id, address, command))
  Nil
}

fn outcome(submitted) {
  let assert Ok(#(_, outcome)) = submitted
  outcome
}

/// The workers have ten seconds.
fn eventually(what: String, holds: fn() -> Bool) -> Nil {
  case holds_soon(holds, 500) {
    True -> Nil
    False -> panic as { "not after ten seconds: " <> what }
  }
}

fn holds_soon(holds: fn() -> Bool, tries: Int) -> Bool {
  use <- bool.guard(holds(), True)
  use <- bool.guard(tries == 0, False)
  process.sleep(20)
  holds_soon(holds, tries - 1)
}

/// How many commands the switches have had, with those that were refused.
fn switch_turns(run: Run) -> Int {
  let assert Ok(pog.Returned(rows: [turns], ..)) =
    pog.query(
      "SELECT count(*) FROM contracts.shire_journal WHERE machine = 'switch'",
    )
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(pog.named_connection(run.pool))
  turns
}

fn told(story: String) -> Nil {
  io.println("scenarios: " <> story)
}

/// Every row of every table that the three contexts have.
fn tables(run: Run) -> List(#(String, String)) {
  let db = pog.named_connection(run.pool)
  let assert Ok(pog.Returned(rows: names, ..)) =
    pog.query(
      "SELECT format('%I.%I', schemaname, tablename) FROM pg_tables
       WHERE schemaname IN ('metering', 'contracts', 'billing') ORDER BY 1",
    )
    |> pog.returning(decode.at([0], decode.string))
    |> pog.execute(db)
  use name <- list.map(names)
  let assert Ok(pog.Returned(rows: [rows], ..)) =
    pog.query(
      "SELECT coalesce(string_agg(t::text, E'\n' ORDER BY t::text), '') FROM "
      <> name
      <> " t",
    )
    |> pog.returning(decode.at([0], decode.string))
    |> pog.execute(db)
  #(name, rows)
}
