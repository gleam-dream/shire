//// The ports over a value: a file for each household. Tests and simulations use
//// them.

import contracts.{type Ports, Closing, Ports}
import contracts/contract.{
  type Period, type TariffStarted, Begin, Change, Period,
}
import contracts/ids.{type Household, type OfferId, type TariffId}
import contracts/month.{type Month}
import contracts/offer.{type Offer, type Terms, Accepted, Save, Saved}
import contracts/switch.{type Switch}
import contracts/tariff.{type Tariff}
import contracts/usage.{type Newest, Resting}
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import shire/port.{type Memory, type Port, type Step}

pub type Books {
  Books(tariffs: Dict(TariffId, Tariff), files: Dict(Household, File))
}

pub type File {
  File(
    /// The newest one first.
    periods: List(Period),
    versions: Dict(Month, Int),
    offers: Dict(OfferId, Offer),
    switch: Option(Switch),
  )
}

pub fn empty() -> Books {
  Books(tariffs: dict.new(), files: dict.new())
}

pub fn file(books: Books, household: Household) -> File {
  dict.get(books.files, household)
  |> result.unwrap(File([], dict.new(), dict.new(), None))
}

/// The constraints `one_tariff_a_month` and `one_offer_a_switch` of the tables.
pub fn constrained(
  port: Port(Memory(Books), c, s, f, d),
) -> Port(Memory(Books), c, s, f, d) {
  use books: Books <- port.constrained(port)
  use file <- list.try_each(dict.values(books.files))
  let months = list.map(file.periods, fn(period) { period.from })
  let switches = numbers(file)
  case list.unique(months) == months, list.unique(switches) == switches {
    False, _ -> Error("one_tariff_a_month")
    True, False -> Error("one_offer_a_switch")
    True, True -> Ok(Nil)
  }
}

pub fn ports() -> Ports(Memory(Books)) {
  Ports(
    tariff: port.memory(
      load: fn(books: Books, c: tariff.Command) {
        #(dict.get(books.tariffs, c.tariff) |> option.from_result, Nil)
      },
      save: fn(books, s) {
        let tariffs = dict.insert(books.tariffs, s.command.tariff, s.change)
        Books(..books, tariffs:)
      },
    ),
    contract: port.memory(load: load_contract, save: save_contract)
      |> constrained,
    use_known: port.memory(
      load: fn(books, c: usage.Heard) {
        let file = file(books, c.household)
        let rests = fn(offer: Offer) {
          use used <- list.any(offer.terms.months)
          used.month == c.month && used.version < c.version
        }
        let offers =
          dict.filter(file.offers, fn(_, offer) {
            offer.standing == Saved && rests(offer)
          })
          |> dict.keys
          |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
        let switch = case file.switch {
          Some(latest) ->
            switch.is_open(latest.stage)
            && result.map(accepted(file, latest.number), rests)
            |> result.unwrap(False)
          None -> False
        }
        #(
          dict.get(file.versions, c.month) |> option.from_result,
          Resting(offers:, switch:),
        )
      },
      save: fn(books, s: Step(usage.Heard, Option(Int), Newest)) {
        use file <- amend(books, s.command.household)
        let versions =
          dict.insert(file.versions, s.command.month, s.change.version)
        File(..file, versions:)
      },
    ),
    offer: port.memory(load: load_offer, save: save_offer) |> constrained,
    switch: port.memory(
      load: fn(books, c: switch.Command) {
        let file = file(books, c.household)
        let number = case c, file.switch {
          switch.Start(number:, ..), _ -> Ok(number)
          switch.MonthCorrected(..), Some(latest) -> Ok(latest.number)
          _, _ -> Error(Nil)
        }
        let months = case number {
          Error(Nil) -> switch.Unread
          Ok(number) ->
            case accepted(file, number) {
              Ok(offer) ->
                case corrected(file, offer.terms) {
                  [] -> switch.AsOffered
                  _ -> switch.Corrected
                }
              Error(Nil) -> switch.AsOffered
            }
        }
        #(file.switch, months)
      },
      save: fn(books, s) {
        use file <- amend(books, s.command.household)
        File(..file, switch: s.after)
      },
    ),
    closing: port.memory(
      load: fn(books: Books, household) {
        let file = file(books, household)
        let closing = Closing(dict.size(file.offers), next_switch(file) == None)
        #(dict.has_key(books.files, household), closing)
      },
      save: fn(books, s) {
        Books(..books, files: dict.delete(books.files, s.command))
      },
    ),
  )
}

