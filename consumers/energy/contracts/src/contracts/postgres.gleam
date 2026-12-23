//// The ports over the tables of the migration, and what an application reads
//// outside any turn.

import contracts.{type Closing, type Ports, Closing, Ports}
import contracts/contract.{
  type Period, type TariffStarted, Begin, Change, Period, TariffStarted,
}
import contracts/formats.{Row}
import contracts/ids.{
  type Household, type OfferId, type TariffId, Household, OfferId, TariffId,
}
import contracts/month.{type Month, Month}
import contracts/offer.{type Offer, Offer, Put, Save, Stand, Terms, Used}
import contracts/sql
import contracts/switch.{type Stage, type Switch, Switch}
import contracts/tariff.{type Tariff, Closed, OnSale, Prices, Tariff}
import contracts/usage.{type Heard, type Newest, type Resting, Resting}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import shire/error.{type Fault}
import shire/port.{
  type Db, type Failure, type Postgres, type Reading, type Step, type Writing,
}
import shire/runtime.{type Store}

pub fn ports() -> Ports(Postgres) {
  Ports(
    tariff: port.postgres(
      load: fn(db, c: tariff.Command) {
        use tariff <- result.map(read_tariff(db, c.tariff))
        #(tariff, Nil)
      },
      save: fn(db, s) {
        let Tariff(prices: Prices(day, night, fee), sale:) = s.change
        let id = s.command.tariff.id
        port.wrote(
          db,
          sql.put_tariff(_, id, day, night, fee, sale == OnSale),
          rows: 1,
        )
      },
    ),
    contract: port.postgres(load: load_contract, save: save_contract),
    use_known: port.postgres(
      load: load_use,
      save: fn(db, s: Step(Heard, Option(Int), Newest)) {
        let #(household, month) = #(
          s.command.household.id,
          s.command.month.count,
        )
        port.wrote(
          db,
          sql.put_version(_, household, month, s.change.version),
          rows: 1,
        )
      },
    ),
    offer: port.postgres(load: load_offer, save: save_offer),
    switch: port.postgres(load: load_switch, save: save_switch),
    closing: port.postgres(load: load_closing, save: fn(db, s) {
      port.wrote(db, sql.forget(_, s.command.id), rows: s.change)
    }),
  )
}

// --- load ------------------------------------------------------------------

