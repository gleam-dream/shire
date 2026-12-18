//// For random commands from a seeded generator: performing pending work in
//// a random order, with random duplicate performs, ends in the same
//// states as performing it in order, over a system whose work is every
//// kind there is: facts, tells, asks and their answers, outside calls and
//// timers. Order within a source partition is kept per reader; partitions
//// interleave freely, so only the ledger, which hears every partition, may
//// see them in another order. Each order asks for a hold on an account of
//// its own, so no holds partition hears two orders.

import gleam/int
import gleam/list
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import shire
import shire/contract
import shire/memory
import shire/system.{type StateMachine, type System}
import shire/work.{type Work}
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/counter
import shire_conformance/support/gate
import shire_conformance/support/holds
import shire_conformance/support/ledger
import shire_conformance/support/listing
import shire_conformance/support/notices
import shire_conformance/support/orders
import shire_conformance/support/origin.{type Origin}
import shire_conformance/support/picky
import shire_conformance/support/random.{type Random, Random, next, pick}
import shire_conformance/support/reads
import shire_conformance/support/tabs

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(any_order_with_duplicates_ends_as_the_in_order_run),
  ]
}

/// Seeds per backend: any backend but memory runs fewer, as each costs
/// real round trips.
fn seeds(rig: Rig) -> Int {
  case rig.name(rig) == memory.kind {
    True -> 30
    False -> 8
  }
}

const commands = 30

const tabs_used = ["t1", "t2", "t3"]

/// Each round drains what is pending, then the clock moves on.
const rounds = 15

type World {
  World(
    system: System(Origin),
    clock: memory.Clock,
    tabs: StateMachine(
      tabs.Tab,
      tabs.Command,
      tabs.Timer,
      Nil,
      tabs.Refusal,
      Origin,
    ),
    counter: StateMachine(
      counter.State,
      counter.Command,
      counter.Timer,
      Nil,
      counter.Refusal,
      Origin,
    ),
    gate: StateMachine(
      gate.State,
      gate.Command,
      shire.NoTimer,
      Nil,
      gate.Refusal,
      Origin,
    ),
    picky: StateMachine(
      List(Int),
      picky.Command,
      shire.NoTimer,
      Nil,
      picky.Refusal,
      Origin,
    ),
    ledger: StateMachine(
      List(String),
      String,
      shire.NoTimer,
      Nil,
      ledger.Refusal,
      Origin,
    ),
    orders: StateMachine(
      orders.State,
      orders.Command,
      orders.Timer,
      Nil,
      orders.Refusal,
      Origin,
    ),
    holds: StateMachine(
      holds.State,
      holds.Command,
      holds.Timer,
      holds.Answer,
      holds.Refusal,
      Origin,
    ),
    notices: StateMachine(
      notices.State,
      notices.Command,
      shire.NoTimer,
      Nil,
      notices.Refusal,
      Origin,
    ),
  )
}

const orders_used = ["o1", "o2", "o3"]

const notices_used = ["n1", "n2", "n3"]

/// A mailer whose result depends on its input alone.
fn mailer(_id: contract.Id, text: String) -> system.Performed(String, String) {
  case text {
    "crash" -> panic as "the mailer crashed"
    "unsure" -> system.Finished(Error(contract.Uncertain("no reply")))
    _ -> system.Finished(Ok("receipt:" <> text))
  }
}

