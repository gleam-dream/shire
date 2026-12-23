//// Which tariff a household has from which month on. A period ends where the next
//// one begins.

import contracts/ids.{type Household, type TariffId}
import contracts/internal.{type Ours}
import contracts/month.{type Month}
import contracts/tariff.{type Prices, type Tariff, Closed, Tariff}
import gleam/bool
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/timestamp.{type Timestamp}

pub type Period {
  Period(from: Month, tariff: TariffId)
}

pub type Command {
  /// The household's first contract.
  Begin(household: Household, tariff: TariffId, from: Month)
  /// The switch with this number is active, to the tariff of its offer.
  Change(household: Household, switch: Int, from: Month, by: Ours)
}

/// What is announced, once for each period.
pub type TariffStarted {
  TariffStarted(
    household: Household,
    from: Month,
    tariff: TariffId,
    prices: Prices,
  )
}

pub type Refusal {
  HasContract
  NoTariff
  TariffClosed
  /// A switch starts in a month to come. So a contract that is begun by hand may
  /// not, or the two could meet.
  MonthAhead
  /// The household has a tariff from this month or a later one on.
  MonthTaken
}

/// The state is the latest period, and the fact the tariff that the command
/// means.
pub fn decide(
  latest: Option(Period),
  tariff: Option(#(TariffId, Tariff)),
  command: Command,
  now: Timestamp,
) -> Result(TariffStarted, Refusal) {
  use #(id, Tariff(prices:, sale:)) <- result.try(option.to_result(
    tariff,
    NoTariff,
  ))
  case command, latest {
    Begin(..), Some(_) -> Error(HasContract)
    Begin(from:, ..), None -> {
      use <- bool.guard(sale == Closed, Error(TariffClosed))
      use <- bool.guard(from.count >= month.after(now).count, Error(MonthAhead))
      Ok(TariffStarted(command.household, from, id, prices))
    }
    Change(from:, ..), Some(latest) if from.count <= latest.from.count ->
      Error(MonthTaken)
    Change(from:, ..), _ ->
      Ok(TariffStarted(command.household, from, id, prices))
  }
}
