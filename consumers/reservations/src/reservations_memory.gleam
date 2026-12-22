//// Memory entry point: `gleam run -m reservations_memory`.
////
//// First inventory alone, under a fixed schedule and under explored ones, and
//// then orders and inventory together, joined by the links that join them on
//// PostgreSQL. Two decisions of orders that are wrong on purpose show that
//// the rules can fail.

import folio/runtime.{type Store}
import folio/schedule.{type Failure, type Run, Advance, Deliver, Settle, Submit}
import folio/simulation.{type Simulation}
import folio/workflow
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import reservations/bridge
import reservations/contract.{Cancel, Confirm, Place, SetStock}
import reservations/inventory.{type Inventory, type Sku}
import reservations/orders.{
  type Change, type OrderCommand, type OrderRefusal, type OrderStatus, type View,
  PlaceOrder,
}
import reservations/readback
import reservations/scenario

type Skus =
  Dict(String, Sku)

fn stocked(inv: Inventory(_), levels: List(#(String, Int))) {
  let empty = runtime.memory(inv.definition, dict.new()) |> runtime.checked
  use store, #(sku, stock) <- list.fold(levels, empty)
  let assert Ok(#(store, runtime.Accepted(_))) =
    runtime.submit(store, "stock-" <> sku, inv.stock, SetStock(sku, stock))
  store
}

fn within_stock(skus: Skus) -> Result(Nil, String) {
  use #(name, inventory.Sku(stock, holds)) <- list.try_each(dict.to_list(skus))
  inventory.admit(stock, inventory.usage(holds).taken, 0)
  |> result.replace(Nil)
  |> result.replace_error(name <> " is oversold")
}

fn anything(_: w) -> Result(Nil, String) {
  Ok(Nil)
}

/// Whether some commit of the run ended like this.
fn ended(run: Run(w), outcome: String) -> Bool {
  use frame <- list.any(run.trace)
  use commit <- list.any(frame.commits)
  string.starts_with(commit.outcome, outcome)
}

/// Each case asked for has to occur, or the runs prove nothing.
fn seen(runs: List(a), what: String, case_: fn(a) -> Bool) -> Nil {
  let n = list.count(runs, case_)
  let assert True = n > 0 as what
  io.println("  " <> what <> ": " <> int.to_string(n) <> " runs")
}

fn seeds(count: Int, work: fn(Int) -> a) -> List(a) {
  int.range(from: 0, to: count, with: [], run: fn(all, seed) {
    [work(seed), ..all]
  })
  |> list.reverse
}

/// Explore the seeds. Every run keeps the rules and repeats exactly.
fn kept(sim: Simulation(w), count: Int, steps: Int) -> List(Run(w)) {
  use seed <- seeds(count)
  case simulation.explore(sim, seed, steps) {
    Error(failure) -> panic as schedule.show(failure)
    Ok(run) -> {
      let assert True = simulation.run(sim, run.schedule) == Ok(run)
      run
    }
  }
}

// --- inventory alone -------------------------------------------------------

fn shop(
  stock: Int,
  calls: fn(Inventory(_)) -> List(simulation.Call),
) -> Simulation(Skus) {
  let assert Ok(inv) = inventory.new(inventory.memory())
  let assert Ok(sim) =
    simulation.new(
      world: dict.new(),
      contexts: [
        simulation.context(stocked(inv, [#("A", stock)]), fn(_, store) {
          runtime.data(store)
        }),
      ],
      links: [simulation.outside(inv.events)],
      calls: calls(inv),
      always: within_stock,
      idle: anything,
      settled: anything,
    )
  sim
}

fn fixed() -> Nil {
  let sim =
    shop(5, fn(inv) {
      let hold = fn(id, command) { simulation.call(id, inv.hold, command) }
      let stock = fn(id, level) {
        simulation.call(id, inv.stock, SetStock("A", level))
      }
      [
        hold("p1", Place("A", "h1", "", 3, 100)),
        hold("p2", Place("A", "h2", "", 3, 100)),
        hold("p3", Place("A", "h2", "", 2, 100)),
        hold("c1", Confirm("A", "h1")),
        stock("s1", 2),
        stock("s2", 4),
        hold("c2", Confirm("A", "h2")),
        hold("c3", Confirm("A", "h2")),
        hold("p4", Place("A", "h4", "", 2, 150)),
        hold("c4", Confirm("A", "h4")),
      ]
    })
  let steps = [
    #(Submit("p1"), ["accepted Placed(2)"]),
    #(Submit("p2"), ["refused Oversubscribed(3, 2)"]),
    #(Submit("p3"), ["accepted Placed(0)"]),
    #(Submit("c1"), ["accepted Now(Confirmed)"]),
    // The caller lost the answer.
    #(Submit("c1"), ["accepted Now(Confirmed)"]),
    #(Submit("s1"), ["refused BelowConfirmed(3)"]),
    #(Submit("s2"), ["refused BelowCommitted(5)"]),
    // The confirmation disarmed the deadline.
    #(Advance("inventory", 100), []),
    #(Deliver("p1.0"), []),
    // At the expiry time, before the deadline's turn has run.
    #(Submit("c2"), ["refused Lapsed"]),
    #(Deliver("p3.0"), ["accepted Now(Expired)"]),
    #(Submit("c3"), ["refused NotHeld(Expired)"]),
    #(Submit("p4"), ["accepted Placed(0)"]),
    // One tick before expiry the confirmation wins.
    #(Advance("inventory", 149), []),
    #(Submit("c4"), ["accepted Now(Confirmed)"]),
    #(Advance("inventory", 150), []),
    #(Settle, []),
  ]
  let assert Ok(run) = simulation.run(sim, list.map(steps, fn(s) { s.0 }))
  let told =
    list.map(run.trace, fn(frame) {
      #(frame.action, list.map(frame.commits, fn(c) { c.outcome }))
    })
  let assert True = told == steps as string.inspect(told)
  let assert #(5, 5, 0) =
    readback.within_stock(dict.get(run.world, "A") |> option.from_result)
  io.println(
    "memory: fixed inventory schedule: oversubscription refused, a repeated confirmation, and confirmation against expiry both ways",
  )
}

fn explored() -> Nil {
  let sim =
    shop(6, fn(inv) {
      let hold = fn(id, command) { simulation.call(id, inv.hold, command) }
      let place = fn(h, quantity, expires_at) {
        hold("p-" <> h, Place("A", h, "", quantity, expires_at))
      }
      let confirm = fn(h) { hold("c-" <> h, Confirm("A", h)) }
      let cancel = fn(h) { hold("x-" <> h, Cancel("A", h)) }
      [
        place("h1", 2, 4),
        place("h2", 3, 6),
        place("h3", 1, 3),
        place("h4", 4, 9),
        place("h5", 2, 2),
        place("h6", 1, 12),
        confirm("h1"),
        confirm("h2"),
        confirm("h4"),
        confirm("h6"),
        cancel("h2"),
        cancel("h3"),
        simulation.call("s-low", inv.stock, SetStock("A", 3)),
        simulation.call("s-high", inv.stock, SetStock("A", 9)),
        simulation.call("s-mid", inv.stock, contract.Restock("A", 1)),
      ]
    })
  let runs = kept(sim, 300, 80)
  io.println("memory: 300 explored inventory schedules kept the stock rule")
  seen(runs, "a hold refused for want of stock", ended(
    _,
    "refused Oversubscribed",
  ))
  seen(runs, "a hold expired", ended(_, "accepted Now(Expired)"))
}

// --- orders and inventory --------------------------------------------------

/// What the rules see of both contexts.
type World {
  World(skus: Skus, book: Dict(String, View))
}

type Decide =
  fn(View, OrderCommand, Int) ->
    workflow.Decision(OrderStatus, Change, OrderRefusal)

type Rule =
  fn(World) -> Result(Nil, String)

fn both(decide: Decide, always: Rule, idle: Rule) -> Simulation(World) {
  let assert Ok(inv) = inventory.new(inventory.memory())
  let assert Ok(ord) = orders.deciding(orders.memory(), decide)
  let stock = stocked(inv, [#("A", 4), #("B", 2), #("C", 1)])
  let book = runtime.memory(ord.definition, dict.new()) |> runtime.checked
  let order = fn(id, lines, expires_at) {
    simulation.call(id, ord.order, PlaceOrder(id, "ana", lines, expires_at))
  }
  let assert Ok(sim) =
    simulation.new(
      world: World(dict.new(), dict.new()),
      contexts: [
        simulation.context(stock, fn(w, s) { World(..w, skus: runtime.data(s)) }),
        simulation.context(book, fn(w, s) { World(..w, book: runtime.data(s)) }),
      ],
      links: [bridge.commands(ord, inv), bridge.events(inv, ord)],
      calls: [
        order("o1", [#("A", 2), #("B", 1)], 100),
        order("o2", [#("A", 1), #("C", 5)], 100),
        order("o3", [#("A", 1), #("B", 1)], 50),
      ],
      always:,
      idle:,
      settled: anything,
    )
  sim
}

type Held {
  Held(
    name: String,
    order: OrderStatus,
    line: orders.LineStatus,
    /// The hold as inventory has it.
    hold: Option(contract.HoldStatus),
  )
}

fn lines(world: World) -> List(Held) {
  use #(id, view) <- list.flat_map(dict.to_list(world.book))
  use #(sku, line) <- list.map(view.lines)
  let hold =
    dict.get(world.skus, sku)
    |> option.from_result
    |> readback.hold(id)
    |> option.map(fn(hold) { hold.status })
  Held(id <> "/" <> sku, readback.order(view).status, line.status, hold)
}

/// After every commit of either context: no SKU is oversold, and a line that
/// orders calls confirmed is confirmed.
fn agreed(world: World) -> Result(Nil, String) {
  use _ <- result.try(within_stock(world.skus))
  use line <- list.try_each(lines(world))
  case line {
    Held(line: orders.Confirmed, hold: Some(contract.Confirmed), ..) -> Ok(Nil)
    Held(name:, line: orders.Confirmed, ..) ->
      Error(name <> " is confirmed and its hold is not")
    Held(name:, order: orders.Complete, ..) ->
      Error(name <> " is not confirmed in a complete order")
    _ -> Ok(Nil)
  }
}

/// Once nothing is due: a failed order has given up every line, and says so.
/// It reads only what orders holds. Waiting for the holds to expire would
/// repair the stock later, so a rule at the end would not see it.
fn released(world: World) -> Result(Nil, String) {
  use line <- list.try_each(lines(world))
  use <- bool.guard(line.order != orders.Failed, Ok(Nil))
  case line.line {
    orders.Refused | orders.Lapsed | orders.Released -> Ok(Nil)
    left ->
      Error(
        line.name
        <> " is still "
        <> string.inspect(left)
        <> " in a failed order",
      )
  }
}

/// Once nothing is due: every order is decided, and has all its holds or none.
fn all_or_none(world: World) -> Result(Nil, String) {
  use line <- list.try_each(lines(world))
  case line.order, line.hold {
    orders.Complete, Some(contract.Confirmed) -> Ok(Nil)
    orders.Failed, None
    | orders.Failed, Some(contract.Released)
    | orders.Failed, Some(contract.Expired)
    -> Ok(Nil)
    order, hold ->
      Error(line.name <> " rests at " <> string.inspect(#(order, hold)))
  }
}

fn rested(world: World) -> Result(Nil, String) {
  use _ <- result.try(released(world))
  all_or_none(world)
}

/// A hold lapses between the two confirmations of an order.
fn lapsed_between(sim: Simulation(World)) -> Nil {
  let steps = [
    Submit("o1"),
    Deliver("o1.0"),
    Deliver("o1.1"),
    Deliver("o1.1:reply.0"),
    Advance("inventory", 100),
    // B expires, orders hears of it, and only then comes B's confirmation.
    Deliver("o1.1.0"),
    Deliver("o1.1.0.0"),
    Deliver("o1.1:reply.1"),
  ]
  let assert Ok(run) = simulation.run(sim, steps)
  let assert Ok(late) = list.last(run.trace)
  let assert ["refused NotHeld(Expired)", "refused Stale(\"B\")", _] =
    list.map(late.commits, fn(c) { c.outcome })
    as string.inspect(run.trace)
  let assert Ok(run) = simulation.run(sim, list.append(steps, [Settle]))
  let assert [
    Held("o1/A", orders.Failed, orders.Released, Some(contract.Released)),
    Held("o1/B", orders.Failed, orders.Lapsed, Some(contract.Expired)),
  ] = lines(run.world)
  io.println(
    "memory: a confirmation after the expiry was refused, its reply was stale, and the confirmed line was released",
  )
}

/// A wrong decision: when an order fails, the lines confirmed already are
/// forgotten, and only the held ones are released.
fn forgetful(view: View, command: OrderCommand, now: Int) {
  case orders.decide(view, command, now) {
    workflow.Accept(orders.Failed as status, change) -> {
      let kept = fn(sku) {
        case list.key_find(view.lines, sku) {
          Ok(line) -> line.status != orders.Confirmed
          Error(Nil) -> True
        }
      }
      let lines = list.filter(change.lines, fn(l) { kept(l.0) })
      let send = list.filter(change.send, fn(c) { kept(c.sku) })
      workflow.Accept(status, orders.Change(..change, lines:, send:))
    }
    decision -> decision
  }
}

/// A wrong decision that the expiry of the hold repairs later: a grant for an
/// order that has failed already is called stale.
fn deaf(view: View, command: OrderCommand, now: Int) {
  case view.order, command {
    Some(orders.Order(status: orders.Failed, ..)),
      orders.Reply(sku:, reply: orders.Granted, ..)
    -> workflow.Refuse(orders.Stale(sku))
    _, _ -> orders.decide(view, command, now)
  }
}

fn failures(sim: Simulation(World)) -> List(Failure) {
  use run <- list.filter_map(seeds(100, simulation.explore(sim, _, 40)))
  case run {
    Error(failure) -> Ok(failure)
    Ok(_) -> Error(Nil)
  }
}

/// The rule over orders alone finds the wrong decision, and the right rules
/// pass the schedule that it failed.
fn found(what: String, wrong: Decide) -> Failure {
  let sim = both(wrong, anything, released)
  let found = failures(sim)
  let assert [first, ..] = found as what
  let assert True = simulation.run(sim, first.schedule) == Error(first)
  let assert Ok(_) =
    simulation.run(both(orders.decide, agreed, rested), first.schedule)
  io.println(
    "memory: an order that "
    <> what
    <> " was found by "
    <> int.to_string(list.length(found))
    <> " of 100 seeds",
  )
  first
}

fn together() -> Nil {
  let sim = both(orders.decide, agreed, rested)
  let runs = kept(sim, 500, 40)
  io.println(
    "memory: 500 explored schedules of orders and inventory kept the stock rule, and gave each order all its holds or none",
  )
  let any_line = fn(wanted) {
    fn(run: Run(World)) { list.any(lines(run.world), wanted) }
  }
  seen(
    runs,
    "an order completed",
    any_line(fn(l) { l.order == orders.Complete }),
  )
  seen(runs, "a line released", any_line(fn(l) { l.line == orders.Released }))
  seen(
    runs,
    "a hold expired",
    any_line(fn(l) { l.hold == Some(contract.Expired) }),
  )
  seen(runs, "a late reply answered stale", ended(_, "refused Stale"))
  seen(runs, "a step repeated after a lost acknowledgement", fn(run) {
    list.any(run.trace, fn(f) { list.any(f.commits, fn(c) { c.again }) })
  })
  lapsed_between(sim)
  found("forgets its confirmed lines when it fails", forgetful)
  let late = found("leaves a late grant to expire", deaf)
  // Only time repairs it, so no rule at the end can tell it from an order
  // whose hold did expire.
  let assert [] = failures(both(deaf, agreed, anything))
  io.println(schedule.show(late))
}

pub fn main() -> Nil {
  let assert Ok(inv) = inventory.new(inventory.memory())
  let assert Ok(ord) = orders.new(orders.memory())
  scenario.holds(stocked(inv, []), inv, fn(store: Store(_), id) {
    dict.get(runtime.data(store), id) |> option.from_result
  })
  scenario.placing(
    runtime.memory(ord.definition, dict.new()) |> runtime.checked,
    ord,
    fn(store: Store(_), id) {
      let assert Ok(view) = dict.get(runtime.data(store), id)
      view
    },
  )
  io.println(
    "memory: one scenario of stock, hold and order commands gave the answers and the state it gives on PostgreSQL",
  )
  fixed()
  explored()
  together()
}