pub fn load_contract(
  books: Books,
  c: contract.Command,
) -> #(Option(Period), Option(#(TariffId, Tariff))) {
  let file = file(books, c.household)
  let id = case c {
    Begin(tariff:, ..) -> Ok(tariff)
    Change(switch:, ..) ->
      accepted(file, switch) |> result.map(fn(o) { o.terms.tariff })
  }
  let tariff = {
    use id <- result.try(id)
    use tariff <- result.map(dict.get(books.tariffs, id))
    #(id, tariff)
  }
  #(list.first(file.periods) |> option.from_result, option.from_result(tariff))
}

pub fn save_contract(
  books: Books,
  s: Step(contract.Command, Option(Period), TariffStarted),
) -> Books {
  use file <- amend(books, s.command.household)
  let period = Period(s.change.from, s.change.tariff)
  File(..file, periods: [period, ..file.periods])
}

pub fn load_offer(
  books: Books,
  c: offer.Command,
) -> #(Option(Offer), offer.Facts) {
  let file = file(books, c.household)
  let offer = dict.get(file.offers, c.offer) |> option.from_result
  let terms = case c {
    Save(terms:, ..) -> Some(terms)
    _ -> option.map(offer, fn(offer) { offer.terms })
  }
  let tariff = {
    use terms <- option.then(terms)
    dict.get(books.tariffs, terms.tariff) |> option.from_result
  }
  #(
    offer,
    offer.Facts(
      sale: option.map(tariff, fn(tariff) { tariff.sale }),
      corrected: option.map(terms, corrected(file, _)) |> option.unwrap([]),
      next_switch: next_switch(file),
    ),
  )
}

pub fn save_offer(
  books: Books,
  s: Step(offer.Command, Option(Offer), offer.Change),
) -> Books {
  use file <- amend(books, s.command.household)
  let assert Some(offer) = s.after
  File(..file, offers: dict.insert(file.offers, s.command.offer, offer))
}

fn amend(
  books: Books,
  household: Household,
  change: fn(File) -> File,
) -> Books {
  let changed = change(file(books, household))
  Books(..books, files: dict.insert(books.files, household, changed))
}

/// The offer that a switch came from.
pub fn accepted(file: File, number: Int) -> Result(Offer, Nil) {
  dict.values(file.offers)
  |> list.find(fn(offer) { offer.standing == Accepted(number) })
}

/// The months of these terms that have a newer version by now, in order.
pub fn corrected(file: File, terms: Terms) -> List(Month) {
  use used <- list.filter_map(terms.months)
  case dict.get(file.versions, used.month) {
    Ok(version) if version > used.version -> Ok(used.month)
    _ -> Error(Nil)
  }
}

/// The numbers of the switches that accepted offers have taken.
fn numbers(file: File) -> List(Int) {
  use offer <- list.filter_map(dict.values(file.offers))
  case offer.standing {
    Accepted(number) -> Ok(number)
    _ -> Error(Nil)
  }
}

fn next_switch(file: File) -> Option(Int) {
  let taken = list.fold(numbers(file), 0, int.max)
  let ended = case file.switch {
    Some(latest) ->
      case switch.is_open(latest.stage) {
        True -> 0
        False -> latest.number
      }
    None -> 0
  }
  case taken == ended {
    True -> Some(taken + 1)
    False -> None
  }
}