fn world(rig: Rig) -> World {
  let clock = memory.clock(at: timestamp.from_unix_seconds(1_000_000))
  let #(plan, tabs) =
    system.plan(origins: origin.codec())
    |> system.add(tabs.definition(
      "tabs",
      rig.storage(rig, fn(_) { tabs.initial() }),
    ))
  let #(plan, counter) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        rig.storage(rig, fn(_) { counter.initial() }),
      ),
    )
  let #(plan, gate) =
    system.add(
      plan,
      gate.definition(
        "gate",
        "tabs",
        "counter",
        rig.storage(rig, fn(_) { gate.initial() }),
      ),
    )
  let #(plan, picky) =
    system.add(
      plan,
      picky.definition(
        "picky",
        tabs.added("tabs"),
        rig.storage(rig, fn(_) { picky.initial() }),
      ),
    )
  let #(plan, ledger) =
    system.add(plan, ledger.definition(rig.storage(rig, fn(_) { [] })))
  let #(plan, orders) =
    system.add(
      plan,
      orders.definition(rig.storage(rig, fn(_) { orders.initial() })),
    )
  let #(plan, holds) =
    system.add(
      plan,
      holds.definition(rig.storage(rig, fn(_) { holds.initial() })),
    )
  let #(plan, notices) =
    system.add(
      plan,
      notices.definition(rig.storage(rig, fn(_) { notices.initial() })),
    )
  let plan = system.performs(plan, notices.mailer(), with: mailer)
  let options =
    system.Options(
      ..system.defaults(),
      max_attempts: 3,
      pause: duration.seconds(1),
      longest_pause: duration.seconds(30),
      claim: duration.seconds(30),
    )
  let assert Ok(started) =
    system.start_with(plan, on: rig.backend(rig, clock), options:)
  let assert Ok(tabs) = system.get(started, tabs)
  let assert Ok(counter) = system.get(started, counter)
  let assert Ok(gate) = system.get(started, gate)
  let assert Ok(picky) = system.get(started, picky)
  let assert Ok(ledger) = system.get(started, ledger)
  let assert Ok(orders) = system.get(started, orders)
  let assert Ok(holds) = system.get(started, holds)
  let assert Ok(notices) = system.get(started, notices)
  World(
    started,
    clock,
    tabs,
    counter,
    gate,
    picky,
    ledger,
    orders,
    holds,
    notices,
  )
}

fn command(random: Random) -> #(tabs.Command, Random) {
  let #(tab, random) = pick(random, tabs_used)
  let #(kind, random) = next(random, 8)
  case kind {
    0 -> #(tabs.Open(tab), random)
    1 -> #(tabs.Close(tab), random)
    _ -> {
      // From -2 to 70: some refused by the tab, some over 50 crash the
      // picky listener, and 13 crashes the counter.
      let #(amount, random) = next(random, 73)
      #(tabs.Add(tab, amount - 2), random)
    }
  }
}

fn send_all(world: World, seed: Int) -> Nil {
  // Each order's account has a limit of 50.
  list.each(orders_used, fn(order) {
    let _ =
      system.send(
        world.holds,
        contract.id("limit-" <> order),
        origin.a_test(),
        holds.SetLimit(order, 50),
      )
    Nil
  })
  list.fold(random.numbers(1, commands), Random(seed), fn(random, i) {
    let id = contract.id("s" <> int.to_string(seed) <> "c" <> int.to_string(i))
    let #(kind, random) = next(random, 10)
    case kind {
      // An order asks for a hold of 0 to 99: some refused by the holds.
      6 | 7 -> {
        let #(order, random) = pick(random, orders_used)
        let #(amount, random) = next(random, 100)
        let _ =
          system.send(
            world.orders,
            id,
            origin.a_test(),
            orders.Start(order, order, amount),
          )
        random
      }
      // A notice calls the mailer, which may be unsure or crash.
      8 | 9 -> {
        let #(notice, random) = pick(random, notices_used)
        let #(text, random) = pick(random, ["hello", "unsure", "crash"])
        let _ =
          system.send(
            world.notices,
            id,
            origin.a_test(),
            notices.Send(notice, text),
          )
        random
      }
      _ -> {
        let #(command, random) = command(random)
        let _ = system.send(world.tabs, id, origin.a_test(), command)
        random
      }
    }
  })
  // Every tab opened, so the gate and the counters have something to do.
  list.each(tabs_used, fn(tab) {
    let _ =
      system.send(
        world.tabs,
        contract.id("open-" <> tab),
        origin.a_test(),
        tabs.Open(tab),
      )
    let _ =
      system.send(
        world.tabs,
        contract.id("add-" <> tab),
        origin.a_test(),
        tabs.Add(tab, 9),
      )
    Nil
  })
}

