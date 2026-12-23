//// Each row of the offer's table, and what is refused.

import contracts/ids.{Household, OfferId, TariffId}
import contracts/internal.{Ours, most}
import contracts/month.{Month}
import contracts/offer.{
  type Command, type Facts, type Terms, Accept, Accepted, Discard, Discarded,
  Expired, Facts, InvalidMonths, InvalidTotal, MonthCorrected, MonthsCorrected,
  NoOffer, NotSaved, NothingCorrected, Offer, OfferExists, Outdated, Put, Save,
  Saved, Stand, SwitchOpen, Terms, TimeUp, Used,
}
import contracts/tariff.{Closed, OnSale}
import gleam/int
import gleam/list
import gleam/option.{None, Some}

const h = Household("h1")

const id = OfferId("o1")

const january = Month(24_312)

const february = Month(24_313)

fn terms() -> Terms {
  Terms(TariffId("night"), present: 90_000, offered: 80_000, months: [
    Used(january, 1),
    Used(february, 2),
  ])
}

fn free() -> Facts {
  Facts(sale: Some(OnSale), corrected: [], next_switch: Some(1))
}

fn save(terms: Terms) {
  offer.decide(None, free(), Save(h, id, terms))
}

fn saved(facts: Facts, command: Command) {
  offer.decide(Some(Offer(terms(), Saved)), facts, command)
}

pub fn an_offer_is_saved_once_test() {
  assert save(terms()) == Ok(Put(terms()))
  assert saved(free(), Save(h, id, terms())) == Error(OfferExists)
}

pub fn only_a_tariff_on_sale_is_offered_test() {
  let save = fn(sale) {
    offer.decide(None, Facts(..free(), sale:), Save(h, id, terms()))
  }
  assert save(None) == Error(offer.NoTariff)
  assert save(Some(Closed)) == Error(offer.TariffClosed)
}

pub fn no_offer_is_saved_that_is_outdated_already_test() {
  let facts = Facts(..free(), corrected: [january])
  assert offer.decide(None, facts, Save(h, id, terms()))
    == Error(MonthsCorrected([january]))
}

pub fn a_total_fits_its_column_test() {
  use total <- list.each([-1, most + 1])
  assert save(Terms(..terms(), present: total)) == Error(InvalidTotal)
  assert save(Terms(..terms(), offered: total)) == Error(InvalidTotal)
}

pub fn an_offer_rests_on_one_to_twelve_months_in_order_test() {
  let on = fn(months) { save(Terms(..terms(), months:)) }
  let months = fn(count) {
    int.range(count, 0, [], fn(months, back) {
      [Used(Month(24_312 + back), 1), ..months]
    })
  }
  let assert Ok(_) = on(months(1))
  let assert Ok(_) = on(months(12))
  assert on(months(13)) == Error(InvalidMonths)
  assert on([]) == Error(InvalidMonths)
  assert on([Used(february, 1), Used(january, 1)]) == Error(InvalidMonths)
  assert on([Used(january, 1), Used(january, 2)]) == Error(InvalidMonths)
}

pub fn accepting_takes_the_number_of_the_next_switch_test() {
  assert saved(Facts(..free(), next_switch: Some(3)), Accept(h, id))
    == Ok(Stand(Accepted(3)))
}

pub fn accepting_is_refused_with_its_reason_test() {
  let accept = saved(_, Accept(h, id))
  assert accept(Facts(..free(), corrected: [january]))
    == Error(MonthsCorrected([january]))
  assert accept(Facts(..free(), sale: Some(Closed)))
    == Error(offer.TariffClosed)
  assert accept(Facts(..free(), next_switch: None)) == Error(SwitchOpen)
}

pub fn a_saved_offer_ends_test() {
  assert saved(free(), Discard(h, id)) == Ok(Stand(Discarded))
  assert saved(free(), TimeUp(h, id, Ours)) == Ok(Stand(Expired))
  assert saved(
      Facts(..free(), corrected: [january]),
      MonthCorrected(h, id, Ours),
    )
    == Ok(Stand(Outdated))
  assert saved(free(), MonthCorrected(h, id, Ours)) == Error(NothingCorrected)
}

pub fn an_end_is_an_end_test() {
  use standing <- list.each([Accepted(1), Discarded, Expired, Outdated])
  use command <- list.each(later())
  let facts = Facts(..free(), corrected: [january])
  assert offer.decide(Some(Offer(terms(), standing)), facts, command)
    == Error(NotSaved(standing))
}

pub fn an_offer_that_was_never_saved_test() {
  use command <- list.each(later())
  assert offer.decide(None, free(), command) == Error(NoOffer)
}

fn later() -> List(Command) {
  [
    Accept(h, id),
    Discard(h, id),
    MonthCorrected(h, id, Ours),
    TimeUp(h, id, Ours),
  ]
}
