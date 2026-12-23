//// What a month costs. This is the only calculation of a price, and the only
//// place where one is rounded.

/// The version is 1 at first, and higher with each correction.
pub type Use {
  Use(day_kwh: Int, night_kwh: Int, version: Int)
}

/// Prices are thousandths of a cent for each kWh. The fee is in cents.
pub type Tariff {
  Tariff(name: String, day_price: Int, night_price: Int, monthly_fee: Int)
}

/// In cents. A half is rounded up.
pub fn price(used: Use, tariff: Tariff) -> Int {
  let thousandths =
    used.day_kwh * tariff.day_price + used.night_kwh * tariff.night_price
  tariff.monthly_fee + { thousandths + 500 } / 1000
}
