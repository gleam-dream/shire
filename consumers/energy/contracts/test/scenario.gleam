//// One list of commands for both stores, with how what each comes to begins.

import contracts.{type Contracts, Waits}
import contracts/contract.{Begin, MonthTaken}
import contracts/ids.{type Household, Household, OfferId, TariffId}
import contracts/internal.{most}
import contracts/month.{Month}
import contracts/offer.{Accept, Discard, Save, Terms, Used}
import contracts/switch.{
  Approve, Clear, DebtAnswered, GridAccepted, GridAnswered, GridRefused,
  GridTooLate, GridUndone, Large, MeterAnswered, PaymentOverdue, Ready, Reject,
  Reviewed, Small, Unable, Withdraw,
}
import contracts/tariff.{Close, Open, Prices}
import contracts/usage.{Heard}
import gleam/list
import gleam/option.{None, Some}
import gleam/time/duration
import gleam/time/timestamp
import shire/conformance.{type Step, call, deliver}
import shire/runtime.{type Store, Accepted, Refused}
import shire/workflow.{type Address}

pub const january = Month(24_312)

pub const february = Month(24_313)

pub const night = TariffId("night")

pub const first = OfferId("first")

pub const second = OfferId("second")

/// Everything is due at once but the end of an offer: that is waited for, and
/// nothing else is delivered while one is open for so long.
pub fn waits() -> contracts.Waits {
  let soon = duration.milliseconds(1)
  Waits(offer: duration.seconds(3), review: soon, grid: soon, first_day: fn(_) {
    timestamp.unix_epoch
  })
}

pub fn terms() -> offer.Terms {
  Terms(night, present: 90_000, offered: 80_000, months: [
    Used(january, 1),
    Used(february, 1),
  ])
}

/// What two ports that forget to look come to: one does not see the household's
/// periods, and the other not that an accepted offer has the next number. The
/// constraints refuse for them.
pub fn careless(app: Contracts(mode), store: Store(mode)) -> Nil {
  let h = Household("careless")
  let prices = Prices(day: 30_000, night: 18_000, monthly_fee: 900)
  let store = submit(store, "careless open", app.tariff, Open(night, prices)).0
  let begin = Begin(h, night, january)
  let #(store, came) = submit(store, "careless begin", app.contract, begin)
  assert came == Accepted(Nil)
  let #(store, came) = submit(store, "careless again", app.contract, begin)
  assert came == Refused(MonthTaken)
  let offers = [first, second]
  let store = {
    use store, id <- list.fold(offers, store)
    submit(store, "careless " <> id.id, app.offer, Save(h, id, terms())).0
  }
  let #(store, came) = submit(store, "careless 1", app.offer, Accept(h, first))
  assert came == Accepted(offer.Accepted(1))
  let #(_, came) = submit(store, "careless 2", app.offer, Accept(h, second))
  assert came == Refused(offer.SwitchOpen)
}

fn submit(
  store: Store(mode),
  id: String,
  address: Address(c, a, r),
  command: c,
) -> #(Store(mode), runtime.Outcome(a, r)) {
  let assert Ok(done) = runtime.submit(store, id, address, command)
  done
}

/// The households that the steps name.
pub fn households() -> List(Household) {
  use id <- list.map([
    "clear", "debt", "large", "meter", "late", "rejected", "slow", "undone",
    "corrected", "race", "expired", "leaves",
  ])
  Household(id)
}

pub fn steps(app: Contracts(mode)) -> List(#(Step, String)) {
  list.flatten([
    tariffs(app),
    all_clear(app),
    reviewed(app),
    refused(app),
    undone(app),
    corrected(app),
    offers(app),
    leaves(app),
  ])
}

fn now(came_to: String) -> #(Step, String) {
  #(deliver(within: duration.seconds(1)), came_to)
}

/// An offer accepted, and its switch started.
fn started(app: Contracts(mode), h: Household) -> List(#(Step, String)) {
  [
    #(
      call(h.id <> " saves", app.offer, Save(h, first, terms())),
      "accepted Saved",
    ),
    #(
      call(h.id <> " accepts", app.offer, Accept(h, first)),
      "accepted Accepted(1)",
    ),
    now("accepted Checking(AwaitingBoth, None)"),
  ]
}

