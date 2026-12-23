//// What a household simulated and saved. It rests on one version of each month,
//// so a corrected month outdates it.

import contracts/ids.{type Household, type OfferId, type TariffId}
import contracts/internal.{type Ours, most}
import contracts/month.{type Month}
import contracts/tariff.{type Sale, Closed, OnSale}
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Offer {
  Offer(terms: Terms, standing: Standing)
}

/// The tariff, what the months cost under the household's present tariff and
/// under this one, in cents, and which months they are, in order.
pub type Terms {
  Terms(tariff: TariffId, present: Int, offered: Int, months: List(Used))
}

pub type Used {
  Used(month: Month, version: Int)
}

pub type Standing {
  Saved
  /// With the number of the switch that it starts.
  Accepted(switch: Int)
  Discarded
  Expired
  Outdated
}

pub type Command {
  Save(household: Household, offer: OfferId, terms: Terms)
  Accept(household: Household, offer: OfferId)
  Discard(household: Household, offer: OfferId)
  MonthCorrected(household: Household, offer: OfferId, by: Ours)
  TimeUp(household: Household, offer: OfferId, by: Ours)
}

pub type Refusal {
  OfferExists
  InvalidTotal
  /// No month or more than twelve, or one twice or out of order.
  InvalidMonths
  NoTariff
  TariffClosed
  NoOffer
  NotSaved(Standing)
  MonthsCorrected(List(Month))
  SwitchOpen
  NothingCorrected
}

pub type Facts {
  Facts(
    /// Of the offer's tariff.
    sale: Option(Sale),
    /// The months of the offer that have a newer version by now.
    corrected: List(Month),
    /// The number that the household's next switch has, unless one is open.
    next_switch: Option(Int),
  )
}

pub type Change {
  Put(Terms)
  Stand(Standing)
}

pub fn decide(
  offer: Option(Offer),
  facts: Facts,
  command: Command,
) -> Result(Change, Refusal) {
  case command, offer {
    Save(..), Some(_) -> Error(OfferExists)
    Save(terms:, ..), None -> save(terms, facts)
    _, None -> Error(NoOffer)
    _, Some(Offer(standing: Saved, ..)) ->
      case command {
        Accept(..) -> accept(facts)
        Discard(..) -> Ok(Stand(Discarded))
        TimeUp(..) -> Ok(Stand(Expired))
        MonthCorrected(..) if facts.corrected == [] -> Error(NothingCorrected)
        MonthCorrected(..) -> Ok(Stand(Outdated))
        Save(..) -> Error(OfferExists)
      }
    _, Some(Offer(standing:, ..)) -> Error(NotSaved(standing))
  }
}

fn save(terms: Terms, facts: Facts) -> Result(Change, Refusal) {
  let fits = fn(cents) { cents >= 0 && cents <= most }
  let in_order =
    list.window_by_2(terms.months)
    |> list.all(fn(pair) { { pair.0 }.month.count < { pair.1 }.month.count })
  let count = list.length(terms.months)
  use <- bool.guard(
    !fits(terms.present) || !fits(terms.offered),
    Error(InvalidTotal),
  )
  use <- bool.guard(count < 1 || count > 12 || !in_order, Error(InvalidMonths))
  use _ <- result.map(current(facts))
  Put(terms)
}

fn accept(facts: Facts) -> Result(Change, Refusal) {
  use _ <- result.try(current(facts))
  case facts.next_switch {
    Some(number) -> Ok(Stand(Accepted(number)))
    None -> Error(SwitchOpen)
  }
}

/// Whether the tariff is still sold, and the months are what they were.
fn current(facts: Facts) -> Result(Nil, Refusal) {
  case facts.sale, facts.corrected {
    None, _ -> Error(NoTariff)
    Some(Closed), _ -> Error(TariffClosed)
    Some(OnSale), [] -> Ok(Nil)
    Some(OnSale), corrected -> Error(MonthsCorrected(corrected))
  }
}

pub fn evolve(offer: Option(Offer), change: Change) -> Option(Offer) {
  case change {
    Put(terms) -> Some(Offer(terms, Saved))
    Stand(standing) ->
      option.map(offer, fn(offer) { Offer(..offer, standing:) })
  }
}

/// The standing after a change.
pub fn standing(change: Change) -> Standing {
  case change {
    Put(_) -> Saved
    Stand(standing) -> standing
  }
}
