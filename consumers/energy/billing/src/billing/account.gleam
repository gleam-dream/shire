//// What a household has with us apart from its bills: which tariff it has from
//// which month on, and whether it owes us anything.

import billing/price.{type Tariff, Tariff}
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import shire/codec.{type Codec}
import shire/workflow.{type Decision, Accept, Refuse}

/// The household has the tariff from this month until another one starts. A
/// month is counted from January of the year 0: 24314 is March 2026.
pub type TariffStarted {
  TariffStarted(household: String, month: Int, tariff: Tariff)
}

pub type Refusal {
  InvalidMonth
  InvalidTariff
  /// A month has one tariff.
  AlreadyStarted
}

/// The tariff, and the months from then on that have a bill, which may cost
/// something else now.
pub type Started {
  Started(tariff: Tariff, billed: List(Int))
}

/// `before` is the tariff that starts in this month already.
pub fn decide(
  before: Option(Tariff),
  billed: List(Int),
  command: TariffStarted,
) -> Decision(Nil, Started, Refusal) {
  let Tariff(_, day_price, night_price, monthly_fee) = command.tariff
  use <- bool.guard(
    command.month < 0 || command.month > 119_999,
    Refuse(InvalidMonth),
  )
  use <- bool.guard(
    !list.all([day_price, night_price, monthly_fee], fits),
    Refuse(InvalidTariff),
  )
  case before {
    None -> Accept(Nil, Started(command.tariff, billed))
    Some(_) -> Refuse(AlreadyStarted)
  }
}

/// Whether the column holds it.
fn fits(number: Int) -> Bool {
  number >= 0 && number <= 2_147_483_647
}

pub type AskDebt {
  AskDebt(household: String)
}

pub type Debt {
  Clear
  Small(cents: Int)
  Large(cents: Int)
}

/// The largest debt that is still a small one, in cents.
pub const small_debt = 20_000

/// `past_due` is what the household has not paid of its overdue bills, less its
/// credits.
pub fn debt(past_due: Int) -> Debt {
  case past_due {
    _ if past_due <= 0 -> Clear
    _ if past_due <= small_debt -> Small(past_due)
    _ -> Large(past_due)
  }
}

pub fn command() -> Codec(TariffStarted) {
  codec.pair(codec.pair(codec.text, codec.integer), tariff())
  |> codec.map(
    format: "tariff started",
    into: fn(c: TariffStarted) { #(#(c.household, c.month), c.tariff) },
    from: fn(p) { Ok(TariffStarted(p.0.0, p.0.1, p.1)) },
  )
}

fn tariff() -> Codec(Tariff) {
  codec.pair(
    codec.pair(codec.text, codec.integer),
    codec.pair(codec.integer, codec.integer),
  )
  |> codec.map(
    format: "tariff",
    into: fn(t: Tariff) {
      #(#(t.name, t.monthly_fee), #(t.day_price, t.night_price))
    },
    from: fn(p) { Ok(Tariff(p.0.0, p.1.0, p.1.1, p.0.1)) },
  )
}

pub fn refusal() -> Codec(Refusal) {
  codec.enum([
    #("invalid month", InvalidMonth),
    #("invalid tariff", InvalidTariff),
    #("already started", AlreadyStarted),
  ])
}

pub fn ask_debt() -> Codec(AskDebt) {
  codec.map(
    codec.text,
    format: "ask debt",
    into: fn(ask: AskDebt) { ask.household },
    from: fn(household) { Ok(AskDebt(household)) },
  )
}

pub fn debt_answer() -> Codec(Debt) {
  let clear = codec.constant("clear", Clear)
  let small = codec.variant("small", codec.integer, Small)
  let large = codec.variant("large", codec.integer, Large)
  let cases = [codec.case_of(clear), codec.case_of(small), codec.case_of(large)]
  use debt <- codec.variants(cases)
  case debt {
    Clear -> codec.tag(clear, Nil)
    Small(cents) -> codec.tag(small, cents)
    Large(cents) -> codec.tag(large, cents)
  }
}