/// The same with both answers, so that the grid is asked.
fn asked(app: Contracts(mode), h: Household) -> List(#(Step, String)) {
  list.append(started(app, h), [
    #(
      call(h.id <> " debt", app.switch, DebtAnswered(h, 1, Clear)),
      "accepted Checking(AwaitingMeter(None), None)",
    ),
    #(
      call(h.id <> " meter", app.switch, MeterAnswered(h, 1, Ready)),
      "accepted AskingGrid(Switching(GoOn))",
    ),
  ])
}

fn tariffs(app: Contracts(mode)) -> List(#(Step, String)) {
  let prices = Prices(day: 30_000, night: 18_000, monthly_fee: 900)
  let tariff = fn(id, command) { call(id, app.tariff, command) }
  [
    #(tariff("open", Open(night, prices)), "accepted Nil"),
    #(tariff("again", Open(night, prices)), "refused TariffExists"),
    #(
      tariff("dearest", Open(TariffId("old"), Prices(most, most, most))),
      "accepted Nil",
    ),
    #(
      tariff("too dear", Open(TariffId("dear"), Prices(0, 0, most + 1))),
      "refused InvalidPrices",
    ),
    #(tariff("close", Close(TariffId("old"))), "accepted Nil"),
    #(tariff("close again", Close(TariffId("old"))), "refused AlreadyClosed"),
    #(tariff("close none", Close(TariffId("none"))), "refused NoTariff"),
  ]
}

fn all_clear(app: Contracts(mode)) -> List(#(Step, String)) {
  let h = Household("clear")
  let begin = fn(id, tariff, from) {
    call(id, app.contract, Begin(h, TariffId(tariff), from))
  }
  let grid = fn(id, answer) { call(id, app.switch, GridAnswered(h, 1, answer)) }
  list.flatten([
    [
      #(begin("unknown", "none", january), "refused NoTariff"),
      #(begin("closed", "old", january), "refused TariffClosed"),
      #(begin("ahead", "night", Month(119_999)), "refused MonthAhead"),
      #(begin("begin", "night", january), "accepted Nil"),
      now("unheard"),
      #(begin("begin again", "night", january), "refused HasContract"),
      #(call("nobody", app.switch, Withdraw(h, 1)), "refused NoSwitch"),
    ],
    asked(app, h),
    [
      #(grid("accepts", GridAccepted), "accepted Scheduled"),
      #(grid("accepts twice", GridAccepted), "refused NotNow"),
      now("accepted Active"),
      // The period, and its event, which nobody hears in this package.
      now("accepted Nil"),
      now("unheard"),
      #(
        call("old number", app.switch, Withdraw(h, 2)),
        "refused AnotherNumber(1)",
      ),
      // The next one has the next number.
      #(
        call("saves more", app.offer, Save(h, second, terms())),
        "accepted Saved",
      ),
      #(
        call("accepts more", app.offer, Accept(h, second)),
        "accepted Accepted(2)",
      ),
      now("accepted Checking(AwaitingBoth, None)"),
      #(call("withdraws", app.switch, Withdraw(h, 2)), "accepted Withdrawn"),
    ],
  ])
}

