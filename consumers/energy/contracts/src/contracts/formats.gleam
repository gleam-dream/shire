//// How each value is written: as text in Shire's tables, and a stage and a
//// standing also in the columns of theirs.

import contracts/contract.{
  type TariffStarted, Begin, Change, HasContract, MonthAhead, MonthTaken,
  TariffStarted,
}
import contracts/ids.{
  type Household, type OfferId, type TariffId, Household, OfferId, TariffId,
}
import contracts/internal.{Ours, most}
import contracts/month.{type Month, Month}
import contracts/offer.{
  type Offer, type Standing, type Terms, type Used, Accept, Accepted, Discard,
  Discarded, Expired, InvalidMonths, InvalidTotal, MonthsCorrected, NoOffer,
  NotSaved, NothingCorrected, Offer, OfferExists, Save, Saved, Terms, Used,
}
import contracts/switch.{
  type Stage, type Switch, Active, AnotherNumber, AskingGrid, AwaitingBoth,
  AwaitingDebt, AwaitingMeter, ByGrid, Checking, DebtAnswered, GoOn,
  GridAnswered, LargeDebt, LatePayment, MeterAnswered, NoNightMeter, NoSwitch,
  NotNow, NotReviewed, PaymentOverdue, Refused, Rejected, Review, Reviewed,
  Scheduled, SmallDebt, Start, Switch, Switching, TakeBack, Unclear, Undoing,
  Withdraw, Withdrawn,
}
import contracts/tariff.{
  type Prices, type Sale, AlreadyClosed, Close, Closed, InvalidPrices, OnSale,
  Open, Prices, TariffExists,
}
import contracts/usage.{type Heard, Heard, Older}
import gleam/option.{type Option, None, Some}
import shire/codec.{type Codec, case_of, constant, pair, tag, variant}

// --- IDs, months and prices ------------------------------------------------

pub fn household() -> Codec(Household) {
  use id <- codec.map(codec.text, format: "household", into: fn(h: Household) {
    h.id
  })
  Ok(Household(id))
}

pub fn tariff_id() -> Codec(TariffId) {
  use id <- codec.map(codec.text, format: "tariff id", into: fn(t: TariffId) {
    t.id
  })
  Ok(TariffId(id))
}

pub fn offer_id() -> Codec(OfferId) {
  use id <- codec.map(codec.text, format: "offer id", into: fn(o: OfferId) {
    o.id
  })
  Ok(OfferId(id))
}

/// The months of the years 0 to 9999, which the tables take.
pub fn month() -> Codec(Month) {
  use count <- codec.map(codec.integer, format: "month", into: fn(m: Month) {
    m.count
  })
  case count >= 0 && count <= 119_999 {
    True -> Ok(Month(count))
    False -> Error(Nil)
  }
}

/// A port looks for the versions below one that a command brings, before a rule
/// could refuse it. So this format refuses what no column holds.
fn version() -> Codec(Int) {
  let same = fn(version) { version }
  use version <- codec.map(codec.integer, format: "version", into: same)
  case version >= 1 && version <= most {
    True -> Ok(version)
    False -> Error(Nil)
  }
}

