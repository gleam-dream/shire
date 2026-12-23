//// A tariff can be offered and accepted while it is on sale. Whoever has it
//// keeps it after that.

import contracts/ids.{type TariffId}
import contracts/internal.{most}
import gleam/option.{type Option, None, Some}

pub type Tariff {
  Tariff(prices: Prices, sale: Sale)
}

/// A kWh costs thousandths of a cent, and the fee is in cents.
pub type Prices {
  Prices(day: Int, night: Int, monthly_fee: Int)
}

pub type Sale {
  OnSale
  Closed
}

pub type Command {
  Open(tariff: TariffId, prices: Prices)
  Close(tariff: TariffId)
}

pub type Refusal {
  TariffExists
  InvalidPrices
  NoTariff
  AlreadyClosed
}

pub fn decide(
  tariff: Option(Tariff),
  command: Command,
) -> Result(Tariff, Refusal) {
  case command, tariff {
    Open(..), Some(_) -> Error(TariffExists)
    Open(prices:, ..), None -> {
      let fits = fn(amount) { amount >= 0 && amount <= most }
      case fits(prices.day) && fits(prices.night) && fits(prices.monthly_fee) {
        True -> Ok(Tariff(prices, OnSale))
        False -> Error(InvalidPrices)
      }
    }
    Close(_), None -> Error(NoTariff)
    Close(_), Some(Tariff(sale: Closed, ..)) -> Error(AlreadyClosed)
    Close(_), Some(tariff) -> Ok(Tariff(..tariff, sale: Closed))
  }
}
