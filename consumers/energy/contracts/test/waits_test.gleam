//// How long each wait lasts: nothing happens a moment before its end.

import contracts.{type Contracts}
import contracts/ids.{Household}
import contracts/memory.{type Books}
import contracts/month
import contracts/offer.{Accept, Expired, Save, Saved}
import contracts/switch.{
  type Command, type Stage, Active, AskingGrid, Clear, DebtAnswered, GoOn,
  GridAccepted, GridAnswered, MeterAnswered, NotReviewed, Ready, Refused, Review,
  Scheduled, Small, SmallDebt, Switch, Switching, TakeBack, Unclear, Withdraw,
}
import contracts/tariff.{Open, Prices}
import gleam/dict
import gleam/list
import gleam/option.{Some}
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import scenario
import shire/port.{type Memory}
import shire/runtime.{type Store, Accepted}
import shire/workflow.{type Address}

const h = Household("h1")

type World {
  World(app: Contracts(Memory(Books)), store: Store(Memory(Books)))
}

/// An offer was saved on 15 January 2026.
fn saved() -> World {
  let assert Ok(app) = contracts.new(memory.ports(), contracts.waits())
  let store = runtime.memory(app.definition, memory.empty()) |> runtime.checked
  let assert Ok(store) = runtime.at(store, fifteenth())
  World(app, store)
  |> submit("open", app.tariff, Open(scenario.night, Prices(3, 2, 1)))
  |> submit("save", app.offer, Save(h, scenario.first, scenario.terms()))
}

/// It was accepted on the same day, and these commands followed.
fn accepted(commands: List(Command)) -> World {
  let world = saved()
  let world =
    submit(world, "accept", world.app.offer, Accept(h, scenario.first))
    |> on(fifteenth())
  use world, command <- list.fold(commands, world)
  told(world, command)
}

fn told(world: World, command: Command) -> World {
  submit(world, string.inspect(command), world.app.switch, command)
}

fn submit(
  world: World,
  id: String,
  address: Address(c, a, r),
  command: c,
) -> World {
  let assert Ok(#(store, Accepted(_))) =
    runtime.submit(world.store, id, address, command)
  World(..world, store:)
}

/// The same at a later time, with what is due by then delivered.
fn on(world: World, time: Timestamp) -> World {
  let assert Ok(store) = runtime.at(world.store, time)
  let assert Ok(due) = runtime.ready(store, 100)
  let own =
    list.filter(due, fn(ticket) {
      list.contains(["offer", "switch"], runtime.workflow(ticket))
    })
  let store = {
    use store, ticket <- list.fold(own, store)
    let assert Ok(#(store, _)) = runtime.deliver(store, ticket)
    store
  }
  World(..world, store:)
}

fn standing(world: World) -> offer.Standing {
  let file = memory.file(runtime.data(world.store), h)
  let assert Ok(offer) = dict.get(file.offers, scenario.first)
  offer.standing
}

fn stage(world: World) -> Stage {
  let assert Some(Switch(stage:, ..)) =
    memory.file(runtime.data(world.store), h).switch
  stage
}

fn fifteenth() -> Timestamp {
  timestamp.add(month.start(scenario.january), days(14))
}

fn days(count: Int) -> Duration {
  duration.hours(24 * count)
}

/// A moment before this many days have passed, and when they have.
fn around(count: Int) -> #(Timestamp, Timestamp) {
  let end = timestamp.add(fifteenth(), days(count))
  #(timestamp.add(end, duration.milliseconds(-1)), end)
}

pub fn an_offer_lasts_fourteen_days_test() {
  let #(before, end) = around(14)
  let world = saved() |> on(before)
  assert standing(world) == Saved
  assert standing(on(world, end)) == Expired
}

pub fn a_review_lasts_five_days_test() {
  let review =
    accepted([DebtAnswered(h, 1, Small(500)), MeterAnswered(h, 1, Ready)])
  let #(before, end) = around(5)
  assert stage(on(review, before)) == Review(SmallDebt(500))
  assert stage(on(review, end)) == Refused(NotReviewed)
}

fn asking() -> World {
  accepted([DebtAnswered(h, 1, Clear), MeterAnswered(h, 1, Ready)])
}

pub fn the_grid_has_ten_days_test() {
  let #(before, end) = around(10)
  assert stage(on(asking(), before)) == AskingGrid(Switching(GoOn))
  assert stage(on(asking(), end)) == Unclear(Switching(GoOn))
}

pub fn a_withdrawal_gives_the_grid_no_more_days_test() {
  let withdrawn = asking() |> on(around(9).0) |> told(Withdraw(h, 1))
  let #(before, end) = around(10)
  assert stage(on(withdrawn, before)) == AskingGrid(Switching(TakeBack))
  assert stage(on(withdrawn, end)) == Unclear(Switching(TakeBack))
}

pub fn a_switch_is_active_on_the_first_of_the_month_test() {
  let scheduled = asking() |> told(GridAnswered(h, 1, GridAccepted))
  let first = month.start(scenario.february)
  let before = timestamp.add(first, duration.milliseconds(-1))
  assert stage(on(scheduled, before)) == Scheduled(scenario.february)
  assert stage(on(scheduled, first)) == Active(scenario.february)
}

/// The deadline moves to the undoing.
pub fn the_grid_has_ten_days_to_undo_test() {
  let undoing =
    asking()
    |> told(GridAnswered(h, 1, GridAccepted))
    |> told(Withdraw(h, 1))
  assert stage(on(undoing, around(10).1))
    == Unclear(switch.Undoing(scenario.february))
}

pub fn an_end_leaves_no_deadline_test() {
  let withdrawn =
    asking()
    |> told(GridAnswered(h, 1, GridAccepted))
    |> told(Withdraw(h, 1))
    |> told(GridAnswered(h, 1, switch.GridUndone))
  let assert Ok(store) = runtime.at(withdrawn.store, around(60).1)
  let assert Ok(left) = runtime.ready(store, 100)
  assert list.sort(list.map(left, runtime.workflow), string.compare)
    == ["debt", "grid", "grid", "meter"]
}
