//// Memory entry point: `gleam run -m reservations_memory`.
////
//// First inventory alone, under a fixed schedule and under explored ones, and
//// then orders and inventory together, joined by the link that joins them on
//// PostgreSQL. Two decisions of orders that are wrong on purpose show that
//// the rules can fail.

import folio/runtime
import folio/schedule.{
  type Failure, type Run, Advance, Cut, Deliver, Settle, Submit,
}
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
import gleam/time/timestamp.{type Timestamp}
import reservations/bridge
import reservations/contract.{Cancel, Confirm, Place, SetStock}
import reservations/inventory.{type Inventory, type Sku}
import reservations/moment
import reservations/orders.{
  type OrderCommand, type OrderRefusal, type OrderStatus, type View, type Write,
  PlaceOrder,
}
import reservations/readback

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
      links: [],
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
        hold("p1", Place("A", "h1", 3, 100)),
        hold("p2", Place("A", "h2", 3, 100)),
        hold("p3", Place("A", "h2", 2, 100)),
        hold("c1", Confirm("A", "h1")),
        stock("s1", 2),
        stock("s2", 4),
        hold("c2", Confirm("A", "h2")),
        hold("c3", Confirm("A", "h2")),
        hold("p4", Place("A", "h4", 2, 150)),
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
    #(Advance("inventory", moment.timestamp(100)), []),
    #(Deliver("p1.0"), []),
    // At the expiry time, before the deadline's turn has run.
    #(Submit("c2"), ["refused Lapsed"]),
    #(Deliver("p3.0"), ["accepted Now(Expired)"]),
    #(Submit("c3"), ["refused NotHeld(Expired)"]),
    #(Submit("p4"), ["accepted Placed(0)"]),
    // One tick before expiry the confirmation wins.
    #(Advance("inventory", moment.timestamp(149)), []),
    #(Submit("c4"), ["accepted Now(Confirmed)"]),
    #(Advance("inventory", moment.timestamp(150)), []),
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
        hold("p-" <> h, Place("A", h, quantity, expires_at))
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
  World(
    skus: Skus,
    book: Dict(String, View),
    /// What became of the answers that orders owed, by order.
    owed: Dict(String, Settlement),
  )
}

type Settlement =
  Option(runtime.Settlement(OrderStatus, OrderRefusal))

type Decide =
  fn(View, OrderCommand, Timestamp) ->
    workflow.Decision(OrderStatus, Write, OrderRefusal)

type Rule =
  fn(World) -> Result(Nil, String)

fn both(decide: Decide, always: Rule, idle: Rule) -> Simulation(World) {
  joined(decide, always, idle, [
    #("o1", [#("A", 2), #("B", 1)], 100),
    #("o2", [#("A", 1), #("C", 5)], 100),
    #("o3", [#("A", 1), #("B", 1)], 50),
  ])
}