fn reviewed(app: Contracts(mode)) -> List(#(Step, String)) {
  let switch = fn(h, id, command) {
    let Household(name) = h
    call(name <> " " <> id, app.switch, command)
  }
  let debt = Household("debt")
  let late = Household("late")
  let rejected = Household("rejected")
  let slow = Household("slow")
  list.flatten([
    started(app, debt),
    [
      #(
        switch(debt, "meter", MeterAnswered(debt, 1, Ready)),
        "accepted Checking(AwaitingDebt, None)",
      ),
      #(
        switch(debt, "small", DebtAnswered(debt, 1, Small(500))),
        "accepted Review(SmallDebt(500))",
      ),
      #(
        switch(debt, "approved", Reviewed(debt, 1, Approve)),
        "accepted AskingGrid(Switching(GoOn))",
      ),
      #(
        switch(debt, "grid", GridAnswered(debt, 1, GridRefused)),
        "accepted Refused(ByGrid)",
      ),
    ],
    started(app, late),
    [
      #(
        switch(late, "overdue", PaymentOverdue(late, january)),
        "accepted Checking(AwaitingBoth, Some(Month(24312)))",
      ),
      #(
        switch(late, "small", DebtAnswered(late, 1, Small(500))),
        "accepted Checking(AwaitingMeter(Some(500)), Some(Month(24312)))",
      ),
      #(
        switch(late, "meter", MeterAnswered(late, 1, Ready)),
        "accepted Review(LatePayment(Month(24312)))",
      ),
      now("accepted Refused(NotReviewed)"),
    ],
    started(app, rejected),
    [
      #(
        switch(rejected, "small", DebtAnswered(rejected, 1, Small(500))),
        "accepted Checking(AwaitingMeter(Some(500)), None)",
      ),
      #(
        switch(rejected, "meter", MeterAnswered(rejected, 1, Ready)),
        "accepted Review(SmallDebt(500))",
      ),
      #(
        switch(rejected, "no", Reviewed(rejected, 1, Reject)),
        "accepted Refused(Rejected)",
      ),
    ],
    asked(app, slow),
    [
      now("accepted Unclear(Switching(GoOn))"),
      #(
        switch(slow, "withdraws", Withdraw(slow, 1)),
        "accepted Unclear(Switching(TakeBack))",
      ),
      #(
        switch(slow, "grid accepts", GridAnswered(slow, 1, GridAccepted)),
        "accepted AskingGrid(Undoing(",
      ),
      now("accepted Unclear(Undoing("),
      // The day has passed.
      #(
        switch(slow, "too late", GridAnswered(slow, 1, GridTooLate)),
        "accepted Active",
      ),
      now("accepted Nil"),
      now("unheard"),
    ],
  ])
}

fn refused(app: Contracts(mode)) -> List(#(Step, String)) {
  let large = Household("large")
  let meter = Household("meter")
  list.flatten([
    started(app, large),
    [
      #(
        call("large", app.switch, DebtAnswered(large, 1, Large(90_000))),
        "accepted Refused(LargeDebt(90000))",
      ),
      #(
        call("after the end", app.switch, MeterAnswered(large, 1, Ready)),
        "refused NotNow",
      ),
    ],
    started(app, meter),
    [
      #(
        call("unable", app.switch, MeterAnswered(meter, 1, Unable)),
        "accepted Refused(NoNightMeter)",
      ),
    ],
  ])
}

fn undone(app: Contracts(mode)) -> List(#(Step, String)) {
  let h = Household("undone")
  list.append(asked(app, h), [
    #(
      call("overdue", app.switch, PaymentOverdue(h, february)),
      "accepted AskingGrid(Switching(TakeBack))",
    ),
    #(
      call("grid accepts", app.switch, GridAnswered(h, 1, GridAccepted)),
      "accepted AskingGrid(Undoing(",
    ),
    #(
      call("grid undid", app.switch, GridAnswered(h, 1, GridUndone)),
      "accepted Withdrawn",
    ),
  ])
}

fn corrected(app: Contracts(mode)) -> List(#(Step, String)) {
  let h = Household("corrected")
  let newer = Terms(..terms(), months: [Used(january, 2), Used(february, 1)])
  let hear = fn(id, month, version) {
    call(id, app.use_known, Heard(h, month, version))
  }
  list.flatten([
    [
      #(hear("january", january, 1), "accepted Nil"),
      #(hear("no version", january, 0), "failed Invalid(\"command of use\")"),
      #(
        hear("past the column", january, most + 1),
        "failed Invalid(\"command of use\")",
      ),
    ],
    started(app, h),
    [
      // The first version of a month corrects nothing.
      #(hear("february", february, 1), "accepted Nil"),
      #(hear("january corrected", january, 2), "accepted Nil"),
      now("accepted Outdated"),
      #(hear("january overtaken", january, 1), "refused Older"),
      #(
        call("late save", app.offer, Save(h, second, terms())),
        "refused MonthsCorrected([Month(24312)])",
      ),
      #(call("new save", app.offer, Save(h, second, newer)), "accepted Saved"),
      // The household accepts before the offer hears of the correction.
      #(hear("february corrected", february, 2), "accepted Nil"),
      #(
        call("late accept", app.offer, Accept(h, second)),
        "refused MonthsCorrected([Month(24313)])",
      ),
      now("accepted Outdated"),
      #(
        call("discards", app.offer, Discard(h, second)),
        "refused NotSaved(Outdated)",
      ),
    ],
  ])
}

