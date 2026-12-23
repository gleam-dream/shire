//// Each way in which the grid operator can answer, and what comes of it. Run on
//// the database that `DATABASE_URL` names, which `supplier/migrate` has
//// migrated: `gleam run -m grid_postgres`.

import contracts.{type Contracts, SwitchOver, Undo}
import contracts/ids.{type Household, Household, OfferId, TariffId}
import contracts/month.{Month}
import contracts/offer.{Accept, Save, Terms, Used}
import contracts/postgres as contracts_postgres
import contracts/switch.{
  type Stage, AskingGrid, ByGrid, Clear, DebtAnswered, Fixed, GoOn, GridAccepted,
  GridRefused, GridTooLate, GridUndone, MeterAnswered, Ready, Refused, Scheduled,
  Switching, Withdraw, Withdrawn,
}
import contracts/tariff.{Open, Prices}
import envoy
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/set
import gleam/time/duration
import gleam/time/timestamp
import pog
import shire/error.{Rejected}
import shire/port.{type Postgres}
import shire/runtime.{type Store, Accepted}
import shire/workflow.{type Address}
import supplier/grid.{AtOnce, BothWays, Later, Notice, Now, Silent}

pub fn main() -> Nil {
  the_service()
  its_answers()
}

/// Alone, with this process as our web server.
fn the_service() -> Nil {
  let web = process.new_subject()
  let service =
    grid.start(fn(order) {
      case order {
        SwitchOver(..) -> Silent
        Undo(..) -> AtOnce(GridUndone)
      }
    })
  grid.call_back(service, fn(notice) {
    let status = process.new_subject()
    process.send(web, #(notice, status))
    process.receive_forever(status)
  })
  let order = SwitchOver(Household("h1"), 1)
  assert grid.ask(service, "a", order) == Ok(Later)
  assert grid.switched(service) == set.new()
  assert grid.decide(service, order, GridAccepted) == Ok(Nil)
  // Our server is down, and gets the same notice again.
  list.each([503, 503, 200], fn(answer) {
    let assert Ok(#(notice, status)) = process.receive(web, 2000)
    assert notice == Notice("a", order, GridAccepted)
    process.send(status, answer)
  })
  assert process.receive(web, 300) == Error(Nil)
  // The same ID is the same order.
  assert grid.ask(service, "a", order) == Ok(Now(GridAccepted))
  assert grid.decide(service, order, GridRefused) == Error(Nil)
  let undo = Undo(Household("h1"), 1)
  let assert Error(_) = grid.ask(service, "a", undo)
  assert grid.switched(service) == set.from_list([#(Household("h1"), 1)])
  assert grid.ask(service, "b", undo) == Ok(Now(GridUndone))
  assert grid.switched(service) == set.new()
  // An order that it has seen changes nothing any more.
  assert grid.ask(service, "a", order) == Ok(Now(GridAccepted))
  assert grid.switched(service) == set.new()
  io.println(
    "grid: an order that came again was carried out once, and a notice was sent until our server had it",
  )
}

fn its_answers() -> Nil {
  let pool = process.new_name("grid")
  let assert Ok(url) = envoy.get("DATABASE_URL")
  let assert Ok(config) = pog.url_config(pool, url)
  let assert Ok(_) = pog.start(config)
  let assert Ok(app) =
    contracts.new(contracts_postgres.ports(), contracts.waits())
  let assert Ok(store) = runtime.open(app.definition, pool)
  let service =
    grid.start(fn(order) {
      case order.household.id, order {
        "silent", _ -> Silent
        "refused", _ -> AtOnce(GridRefused)
        "both", _ -> BothWays(GridAccepted)
        "too late", Undo(..) -> BothWays(GridTooLate)
        _, SwitchOver(..) -> AtOnce(GridAccepted)
        _, Undo(..) -> AtOnce(GridUndone)
      }
    })
  grid.call_back(service, grid.webhook(store, app))
  let order = fn(id, order) { grid.ask(service, id, order) }
  let assert Ok(serving) = grid.connect(store, app, order)
  // A worker needs all outlets. What these two ask is answered below.
  let assert Ok(serving) =
    list.try_fold([app.debt, app.meter], serving, fn(serving, outlet) {
      runtime.connect(
        serving,
        outlet,
        one_at_a_time_by: fn(question) { question.household.id },
        to: fn(_, _, _) { Ok(Nil) },
      )
    })
  let assert Ok(worker) = runtime.start(serving, duration.milliseconds(20))

  submit(
    store,
    "open",
    app.tariff,
    Open(TariffId("night"), Prices(32_000, 18_000, 1100)),
  )
  let households =
    list.map(
      ["at once", "refused", "both", "silent", "undone", "too late"],
      Household,
    )
  list.each(households, ask_to_switch(store, app, _))
  let now = fn(household) { stage(store, Household(household)) }
  let scheduled = fn(household) {
    until(fn() {
      case now(household) {
        Scheduled(_) -> True
        _ -> False
      }
    })
  }
  list.each(["at once", "both", "undone", "too late"], scheduled)
  until(fn() { now("refused") == Refused(ByGrid) })

  let silent = SwitchOver(Household("silent"), 1)
  until(fn() { grid.decide(service, silent, GridAccepted) == Ok(Nil) })
  scheduled("silent")

  list.each(["undone", "too late"], fn(id) {
    submit(store, "withdraw " <> id, app.switch, Withdraw(Household(id), 1))
  })
  until(fn() { now("undone") == Withdrawn })
  until(fn() {
    case now("too late") {
      Fixed(_) -> True
      _ -> False
    }
  })

  // The notice and the reply of an order come again.
  let answer = grid.receiver(store, app, order)
  let at_once = SwitchOver(Household("at once"), 1)
  let assert Ok(Nil) = answer("again", at_once, timestamp.system_time())
  let assert Ok(Nil) = answer("again", at_once, timestamp.system_time())
  let notice = Notice("again", at_once, GridAccepted)
  assert grid.webhook(store, app)(notice) == 200
  assert grid.webhook(store, app)(notice) == 200
  scheduled("at once")
  // The service says that this ID was another order's.
  let assert Error(Rejected(_)) =
    answer("again", Undo(Household("at once"), 1), timestamp.system_time())

  assert grid.switched(service)
    == list.map(["at once", "both", "silent", "too late"], fn(id) {
      #(Household(id), 1)
    })
    |> set.from_list
  assert runtime.quarantined(store, 5) == Ok([])
  let assert Ok(Nil) = runtime.stop(worker.data)
  io.println(
    "grid: it accepted at once, both ways and after a silence, refused, undid one and was too late for another, and its view and ours agree",
  )
}

/// A switch whose household has no debt and a meter that is ready.
fn ask_to_switch(
  store: Store(Postgres),
  app: Contracts(Postgres),
  h: Household,
) -> Nil {
  let id = OfferId("first")
  let months = [Used(Month(24_312), 1)]
  let terms = Terms(TariffId("night"), present: 900, offered: 800, months:)
  let say = fn(name) { name <> " " <> h.id }
  submit(store, say("save"), app.offer, Save(h, id, terms))
  submit(store, say("accept"), app.offer, Accept(h, id))
  // The worker starts the switch.
  until(fn() {
    case contracts_postgres.stored_switch(store, h) {
      Ok(Some(_)) -> True
      _ -> False
    }
  })
  submit(store, say("debt"), app.switch, DebtAnswered(h, 1, Clear))
  let assert Ok(#(_, Accepted(AskingGrid(Switching(GoOn))))) =
    runtime.submit(store, say("meter"), app.switch, MeterAnswered(h, 1, Ready))
  Nil
}

fn submit(
  store: Store(Postgres),
  id: String,
  address: Address(command, answer, refusal),
  command: command,
) -> Nil {
  let assert Ok(#(_, Accepted(_))) = runtime.submit(store, id, address, command)
  Nil
}

fn stage(store: Store(Postgres), h: Household) -> Stage {
  let assert Ok(Some(switch)) = contracts_postgres.stored_switch(store, h)
  switch.stage
}

fn until(done: fn() -> Bool) -> Nil {
  until_within(done, tries: 200)
}

fn until_within(done: fn() -> Bool, tries tries: Int) -> Nil {
  case done() {
    True -> Nil
    False -> {
      let assert True = tries > 0 as "it did not happen in ten seconds"
      process.sleep(50)
      until_within(done, tries: tries - 1)
    }
  }
}
