import contracts/contract.{
  type Command, type Period, Begin, Change, HasContract, MonthAhead, MonthTaken,
  NoTariff, Period, TariffClosed, TariffStarted,
}
import contracts/ids.{Household, TariffId}
import contracts/internal.{Ours}
import contracts/month.{Month}
import contracts/tariff.{type Sale, Closed, OnSale, Prices, Tariff}
import gleam/list
import gleam/option.{type Option, None, Some}

const h = Household("h1")

const night = TariffId("night")

const prices = Prices(day: 30_000, night: 18_000, monthly_fee: 900)

const january = Month(24_312)

const february = Month(24_313)

/// In January 2026.
fn decide(latest: Option(Period), sale: Sale, command: Command) {
  let tariff = Some(#(night, Tariff(prices, sale)))
  contract.decide(latest, tariff, command, month.start(january))
}

pub fn a_first_contract_begins_in_a_month_that_has_begun_test() {
  use from <- list.each([Month(24_300), january])
  assert decide(None, OnSale, Begin(h, night, from))
    == Ok(TariffStarted(h, from, night, prices))
}

pub fn a_first_contract_is_refused_test() {
  let had = Some(Period(january, night))
  assert decide(None, OnSale, Begin(h, night, february)) == Error(MonthAhead)
  assert decide(None, Closed, Begin(h, night, january)) == Error(TariffClosed)
  assert decide(had, OnSale, Begin(h, night, january)) == Error(HasContract)
  assert contract.decide(
      None,
      None,
      Begin(h, night, january),
      month.start(january),
    )
    == Error(NoTariff)
}

/// Whoever accepted an offer gets its tariff, also if it closed meanwhile.
pub fn a_switch_starts_the_next_period_test() {
  use latest <- list.each([None, Some(Period(january, night))])
  use sale <- list.each([OnSale, Closed])
  assert decide(latest, sale, Change(h, 1, february, Ours))
    == Ok(TariffStarted(h, february, night, prices))
}

pub fn a_month_has_one_tariff_test() {
  use from <- list.each([january, february])
  assert decide(Some(Period(february, night)), OnSale, Change(h, 1, from, Ours))
    == Error(MonthTaken)
}