/// Drain in the order `pending` gives, one round at a time.
fn in_order(world: World) -> Nil {
  list.each(random.numbers(1, rounds), fn(_) {
    let _ = listing.settle(world.system)
    memory.advance(world.clock, by: duration.minutes(10))
  })
}

/// Drain picking at random, and performing at random again work that
/// was performed before.
fn at_random(world: World, seed: Int) -> Nil {
  list.fold(random.numbers(1, rounds), #(Random(seed * 7919), []), fn(acc, _) {
    let acc = drain(world, acc.0, acc.1)
    memory.advance(world.clock, by: duration.minutes(10))
    acc
  })
  Nil
}

fn drain(
  world: World,
  random: Random,
  done: List(Work),
) -> #(Random, List(Work)) {
  case listing.pending(world.system) {
    [] -> #(random, done)
    pending -> {
      let #(work, random) = pick(random, pending)
      let _ = listing.perform(world.system, work)
      let #(again, random) = next(random, 4)
      let random = case again, done {
        0, [_, ..] -> {
          let #(old, random) = pick(random, done)
          let _ = listing.perform(world.system, old)
          random
        }
        _, _ -> random
      }
      drain(world, random, [work, ..done])
    }
  }
}

/// What every state machine holds at the end, the ledger's entries sorted, and
/// what is parked.
fn states(world: World) {
  let per_tab =
    list.map(tabs_used, fn(tab) {
      let partition = contract.partition(tab)
      #(
        reads.state(world.tabs, partition),
        reads.state(world.counter, partition),
        reads.state(world.gate, partition),
        reads.state(world.picky, partition),
      )
    })
  let assert Ok(entered) = reads.state(world.ledger, contract.partition("book"))
  let per_order =
    list.map(orders_used, fn(order) {
      let partition = contract.partition(order)
      #(
        reads.state(world.orders, partition),
        reads.state(world.holds, partition),
      )
    })
  let per_notice =
    list.map(notices_used, fn(notice) {
      reads.state(world.notices, contract.partition(notice))
    })
  let parked =
    list.map(listing.parked(world.system), fn(parked) {
      string.inspect(parked.work)
    })
    |> list.sort(string.compare)
  #(per_tab, list.sort(entered, string.compare), per_order, per_notice, parked)
}

fn any_order_with_duplicates_ends_as_the_in_order_run(rig: Rig) {
  let ends =
    list.map(random.numbers(1, seeds(rig)), fn(seed) {
      let ordered = world(rig)
      send_all(ordered, seed)
      in_order(ordered)
      let shuffled = world(rig)
      send_all(shuffled, seed)
      at_random(shuffled, seed)
      assert states(shuffled) == states(ordered)
      // And nothing is left pending at the end.
      assert listing.pending(shuffled.system) == []
      states(ordered)
    })
  // The runs went through every kind of work: answered and refused asks,
  // certain and uncertain results, and calls whose performer crashed,
  // which are uncertain too and park nothing.
  let orders = list.flat_map(ends, fn(end) { end.2 })
  let notices = list.flat_map(ends, fn(end) { end.3 })
  let parked = list.flat_map(ends, fn(end) { end.4 })
  assert list.any(orders, fn(one) {
    case one.0 {
      Ok(orders.Held(_)) -> True
      _ -> False
    }
  })
  assert list.any(orders, fn(one) {
    case one.0 {
      Ok(orders.Lost(_)) -> True
      _ -> False
    }
  })
  assert list.contains(notices, Ok(notices.Sent("receipt:hello")))
  assert list.contains(notices, Ok(notices.Unsure("no reply")))
  assert list.any(notices, fn(one) {
    case one {
      Ok(notices.Unsure(reason)) ->
        string.contains(reason, "the mailer crashed")
      _ -> False
    }
  })
  assert !list.any(parked, string.starts_with(
    _,
    "Deliver(Name(\"notices\"), LineId(Name(\"notices\")",
  ))
}