pub fn load_contract(
  db: Db(Reading),
  c: contract.Command,
) -> Result(#(Option(Period), Option(#(TariffId, Tariff))), Failure) {
  use latest <- result.try(
    port.optional(db, sql.latest_period(_, c.household.id)),
  )
  let latest =
    option.map(latest, fn(row) {
      Period(Month(row.month), TariffId(row.tariff))
    })
  use tariff <- result.map(case c {
    Begin(tariff: id, ..) -> {
      use tariff <- result.map(read_tariff(db, id))
      option.map(tariff, fn(tariff) { #(id, tariff) })
    }
    Change(household:, switch:, ..) -> {
      use row <- result.map(
        port.optional(db, sql.tariff_of_switch(_, household.id, switch)),
      )
      use row <- option.map(row)
      let prices = Prices(row.day_price, row.night_price, row.monthly_fee)
      #(TariffId(row.tariff), Tariff(prices, sale(row.on_sale)))
    }
  })
  #(latest, tariff)
}

fn load_use(
  db: Db(Reading),
  c: Heard,
) -> Result(#(Option(Int), Resting), Failure) {
  let #(household, month) = #(c.household.id, c.month.count)
  use known <- result.try(port.optional(db, sql.version(_, household, month)))
  use resting <- result.map(
    port.rows(db, sql.resting(_, household, month, c.version)),
  )
  let #(offers, switches) =
    list.partition(resting, fn(row) { row.switch == None })
  #(
    option.map(known, fn(row) { row.version }),
    Resting(
      offers: list.map(offers, fn(row) { OfferId(row.offer) }),
      switch: switches != [],
    ),
  )
}

pub fn load_offer(
  db: Db(Reading),
  c: offer.Command,
) -> Result(#(Option(Offer), offer.Facts), Failure) {
  use offer <- result.try(read_offer(db, c.household, c.offer))
  let terms = case c {
    Save(terms:, ..) -> Some(terms)
    _ -> option.map(offer, fn(offer) { offer.terms })
  }
  use tariff <- result.try(case terms {
    Some(terms) -> read_tariff(db, terms.tariff)
    None -> Ok(None)
  })
  let used = option.map(terms, fn(t) { t.months }) |> option.unwrap([])
  let months = list.map(used, fn(used) { used.month.count })
  let versions = list.map(used, fn(used) { used.version })
  use corrected <- result.try(
    port.rows(db, sql.corrected(_, c.household.id, months, versions)),
  )
  use next_switch <- result.map(next_switch(db, c.household))
  let facts =
    offer.Facts(
      sale: option.map(tariff, fn(tariff) { tariff.sale }),
      corrected: list.map(corrected, fn(row) { Month(row.month) }),
      next_switch:,
    )
  #(offer, facts)
}

/// The number of the household's next switch, unless one is under way.
fn next_switch(
  db: Db(access),
  household: Household,
) -> Result(Option(Int), Failure) {
  use row <- result.map(port.one(db, sql.switch_numbers(_, household.id)))
  case row.taken == row.ended {
    True -> Some(row.taken + 1)
    False -> None
  }
}

fn load_closing(
  db: Db(access),
  household: Household,
) -> Result(#(Bool, Closing), Failure) {
  use kept <- result.try(port.one(db, sql.kept(_, household.id)))
  use next <- result.map(next_switch(db, household))
  #(kept.is_known, Closing(offers: kept.offers, is_switching: next == None))
}

fn load_switch(
  db: Db(Reading),
  c: switch.Command,
) -> Result(#(Option(Switch), switch.Months), Failure) {
  use latest <- result.try(read_switch(db, c.household))
  let number = case c, latest {
    switch.Start(number:, ..), _ -> Some(number)
    switch.MonthCorrected(..), Some(latest) -> Some(latest.number)
    _, _ -> None
  }
  use months <- result.map(case number {
    None -> Ok(switch.Unread)
    Some(number) -> {
      use row <- result.map(
        port.one(db, sql.switch_corrected(_, c.household.id, number)),
      )
      case row.corrected {
        True -> switch.Corrected
        False -> switch.AsOffered
      }
    }
  })
  #(latest, months)
}

fn read_tariff(
  db: Db(access),
  id: TariffId,
) -> Result(Option(Tariff), Failure) {
  use row <- result.map(port.optional(db, sql.tariff(_, id.id)))
  use row <- option.map(row)
  let prices = Prices(row.day_price, row.night_price, row.monthly_fee)
  Tariff(prices, sale(row.on_sale))
}

fn sale(on_sale: Bool) -> tariff.Sale {
  case on_sale {
    True -> OnSale
    False -> Closed
  }
}

fn read_offer(
  db: Db(access),
  household: Household,
  id: OfferId,
) -> Result(Option(Offer), Failure) {
  use row <- result.try(port.optional(db, sql.offer(_, household.id, id.id)))
  case row {
    None -> Ok(None)
    Some(row) -> {
      use months <- result.try(
        port.rows(db, sql.offer_months(_, household.id, id.id)),
      )
      let months = list.map(months, fn(m) { Used(Month(m.month), m.version) })
      let terms = Terms(TariffId(row.tariff), row.present, row.offered, months)
      formats.row_standing(#(row.standing, row.switch))
      |> result.map(fn(standing) { Some(Offer(terms, standing)) })
      |> result.replace_error(port.unexpected("standing " <> row.standing))
    }
  }
}

fn read_switch(
  db: Db(access),
  household: Household,
) -> Result(Option(Switch), Failure) {
  use row <- result.try(port.optional(db, sql.switch(_, household.id)))
  case row {
    None -> Ok(None)
    Some(row) -> {
      use stage <- result.map(stage(
        row.stage,
        row.cents,
        row.overdue,
        row.starts,
      ))
      Some(Switch(row.number, stage))
    }
  }
}

fn stage(
  stage: String,
  cents: Option(Int),
  overdue: Option(Int),
  starts: Option(Int),
) -> Result(Stage, Failure) {
  let month = option.map(_, Month)
  formats.row_stage(Row(stage, cents, month(overdue), month(starts)))
  |> result.replace_error(port.unexpected("stage " <> stage))
}

// --- save ------------------------------------------------------------------

pub fn save_contract(
  db: Db(Writing),
  s: Step(contract.Command, Option(Period), TariffStarted),
) -> Result(Nil, Failure) {
  let TariffStarted(household:, from:, tariff:, ..) = s.change
  port.wrote(
    db,
    sql.add_period(_, household.id, from.count, tariff.id),
    rows: 1,
  )
}

pub fn save_offer(
  db: Db(Writing),
  s: Step(offer.Command, Option(Offer), offer.Change),
) -> Result(Nil, Failure) {
  let #(household, id) = #(s.command.household.id, s.command.offer.id)
  case s.change {
    Put(Terms(tariff:, present:, offered:, months:)) -> {
      use _ <- result.try(port.wrote(
        db,
        sql.add_offer(_, household, id, tariff.id, present, offered),
        rows: 1,
      ))
      port.each(
        db,
        months,
        key: fn(used) { int.to_string(used.month.count) },
        query: fn(db, used) {
          sql.add_offer_month(db, household, id, used.month.count, used.version)
        },
      )
    }
    Stand(standing) -> {
      let #(standing, switch) = formats.standing_row(standing)
      port.wrote(
        db,
        sql.end_offer(_, household, id, standing, option.values([switch])),
        rows: 1,
      )
    }
  }
}

fn save_switch(
  db: Db(Writing),
  s: Step(switch.Command, Option(Switch), Switch),
) -> Result(Nil, Failure) {
  let Switch(number:, stage:) = s.change
  let Row(stage:, cents:, overdue:, starts:) = formats.stage_row(stage)
  let months = fn(month: Option(Month)) {
    option.values([option.map(month, fn(month) { month.count })])
  }
  port.wrote(
    db,
    sql.put_switch(
      _,
      s.command.household.id,
      number,
      stage,
      option.values([cents]),
      months(overdue),
      months(starts),
    ),
    rows: 1,
  )
}

// --- outside a turn --------------------------------------------------------

pub fn stored_tariff(
  store: Store(Postgres),
  id: TariffId,
) -> Result(Option(Tariff), Fault) {
  runtime.read(store, read_tariff(_, id))
}

pub fn stored_offer(
  store: Store(Postgres),
  household: Household,
  id: OfferId,
) -> Result(Option(Offer), Fault) {
  runtime.read(store, read_offer(_, household, id))
}

pub fn stored_switch(
  store: Store(Postgres),
  household: Household,
) -> Result(Option(Switch), Fault) {
  runtime.read(store, read_switch(_, household))
}

/// The newest one first.
pub fn periods(
  store: Store(Postgres),
  household: Household,
) -> Result(List(Period), Fault) {
  use db <- runtime.read(store)
  use rows <- result.map(port.rows(db, sql.periods(_, household.id)))
  use row <- list.map(rows)
  Period(Month(row.month), TariffId(row.tariff))
}

/// The months that are known, with their versions.
pub fn versions(
  store: Store(Postgres),
  household: Household,
) -> Result(List(#(Month, Int)), Fault) {
  use db <- runtime.read(store)
  use rows <- result.map(port.rows(db, sql.versions(_, household.id)))
  use row <- list.map(rows)
  #(Month(row.month), row.version)
}

/// Whether contracts has rows of the household, and whether one of its switches is
/// under way.
pub fn closing(
  store: Store(Postgres),
  household: Household,
) -> Result(#(Bool, Closing), Fault) {
  runtime.read(store, load_closing(_, household))
}

/// The switches that have not ended. The stage says whom each waits for. One that
/// is `Unclear` waits until a person has asked the grid operator by telephone,
/// because no deadline ends that.
pub fn open_switches(
  store: Store(Postgres),
) -> Result(List(#(Household, Switch)), Fault) {
  use db <- runtime.read(store)
  use rows <- result.try(port.rows(db, sql.open_switches))
  use row <- list.try_map(rows)
  use stage <- result.map(stage(row.stage, row.cents, row.overdue, row.starts))
  #(Household(row.household), Switch(row.number, stage))
}
