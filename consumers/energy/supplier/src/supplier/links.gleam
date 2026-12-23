//// All that passes between the contexts. None of them knows of another: what
//// one says is put into the words of the other here. `supplier` joins the stores
//// on PostgreSQL by this list, and a simulation those in memory.

import billing.{type Billing}
import billing/account.{AskDebt, TariffStarted}
import billing/bill
import billing/price.{type Tariff, Tariff}
import contracts.{type Contracts}
import contracts/ids.{type TariffId, Household}
import contracts/month.{Month}
import contracts/switch.{DebtAnswered, MeterAnswered, PaymentOverdue}
import contracts/tariff.{type Prices}
import contracts/usage
import metering.{type Metering}
import metering/meter.{AskNight}
import metering/reading
import shire/event
import shire/link.{type Link}

pub type Context {
  Metering
  Contracts
  Billing
}

/// `from` is the context that sends, and `to` the one that hears it.
pub type Join {
  Join(from: Context, to: Context, link: Link)
}

pub fn all(
  metering: Metering(a),
  contracts: Contracts(b),
  billing: Billing(c),
) -> List(Join) {
  [
    Join(Metering, Contracts, use_to_contracts(metering, contracts)),
    Join(Metering, Billing, use_to_billing(metering, billing)),
    Join(Billing, Metering, doubt_to_metering(billing, metering)),
    Join(Contracts, Billing, debt_to_billing(contracts, billing)),
    Join(Contracts, Metering, meter_to_metering(contracts, metering)),
    Join(Contracts, Billing, tariff_to_billing(contracts, billing)),
    Join(Billing, Contracts, overdue_to_contracts(billing, contracts)),
  ]
}

fn use_to_contracts(from: Metering(a), to: Contracts(b)) -> Link {
  use known <- event.subscribe(from.use_known, "contracts", to: to.use_known)
  let household = Household(known.household)
  usage.Heard(household, Month(known.month), known.reading.version)
}

fn use_to_billing(from: Metering(a), to: Billing(b)) -> Link {
  use known <- event.subscribe(from.use_known, "billing", to: to.bill)
  let reading.Reading(day_kwh:, night_kwh:, version:, ..) = known.reading
  let used = price.Use(day_kwh:, night_kwh:, version:)
  bill.Heard(known.household, known.month, used)
}

/// The answer may be owed for two weeks. The bill waits for it without a
/// deadline of its own, so every refusal is an answer too.
fn doubt_to_metering(from: Billing(a), to: Metering(b)) -> Link {
  link.request(
    from: from.doubts,
    to: to.reading,
    command: fn(doubt) { reading.Verify(doubt.household, doubt.month) },
    reply: from.bill,
    with: fn(doubt, came) {
      let verdict = case came {
        Ok(reading.Confirmed) -> bill.Confirmed
        Ok(reading.Changed(version)) -> bill.Changed(version)
        Ok(reading.CannotTell) | Error(_) -> bill.CannotTell
      }
      bill.Answered(doubt.household, doubt.month, verdict)
    },
  )
}

fn debt_to_billing(from: Contracts(a), to: Billing(b)) -> Link {
  link.request(
    from: from.debt,
    to: to.debt,
    command: fn(question) { AskDebt(question.household.id) },
    reply: from.switch,
    with: fn(question, came) {
      let debt = case came {
        Ok(account.Clear) -> switch.Clear
        Ok(account.Small(cents)) -> switch.Small(cents)
        Ok(account.Large(cents)) -> switch.Large(cents)
        // It never refuses. If it did, a person would look.
        Error(Nil) -> switch.Small(0)
      }
      DebtAnswered(question.household, question.switch, debt)
    },
  )
}

/// The answer may be owed for weeks, while the meter is exchanged. A household
/// without a meter has none that counts the night.
fn meter_to_metering(from: Contracts(a), to: Metering(b)) -> Link {
  link.request(
    from: from.meter,
    to: to.meter,
    command: fn(question) { AskNight(question.household.id) },
    reply: from.switch,
    with: fn(question, came) {
      let meter = case came {
        Ok(Nil) -> switch.Ready
        Error(_) -> switch.Unable
      }
      MeterAnswered(question.household, question.switch, meter)
    },
  )
}

fn tariff_to_billing(from: Contracts(a), to: Billing(b)) -> Link {
  use started <- event.subscribe(from.tariff_started, "billing", to: to.account)
  TariffStarted(
    started.household.id,
    started.from.count,
    priced(started.tariff, started.prices),
  )
}

/// In billing's words, also for a simulation.
pub fn priced(id: TariffId, prices: Prices) -> Tariff {
  Tariff(id.id, prices.day, prices.night, prices.monthly_fee)
}

fn overdue_to_contracts(from: Billing(a), to: Contracts(b)) -> Link {
  use overdue <- event.subscribe(
    from.payment_overdue,
    "contracts",
    to: to.switch,
  )
  PaymentOverdue(Household(overdue.household), Month(overdue.month))
}
