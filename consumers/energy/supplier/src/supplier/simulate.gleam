//// What a household's last months would have cost under another tariff. The
//// rules are those of `billing`, in memory: nothing is written. Who does not
//// want the result forgets it, and who does saves it as an offer.

import billing
import billing/account.{TariffStarted}
import billing/bill.{Heard}
import billing/memory
import billing/price.{type Tariff, Use}
import contracts/ids.{type Household, type TariffId}
import contracts/month.{type Month, Month}
import contracts/offer.{type Terms, Terms, Used}
import contracts/postgres as contracts
import gleam/dict
import gleam/int
import gleam/list
import gleam/option
import gleam/result
import metering/postgres as metering
import metering/reading.{type Reading}
import shire/error.{type Fault}
import shire/port.{type Memory, type Postgres}
import shire/runtime.{type Store, Accepted}
import shire/workflow.{type Address}
import supplier/links

pub type Problem {
  /// Without a tariff there is nothing to compare with.
  NoContract
  NoTariff
  /// No month before this one was read or estimated.
  NoReadings
  Unread(Fault)
}

/// The last twelve months before this one, or as many as there are, under the
/// household's present tariff and under the other one. Both totals are of the
/// same months, and `months` says of which.
///
/// An estimated month counts as it would be billed. When it is measured it has
/// a newer version, and the offer that rests on it cannot be accepted any more.
pub fn simulate(
  metering metering: Store(Postgres),
  contracts contracts: Store(Postgres),
  household household: Household,
  tariff tariff: TariffId,
  before before: Month,
) -> Result(Terms, Problem) {
  use periods <- result.try(read(contracts.periods(contracts, household)))
  use present <- result.try(
    list.first(periods) |> result.replace_error(NoContract),
  )
  use present <- result.try(priced(contracts, present.tariff))
  use offered <- result.try(priced(contracts, tariff))
  use months <- result.try(
    read(metering.year(metering, household.id, before: before.count)),
  )
  case list.reverse(months) {
    [] -> Error(NoReadings)
    months ->
      Ok(Terms(
        tariff:,
        present: total(household, present, months),
        offered: total(household, offered, months),
        months: list.map(months, fn(month) {
          Used(Month(month.0), { month.1 }.version)
        }),
      ))
  }
}

fn read(result: Result(a, Fault)) -> Result(a, Problem) {
  result.map_error(result, Unread)
}

fn priced(store: Store(Postgres), id: TariffId) -> Result(Tariff, Problem) {
  use tariff <- result.try(read(contracts.stored_tariff(store, id)))
  use tariff <- result.map(option.to_result(tariff, NoTariff))
  links.priced(id, tariff.prices)
}

/// What `billing` bills for these months if the household has always had the
/// tariff.
fn total(
  household: Household,
  tariff: Tariff,
  months: List(#(Int, Reading)),
) -> Int {
  let assert Ok(app) = billing.new(memory.ports(), billing.to_pay())
  let store =
    runtime.memory(app.definition, memory.no_books())
    |> submit("tariff", app.account, TariffStarted(household.id, 0, tariff))
  let store = {
    use store, #(month, reading) <- list.fold(months, store)
    let used = Use(reading.day_kwh, reading.night_kwh, reading.version)
    let heard = Heard(household.id, month, used)
    submit(store, int.to_string(month), app.bill, heard)
  }
  dict.values(runtime.data(store).bills) |> list.map(bill.total) |> int.sum
}

/// `metering` and `contracts` keep no number that `billing` refuses.
fn submit(
  store: Store(Memory(memory.Books)),
  id: String,
  address: Address(command, Nil, refusal),
  command: command,
) -> Store(Memory(memory.Books)) {
  let assert Ok(#(store, Accepted(Nil))) =
    runtime.submit(store, id, address, command)
  store
}