fn prices() -> Codec(Prices) {
  codec.map(
    pair(codec.integer, pair(codec.integer, codec.integer)),
    format: "prices",
    into: fn(p: Prices) { #(p.day, #(p.night, p.monthly_fee)) },
    from: fn(p) { Ok(Prices(p.0, p.1.0, p.1.1)) },
  )
}

// --- tariff ----------------------------------------------------------------

pub fn tariff_command() -> Codec(tariff.Command) {
  let open =
    variant("open", pair(tariff_id(), prices()), fn(p) { Open(p.0, p.1) })
  let close = variant("close", tariff_id(), Close)
  use command <- codec.variants([case_of(open), case_of(close)])
  case command {
    Open(id, prices) -> tag(open, #(id, prices))
    Close(id) -> tag(close, id)
  }
}

pub fn tariff_refusal() -> Codec(tariff.Refusal) {
  codec.enum([
    #("exists", TariffExists),
    #("invalid prices", InvalidPrices),
    #("no tariff", tariff.NoTariff),
    #("already closed", AlreadyClosed),
  ])
}

fn sale() -> Codec(Sale) {
  codec.enum([#("on sale", OnSale), #("closed", Closed)])
}

// --- contract --------------------------------------------------------------

pub fn contract_command() -> Codec(contract.Command) {
  let begin =
    variant("begin", pair(household(), pair(tariff_id(), month())), fn(p) {
      Begin(p.0, p.1.0, p.1.1)
    })
  let change =
    variant("change", pair(household(), pair(codec.integer, month())), fn(p) {
      Change(p.0, p.1.0, p.1.1, Ours)
    })
  use command <- codec.variants([case_of(begin), case_of(change)])
  case command {
    Begin(household, tariff, from) -> tag(begin, #(household, #(tariff, from)))
    Change(household, switch, from, Ours) ->
      tag(change, #(household, #(switch, from)))
  }
}

pub fn contract_refusal() -> Codec(contract.Refusal) {
  codec.enum([
    #("has contract", HasContract),
    #("no tariff", contract.NoTariff),
    #("tariff closed", contract.TariffClosed),
    #("month ahead", MonthAhead),
    #("month taken", MonthTaken),
  ])
}

pub fn tariff_started() -> Codec(TariffStarted) {
  codec.map(
    pair(pair(household(), month()), pair(tariff_id(), prices())),
    format: "tariff started",
    into: fn(s: TariffStarted) {
      #(#(s.household, s.from), #(s.tariff, s.prices))
    },
    from: fn(p) { Ok(TariffStarted(p.0.0, p.0.1, p.1.0, p.1.1)) },
  )
}

// --- use -------------------------------------------------------------------

pub fn heard() -> Codec(Heard) {
  codec.map(
    pair(household(), pair(month(), version())),
    format: "heard",
    into: fn(h: Heard) { #(h.household, #(h.month, h.version)) },
    from: fn(p) { Ok(Heard(p.0, p.1.0, p.1.1)) },
  )
}

pub fn use_refusal() -> Codec(usage.Refusal) {
  codec.enum([#("older", Older)])
}

// --- offer -----------------------------------------------------------------

/// A standing as its columns hold it.
pub fn standing_row(standing: Standing) -> #(String, Option(Int)) {
  case standing {
    Saved -> #("saved", None)
    Accepted(switch) -> #("accepted", Some(switch))
    Discarded -> #("discarded", None)
    Expired -> #("expired", None)
    offer.Outdated -> #("outdated", None)
  }
}

pub fn row_standing(row: #(String, Option(Int))) -> Result(Standing, Nil) {
  case row {
    #("saved", None) -> Ok(Saved)
    #("accepted", Some(switch)) -> Ok(Accepted(switch))
    #("discarded", None) -> Ok(Discarded)
    #("expired", None) -> Ok(Expired)
    #("outdated", None) -> Ok(offer.Outdated)
    _ -> Error(Nil)
  }
}

pub fn standing() -> Codec(Standing) {
  codec.map(
    pair(codec.text, codec.option(codec.integer)),
    format: "standing",
    into: standing_row,
    from: row_standing,
  )
}

fn terms() -> Codec(Terms) {
  let used =
    codec.map(
      pair(month(), version()),
      format: "used",
      into: fn(used: Used) { #(used.month, used.version) },
      from: fn(p) { Ok(Used(p.0, p.1)) },
    )
  codec.map(
    pair(
      pair(tariff_id(), codec.list(used)),
      pair(codec.integer, codec.integer),
    ),
    format: "terms",
    into: fn(t: Terms) { #(#(t.tariff, t.months), #(t.present, t.offered)) },
    from: fn(p) { Ok(Terms(p.0.0, p.1.0, p.1.1, p.0.1)) },
  )
}

pub fn offer_command() -> Codec(offer.Command) {
  let one = pair(household(), offer_id())
  let save =
    variant("save", pair(one, terms()), fn(p) { Save(p.0.0, p.0.1, p.1) })
  let accept = variant("accept", one, fn(p) { Accept(p.0, p.1) })
  let discard = variant("discard", one, fn(p) { Discard(p.0, p.1) })
  let corrected =
    variant("month corrected", one, fn(p) {
      offer.MonthCorrected(p.0, p.1, Ours)
    })
  let time_up = variant("time up", one, fn(p) { offer.TimeUp(p.0, p.1, Ours) })
  use command <- codec.variants([
    case_of(save),
    case_of(accept),
    case_of(discard),
    case_of(corrected),
    case_of(time_up),
  ])
  let one = #(command.household, command.offer)
  case command {
    Save(terms:, ..) -> tag(save, #(one, terms))
    Accept(..) -> tag(accept, one)
    Discard(..) -> tag(discard, one)
    offer.MonthCorrected(..) -> tag(corrected, one)
    offer.TimeUp(..) -> tag(time_up, one)
  }
}

pub fn offer_refusal() -> Codec(offer.Refusal) {
  let exists = constant("exists", OfferExists)
  let total = constant("invalid total", InvalidTotal)
  let months = constant("invalid months", InvalidMonths)
  let no_tariff = constant("no tariff", offer.NoTariff)
  let closed = constant("tariff closed", offer.TariffClosed)
  let no_offer = constant("no offer", NoOffer)
  let not_saved = variant("not saved", standing(), NotSaved)
  let corrected =
    variant("months corrected", codec.list(month()), MonthsCorrected)
  let open = constant("switch open", offer.SwitchOpen)
  let nothing = constant("nothing corrected", NothingCorrected)
  use refusal <- codec.variants([
    case_of(exists),
    case_of(total),
    case_of(months),
    case_of(no_tariff),
    case_of(closed),
    case_of(no_offer),
    case_of(not_saved),
    case_of(corrected),
    case_of(open),
    case_of(nothing),
  ])
  case refusal {
    OfferExists -> tag(exists, Nil)
    InvalidTotal -> tag(total, Nil)
    InvalidMonths -> tag(months, Nil)
    offer.NoTariff -> tag(no_tariff, Nil)
    offer.TariffClosed -> tag(closed, Nil)
    NoOffer -> tag(no_offer, Nil)
    NotSaved(standing) -> tag(not_saved, standing)
    MonthsCorrected(months) -> tag(corrected, months)
    offer.SwitchOpen -> tag(open, Nil)
    NothingCorrected -> tag(nothing, Nil)
  }
}

pub fn offer_state() -> Codec(Option(Offer)) {
  codec.map(
    pair(terms(), standing()),
    format: "offer",
    into: fn(offer: Offer) { #(offer.terms, offer.standing) },
    from: fn(p) { Ok(Offer(p.0, p.1)) },
  )
  |> codec.option
}

pub fn offer_facts() -> Codec(offer.Facts) {
  codec.map(
    pair(
      codec.option(sale()),
      pair(codec.list(month()), codec.option(codec.integer)),
    ),
    format: "offer facts",
    into: fn(f: offer.Facts) { #(f.sale, #(f.corrected, f.next_switch)) },
    from: fn(p) { Ok(offer.Facts(p.0, p.1.0, p.1.1)) },
  )
}

// --- switch ----------------------------------------------------------------

/// A stage as its columns hold it.
pub type Row {
  Row(
    stage: String,
    cents: Option(Int),
    overdue: Option(Month),
    starts: Option(Month),
  )
}

pub fn stage_row(stage: Stage) -> Row {
  let plain = Row(_, cents: None, overdue: None, starts: None)
  let starting = fn(name, from) { Row(..plain(name), starts: Some(from)) }
  case stage {
    Checking(AwaitingBoth, overdue) -> Row(..plain("checking"), overdue:)
    Checking(AwaitingDebt, overdue) -> Row(..plain("checking debt"), overdue:)
    Checking(AwaitingMeter(cents), overdue) ->
      Row(..plain("checking meter"), cents:, overdue:)
    Review(SmallDebt(cents)) -> Row(..plain("review debt"), cents: Some(cents))
    Review(LatePayment(month)) ->
      Row(..plain("review payment"), overdue: Some(month))
    AskingGrid(Switching(GoOn)) -> plain("asking")
    AskingGrid(Switching(TakeBack)) -> plain("asking withdrawn")
    AskingGrid(Undoing(from)) -> starting("undoing", from)
    Unclear(Switching(GoOn)) -> plain("unclear")
    Unclear(Switching(TakeBack)) -> plain("unclear withdrawn")
    Unclear(Undoing(from)) -> starting("undoing unclear", from)
    Scheduled(from) -> starting("scheduled", from)
    switch.Fixed(from) -> starting("fixed", from)
    Active(from) -> starting("active", from)
    Refused(LargeDebt(cents)) ->
      Row(..plain("refused debt"), cents: Some(cents))
    Refused(NoNightMeter) -> plain("refused meter")
    Refused(Rejected) -> plain("refused review")
    Refused(NotReviewed) -> plain("refused late")
    Refused(ByGrid) -> plain("refused grid")
    Withdrawn -> plain("withdrawn")
    switch.Outdated -> plain("outdated")
  }
}

pub fn row_stage(row: Row) -> Result(Stage, Nil) {
  case row {
    Row("checking", None, overdue, None) -> Ok(Checking(AwaitingBoth, overdue))
    Row("checking debt", None, overdue, None) ->
      Ok(Checking(AwaitingDebt, overdue))
    Row("checking meter", cents, overdue, None) ->
      Ok(Checking(AwaitingMeter(cents), overdue))
    Row("review debt", Some(cents), None, None) -> Ok(Review(SmallDebt(cents)))
    Row("review payment", None, Some(month), None) ->
      Ok(Review(LatePayment(month)))
    Row("asking", None, None, None) -> Ok(AskingGrid(Switching(GoOn)))
    Row("asking withdrawn", None, None, None) ->
      Ok(AskingGrid(Switching(TakeBack)))
    Row("undoing", None, None, Some(from)) -> Ok(AskingGrid(Undoing(from)))
    Row("unclear", None, None, None) -> Ok(Unclear(Switching(GoOn)))
    Row("unclear withdrawn", None, None, None) ->
      Ok(Unclear(Switching(TakeBack)))
    Row("undoing unclear", None, None, Some(from)) -> Ok(Unclear(Undoing(from)))
    Row("scheduled", None, None, Some(from)) -> Ok(Scheduled(from))
    Row("fixed", None, None, Some(from)) -> Ok(switch.Fixed(from))
    Row("active", None, None, Some(from)) -> Ok(Active(from))
    Row("refused debt", Some(cents), None, None) ->
      Ok(Refused(LargeDebt(cents)))
    Row("refused meter", None, None, None) -> Ok(Refused(NoNightMeter))
    Row("refused review", None, None, None) -> Ok(Refused(Rejected))
    Row("refused late", None, None, None) -> Ok(Refused(NotReviewed))
    Row("refused grid", None, None, None) -> Ok(Refused(ByGrid))
    Row("withdrawn", None, None, None) -> Ok(Withdrawn)
    Row("outdated", None, None, None) -> Ok(switch.Outdated)
    _ -> Error(Nil)
  }
}

pub fn stage() -> Codec(Stage) {
  let month = codec.option(month())
  codec.map(
    pair(pair(codec.text, codec.option(codec.integer)), pair(month, month)),
    format: "stage",
    into: fn(stage) {
      let Row(stage:, cents:, overdue:, starts:) = stage_row(stage)
      #(#(stage, cents), #(overdue, starts))
    },
    from: fn(p) { row_stage(Row(p.0.0, p.0.1, p.1.0, p.1.1)) },
  )
}

pub fn switch_command() -> Codec(switch.Command) {
  let numbered = pair(household(), codec.integer)
  let start = variant("start", numbered, fn(p) { Start(p.0, p.1, Ours) })
  let debt =
    variant("debt answered", pair(numbered, debt()), fn(p) {
      DebtAnswered(p.0.0, p.0.1, p.1)
    })
  let meter =
    variant(
      "meter answered",
      pair(
        numbered,
        codec.enum([#("ready", switch.Ready), #("unable", switch.Unable)]),
      ),
      fn(p) { MeterAnswered(p.0.0, p.0.1, p.1) },
    )
  let reviewed =
    variant(
      "reviewed",
      pair(
        numbered,
        codec.enum([#("approve", switch.Approve), #("reject", switch.Reject)]),
      ),
      fn(p) { Reviewed(p.0.0, p.0.1, p.1) },
    )
  let grid =
    variant(
      "grid answered",
      pair(
        numbered,
        codec.enum([
          #("accepted", switch.GridAccepted),
          #("refused", switch.GridRefused),
          #("undone", switch.GridUndone),
          #("too late", switch.GridTooLate),
        ]),
      ),
      fn(p) { GridAnswered(p.0.0, p.0.1, p.1) },
    )
  let withdraw = variant("withdraw", numbered, fn(p) { Withdraw(p.0, p.1) })
  let overdue =
    variant("payment overdue", pair(household(), month()), fn(p) {
      PaymentOverdue(p.0, p.1)
    })
  let corrected =
    variant("month corrected", household(), switch.MonthCorrected(_, Ours))
  let time_up = variant("time up", household(), switch.TimeUp(_, Ours))
  use command <- codec.variants([
    case_of(start),
    case_of(debt),
    case_of(meter),
    case_of(reviewed),
    case_of(grid),
    case_of(withdraw),
    case_of(overdue),
    case_of(corrected),
    case_of(time_up),
  ])
  case command {
    Start(household, number, Ours) -> tag(start, #(household, number))
    DebtAnswered(household, number, answer) ->
      tag(debt, #(#(household, number), answer))
    MeterAnswered(household, number, answer) ->
      tag(meter, #(#(household, number), answer))
    Reviewed(household, number, verdict) ->
      tag(reviewed, #(#(household, number), verdict))
    GridAnswered(household, number, answer) ->
      tag(grid, #(#(household, number), answer))
    Withdraw(household, number) -> tag(withdraw, #(household, number))
    PaymentOverdue(household, month) -> tag(overdue, #(household, month))
    switch.MonthCorrected(household, Ours) -> tag(corrected, household)
    switch.TimeUp(household, Ours) -> tag(time_up, household)
  }
}

fn debt() -> Codec(switch.Debt) {
  let clear = constant("clear", switch.Clear)
  let small = variant("small", codec.integer, switch.Small)
  let large = variant("large", codec.integer, switch.Large)
  use debt <- codec.variants([case_of(clear), case_of(small), case_of(large)])
  case debt {
    switch.Clear -> tag(clear, Nil)
    switch.Small(cents) -> tag(small, cents)
    switch.Large(cents) -> tag(large, cents)
  }
}

pub fn switch_refusal() -> Codec(switch.Refusal) {
  let none = constant("no switch", NoSwitch)
  let open = constant("switch open", switch.SwitchOpen)
  let another = variant("another number", codec.integer, AnotherNumber)
  let not_now = constant("not now", NotNow)
  use refusal <- codec.variants([
    case_of(none),
    case_of(open),
    case_of(another),
    case_of(not_now),
  ])
  case refusal {
    NoSwitch -> tag(none, Nil)
    switch.SwitchOpen -> tag(open, Nil)
    AnotherNumber(latest) -> tag(another, latest)
    NotNow -> tag(not_now, Nil)
  }
}

pub fn switch_state() -> Codec(Option(Switch)) {
  codec.map(
    pair(codec.integer, stage()),
    format: "switch",
    into: fn(switch: Switch) { #(switch.number, switch.stage) },
    from: fn(p) { Ok(Switch(p.0, p.1)) },
  )
  |> codec.option
}

pub fn switch_facts() -> Codec(switch.Months) {
  codec.enum([
    #("unread", switch.Unread),
    #("as offered", switch.AsOffered),
    #("corrected", switch.Corrected),
  ])
}