fn offers(app: Contracts(mode)) -> List(#(Step, String)) {
  let race = Household("race")
  let h = Household("expired")
  let offer = fn(id, command) { call(id, app.offer, command) }
  [
    #(offer("one", Save(race, first, terms())), "accepted Saved"),
    #(offer("two", Save(race, second, terms())), "accepted Saved"),
    #(offer("two again", Save(race, second, terms())), "refused OfferExists"),
    #(offer("accept one", Accept(race, first)), "accepted Accepted(1)"),
    // The first one's switch has not even started.
    #(offer("accept two", Accept(race, second)), "refused SwitchOpen"),
    #(offer("discard two", Discard(race, second)), "accepted Discarded"),
    // It is corrected between the acceptance and the start.
    #(call("just then", app.use_known, Heard(race, january, 2)), "accepted Nil"),
    now("accepted Outdated"),
    #(offer("none", Accept(h, first)), "refused NoOffer"),
    #(
      offer("total", Save(h, first, Terms(..terms(), present: most + 1))),
      "refused InvalidTotal",
    ),
    #(
      offer("no month", Save(h, first, Terms(..terms(), months: []))),
      "refused InvalidMonths",
    ),
    #(
      offer(
        "not sold",
        Save(h, first, Terms(..terms(), tariff: TariffId("old"))),
      ),
      "refused TariffClosed",
    ),
    #(
      offer(
        "not known",
        Save(h, first, Terms(..terms(), tariff: TariffId("none"))),
      ),
      "refused NoTariff",
    ),
    #(offer("waits", Save(h, first, terms())), "accepted Saved"),
    #(deliver(within: duration.seconds(4)), "accepted Expired"),
  ]
}

/// It is not deleted before its switch has ended, and then without a trace: it
/// can begin again, and an old answer finds nothing.
fn leaves(app: Contracts(mode)) -> List(#(Step, String)) {
  let h = Household("leaves")
  let closing = fn(id) { call("leaves: " <> id, app.closing, h) }
  let begin = fn(id) {
    call("leaves: " <> id, app.contract, Begin(h, night, january))
  }
  [
    #(begin("begins"), "accepted Nil"),
    now("unheard"),
    #(
      call("leaves: january", app.use_known, Heard(h, january, 1)),
      "accepted Nil",
    ),
    #(
      call("leaves: saves", app.offer, Save(h, first, terms())),
      "accepted Saved",
    ),
    #(
      call("leaves: accepts", app.offer, Accept(h, first)),
      "accepted Accepted(1)",
    ),
    #(closing("before the start"), "refused Nil"),
    now("accepted Checking(AwaitingBoth, None)"),
    #(closing("under way"), "refused Nil"),
    #(
      call("leaves: withdraws", app.switch, Withdraw(h, 1)),
      "accepted Withdrawn",
    ),
    #(closing("at the end"), "accepted Nil"),
    #(closing("again"), "accepted Nil"),
    #(
      call("leaves: debt", app.switch, DebtAnswered(h, 1, Clear)),
      "refused NoSwitch",
    ),
    #(begin("comes back"), "accepted Nil"),
    now("unheard"),
  ]
}

/// Every stage a switch can be in.
pub fn stages() -> List(switch.Stage) {
  let month = Month(24_312)
  let questions = [
    switch.Switching(switch.GoOn),
    switch.Switching(switch.TakeBack),
    switch.Undoing(month),
  ]
  list.flatten([
    list.flat_map([None, Some(month)], fn(overdue) {
      [
        switch.Checking(switch.AwaitingBoth, overdue),
        switch.Checking(switch.AwaitingDebt, overdue),
        switch.Checking(switch.AwaitingMeter(None), overdue),
        switch.Checking(switch.AwaitingMeter(Some(500)), overdue),
      ]
    }),
    list.map(questions, switch.AskingGrid),
    list.map(questions, switch.Unclear),
    [
      switch.Review(switch.SmallDebt(500)),
      switch.Review(switch.LatePayment(month)),
      switch.Scheduled(month),
      switch.Fixed(month),
      switch.Active(month),
      switch.Refused(switch.LargeDebt(90_000)),
      switch.Refused(switch.NoNightMeter),
      switch.Refused(switch.Rejected),
      switch.Refused(switch.NotReviewed),
      switch.Refused(switch.ByGrid),
      switch.Withdrawn,
      switch.Outdated,
    ],
  ])
}