fn joined(
  decide: Decide,
  always: Rule,
  idle: Rule,
  placed: List(#(String, List(#(String, Int)), Int)),
) -> Simulation(World) {
  let assert Ok(inv) = inventory.new(inventory.memory())
  let assert Ok(ord) = orders.deciding(orders.memory(), decide)
  let stock = stocked(inv, [#("A", 4), #("B", 2), #("C", 1)])
  let book = runtime.memory(ord.definition, dict.new()) |> runtime.checked
  let update = fn(w, s) {
    let owed = {
      use owed, #(id, _, _) <- list.fold(placed, dict.new())
      let assert Ok(found) = runtime.settlement(s, id, ord.order)
      dict.insert(owed, id, found)
    }
    World(..w, book: runtime.data(s), owed:)
  }
  let assert Ok(sim) =
    simulation.new(
      world: World(dict.new(), dict.new(), dict.new()),
      contexts: [
        simulation.context(stock, fn(w, s) { World(..w, skus: runtime.data(s)) }),
        simulation.context(book, update),
      ],
      links: [bridge.commands(ord, inv)],
      calls: {
        use #(id, lines, expires_at) <- list.map(placed)
        simulation.call(id, ord.order, PlaceOrder(id, "ana", lines, expires_at))
      },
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

/// Whoever placed an order hears what became of it, in the same commit.
fn answered(world: World) -> Result(Nil, String) {
  use #(id, view) <- list.try_each(dict.to_list(world.book))
  let told = dict.get(world.owed, id) |> result.unwrap(None)
  case readback.order(view).status, told {
    orders.Complete, Some(runtime.Settled(Ok(orders.Complete)))
    | orders.Failed, Some(runtime.Settled(Error(orders.Unavailable(_))))
    | orders.Pending, Some(runtime.Open)
    | orders.Confirming, Some(runtime.Open)
    -> Ok(Nil)
    status, _ -> Error(id <> string.inspect(#(status, told)))
  }
}

/// After every commit of either context: no SKU is oversold, a line that
/// orders calls confirmed is confirmed, and the owed answers are right.
fn agreed(world: World) -> Result(Nil, String) {
  use _ <- result.try(within_stock(world.skus))
  use _ <- result.try(answered(world))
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
    Advance("inventory", moment.timestamp(100)),
    // B expires, and only then comes its confirmation.
    Deliver("o1.1.0"),
    Deliver("o1.1:reply.1"),
  ]
  let assert Ok(run) = simulation.run(sim, steps)
  let assert Ok(late) = list.last(run.trace)
  let assert ["refused NotHeld(Expired)", "accepted Failed", _] =
    list.map(late.commits, fn(c) { c.outcome })
    as string.inspect(run.trace)
  let assert Ok(run) = simulation.run(sim, list.append(steps, [Settle]))
  let assert [
    Held("o1/A", orders.Failed, orders.Released, Some(contract.Released)),
    Held("o1/B", orders.Failed, orders.Lapsed, Some(contract.Expired)),
  ] = lines(run.world)
  io.println(
    "memory: a confirmation after the expiry was refused, that told orders of it, and the confirmed line was released",
  )
}

/// A wrong decision: when an order fails, the lines confirmed already are
/// forgotten, and only the held ones are released.
fn forgetful(view: View, command: OrderCommand, now: Timestamp) {
  case orders.decide(view, command, now) {
    workflow.Settle(Error(_) as owed, status, orders.Put(change)) -> {
      let kept = fn(sku) {
        case list.key_find(view.lines, sku) {
          Ok(line) -> line.status != orders.Confirmed
          Error(Nil) -> True
        }
      }
      let lines = list.filter(change.lines, fn(l) { kept(l.0) })
      let send = list.filter(change.send, fn(c) { kept(c.sku) })
      let change = orders.Change(..change, lines:, send:)
      workflow.Settle(owed, status, orders.Put(change))
    }
    decision -> decision
  }
}

/// A wrong decision that the expiry of the hold repairs later: a grant for an
/// order that has failed already is called stale.
fn deaf(view: View, command: OrderCommand, now: Timestamp) {
  case view.order, command {
    Some(orders.Order(status: orders.Failed, ..)),
      orders.Reply(sku:, reply: orders.Granted, ..)
    -> workflow.Refuse(orders.Stale(sku))
    _, _ -> orders.decide(view, command, now)
  }
}

/// Three units of two, beside a line that fits. The work stops after each
/// commit of each delivery, alone and together, and is done again.
fn three_of_two() -> Nil {
  let sim =
    joined(orders.decide, agreed, rested, [
      #("o1", [#("A", 1), #("B", 3)], 100),
    ])
  let cuts = fn(item) { [[], [Cut(item, 1)], [Cut(item, 2)]] }
  let schedules = {
    use a <- list.flat_map(cuts("o1.0"))
    use b <- list.flat_map(cuts("o1.1"))
    // Until B is refused there is nothing to release.
    use c <- list.flat_map(cuts("o1.1:reply.0"))
    let start = list.flatten([[Submit("o1")], a, [Deliver("o1.0")], b])
    use again <- list.map([[], [Submit("o1")]])
    list.flatten([start, [Deliver("o1.1")], c, again, [Settle]])
  }
  list.each(schedules, fn(steps) {
    let assert Ok(run) = simulation.run(sim, steps) as string.inspect(steps)
    let commits = list.flat_map(run.trace, fn(f) { f.commits })
    let first = fn(outcome) {
      list.count(commits, fn(c) { !c.again && c.outcome == outcome })
    }
    let replies =
      list.filter(commits, fn(c) { !c.again && c.turn == "o1.1:reply" })
    let assert #(1, 1, 1) = #(
      first("refused Oversubscribed(3, 2)"),
      list.length(replies),
      first("accepted Now(Released)"),
    )
    let assert Ok(Some(runtime.Settled(Error(orders.Unavailable("B"))))) =
      dict.get(run.world.owed, "o1")
    let assert #(4, 0, 0) = shelf(run.world, "A")
    let assert #(2, 0, 0) = shelf(run.world, "B")
  })
  io.println(
    "memory: three units of two were refused once and the order's caller told once, in "
    <> int.to_string(list.length(schedules))
    <> " schedules that stop after every commit",
  )
}

fn shelf(world: World, sku: String) -> #(Int, Int, Int) {
  dict.get(world.skus, sku) |> option.from_result |> readback.within_stock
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
  seen(runs, "a cancellation overtook its confirmation", ended(
    _,
    "refused NotHeld(Released)",
  ))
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
  fixed()
  explored()
  three_of_two()
  together()
}
