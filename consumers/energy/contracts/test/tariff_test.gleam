import contracts/ids.{TariffId}
import contracts/internal.{most}
import contracts/tariff.{
  type Prices, AlreadyClosed, Close, Closed, InvalidPrices, NoTariff, OnSale,
  Open, Prices, Tariff, TariffExists,
}
import gleam/list
import gleam/option.{None, Some}

const id = TariffId("night")

const prices = Prices(day: 30_000, night: 18_000, monthly_fee: 900)

fn open(prices: Prices) {
  tariff.decide(None, Open(id, prices))
}

pub fn a_tariff_opens_once_and_closes_once_test() {
  let on_sale = Tariff(prices, OnSale)
  let closed = Tariff(prices, Closed)
  assert open(prices) == Ok(on_sale)
  assert tariff.decide(Some(on_sale), Close(id)) == Ok(closed)
  assert tariff.decide(Some(on_sale), Open(id, prices)) == Error(TariffExists)
  assert tariff.decide(Some(closed), Open(id, prices)) == Error(TariffExists)
  assert tariff.decide(Some(closed), Close(id)) == Error(AlreadyClosed)
  assert tariff.decide(None, Close(id)) == Error(NoTariff)
}

pub fn a_price_fits_its_column_test() {
  assert open(Prices(0, 0, 0)) == Ok(Tariff(Prices(0, 0, 0), OnSale))
  assert open(Prices(most, most, most))
    == Ok(Tariff(Prices(most, most, most), OnSale))
  use price <- list.each([-1, most + 1])
  assert open(Prices(..prices, day: price)) == Error(InvalidPrices)
  assert open(Prices(..prices, night: price)) == Error(InvalidPrices)
  assert open(Prices(..prices, monthly_fee: price)) == Error(InvalidPrices)
}
