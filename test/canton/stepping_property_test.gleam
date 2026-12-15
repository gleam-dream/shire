//// For random commands from a seeded generator: performing pending work in
//// a random order, with random duplicate performs, ends in the same
//// states as performing it in order. Order within a source partition is
//// kept per listener; partitions interleave freely, so only the ledger,
//// which hears every partition, may see them in another order.

import canton/contract
import canton/memory
import canton/system.{type Context, type System}
import canton/work.{type Work}
import gleam/int
import gleam/list
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import support/counter
import support/gate
import support/ledger
import support/listing
import support/picky
import support/random.{type Random, Random, next, pick}
import support/tabs

const seeds = 30

const commands = 30

const tabs_used = ["t1", "t2", "t3"]

/// Each round drains what is pending, then the clock moves on.
const rounds = 15

type World {
  World(
    system: System,
    clock: memory.Clock,
    tabs: Context(tabs.Tab, tabs.Command, tabs.Refusal),
    counter: Context(counter.State, counter.Command, counter.Refusal),
    gate: Context(gate.State, gate.Command, gate.Refusal),
    picky: Context(List(Int), picky.Command, picky.Refusal),
    ledger: Context(List(String), String, ledger.Refusal),
  )
}

fn world() -> World {
  let clock = memory.clock(at: timestamp.from_unix_seconds(1_000_000))
  let #(plan, tabs) =
    system.system()
    |> system.add(tabs.definition(
      "tabs",
      memory.storage(tabs.initial(), tabs.decider()),
    ))
  let #(plan, counter) =
    system.add(
      plan,
      counter.definition(
        "counter",
        "tabs",
        memory.storage(counter.initial(), counter.decider("counter")),
      ),
    )
  let #(plan, gate) =
    system.add(
      plan,
      gate.definition(
        "gate",
        "tabs",
        "counter",
        memory.storage(gate.initial(), gate.decider()),
      ),
    )
  let #(plan, picky) =
    system.add(
      plan,
      picky.definition(
        "picky",
        tabs.added("tabs"),
        memory.storage(picky.initial(), picky.decider()),
      ),
    )
  let #(plan, ledger) =
    system.add(plan, ledger.definition(memory.storage([], ledger.decider())))
  let options =
    system.Options(
      max_attempts: 3,
      pause: duration.seconds(1),
      longest_pause: duration.seconds(30),
    )
  let assert Ok(started) =
    system.start_with(plan, on: memory.backend(clock), options:)
  let assert Ok(tabs) = system.get(started, tabs)
  let assert Ok(counter) = system.get(started, counter)
  let assert Ok(gate) = system.get(started, gate)
  let assert Ok(picky) = system.get(started, picky)
  let assert Ok(ledger) = system.get(started, ledger)
  World(started, clock, tabs, counter, gate, picky, ledger)
}

fn command(random: Random) -> #(tabs.Command, Random) {
  let #(tab, random) = pick(random, tabs_used)
  let #(kind, random) = next(random, 8)
  case kind {
    0 -> #(tabs.Open(tab), random)
    1 -> #(tabs.Close(tab), random)
    _ -> {
      // From -2 to 70: some refused by the tab, some by the picky
      // listener, and 13 crashes the counter.
      let #(amount, random) = next(random, 73)
      #(tabs.Add(tab, amount - 2), random)
    }
  }
}

fn send_all(world: World, seed: Int) -> Nil {
  list.fold(random.numbers(1, commands), Random(seed), fn(random, i) {
    let #(command, random) = command(random)
    let id = contract.id("s" <> int.to_string(seed) <> "c" <> int.to_string(i))
    let _ = system.send(world.tabs, id, command)
    random
  })
  // Every tab opened, so the gate and the counters have something to do.
  list.each(tabs_used, fn(tab) {
    let _ = system.send(world.tabs, contract.id("open-" <> tab), tabs.Open(tab))
    let _ =
      system.send(world.tabs, contract.id("add-" <> tab), tabs.Add(tab, 9))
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
      let _ = system.perform(world.system, work)
      let #(again, random) = next(random, 4)
      let random = case again, done {
        0, [_, ..] -> {
          let #(old, random) = pick(random, done)
          let _ = system.perform(world.system, old)
          random
        }
        _, _ -> random
      }
      drain(world, random, [work, ..done])
    }
  }
}

/// What every context holds at the end, the ledger's entries sorted, and
/// what is parked.
fn states(world: World) {
  let per_tab =
    list.map(tabs_used, fn(tab) {
      let partition = contract.partition(tab)
      #(
        system.read(world.tabs, partition),
        system.read(world.counter, partition),
        system.read(world.gate, partition),
        system.read(world.picky, partition),
      )
    })
  let assert Ok(entered) = system.read(world.ledger, contract.partition("book"))
  let parked =
    list.map(listing.parked(world.system), fn(parked) {
      string.inspect(parked.work)
    })
    |> list.sort(string.compare)
  #(per_tab, list.sort(entered, string.compare), parked)
}

pub fn any_order_with_duplicates_ends_as_the_in_order_run_test() {
  list.each(random.numbers(1, seeds), fn(seed) {
    let ordered = world()
    send_all(ordered, seed)
    in_order(ordered)
    let shuffled = world()
    send_all(shuffled, seed)
    at_random(shuffled, seed)
    assert states(shuffled) == states(ordered)
    // And nothing is left pending at the end.
    assert listing.pending(shuffled.system) == []
  })
}
