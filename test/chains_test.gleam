//// Messages that keep their order and chains without an end, in memory and in
//// the simulator.

import folio/error.{LongChain, TooEarly}
import folio/internal/engine
import folio/internal/protocol as p
import folio/port.{type Memory}
import folio/runtime.{Accepted}
import folio/schedule.{Broken, Faulted, Settle, Submit}
import folio/simulation
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import shop.{Order}
import steps

type Notes =
  List(String)

/// The two contexts of `steps`, whose notes are the world: those of `near`, and
/// those of `far`. `always` holds that no step comes before the one before it.
fn simulated(calls) -> simulation.Simulation(#(Notes, Notes)) {
  let near = steps.near(steps.in_memory())
  let far = steps.far(steps.in_memory())
  let #(out, back) = steps.links(near, far)
  let ordered = fn(world: #(Notes, Notes)) {
    let noted = fn(text) {
      list.contains(world.0, text) || list.contains(world.1, text)
    }
    use text <- list.try_each(list.append(world.0, world.1))
    let assert Ok(#(id, step)) = string.split_once(text, " ")
    case int.parse(step) {
      Ok(n) if n > 1 ->
        case noted(id <> " " <> int.to_string(n - 1)) {
          True -> Ok(Nil)
          False -> Error(text <> " came too early")
        }
      _ -> Ok(Nil)
    }
  }
  let assert Ok(sim) =
    simulation.new(
      world: #([], []),
      contexts: [
        simulation.context(
          runtime.memory(near.definition, []),
          fn(world: #(Notes, Notes), s) { #(runtime.data(s), world.1) },
        ),
        simulation.context(
          runtime.memory(far.definition, []),
          fn(world: #(Notes, Notes), s) { #(world.0, runtime.data(s)) },
        ),
      ],
      links: list.append(out, back),
      calls: calls(near),
      always: ordered,
      idle: fn(_) { Ok(Nil) },
      settled: fn(_) { Ok(Nil) },
    )
  sim
}

fn going(how: String) {
  simulated(fn(near: steps.Near(Memory(Notes))) {
    [
      simulation.call("a", near.go, #("a", how)),
      simulation.call("b", near.go, #("b", how)),
    ]
  })
}

fn seeds(n: Int) -> List(Int) {
  int.range(from: 0, to: n, with: [], run: fn(all, seed) { [seed, ..all] })
}

/// A rule that relies on an order and does not say so is found.
pub fn an_order_that_nobody_asked_for_test() -> Nil {
  let sim = going("loose")
  let failures = {
    use seed <- list.filter_map(seeds(20))
    case simulation.explore(sim, seed, 40) {
      Error(failure) -> Ok(failure.problem)
      Ok(_) -> Error(Nil)
    }
  }
  let assert [Broken(_), ..] = failures
  Nil
}

pub fn an_order_that_was_asked_for_test() -> Nil {
  use how <- list.each(["line", "across"])
  let sim = going(how)
  use seed <- list.each(seeds(200))
  let assert Ok(run) = simulation.explore(sim, seed, 40)
  assert list.length(run.world.0) + list.length(run.world.1) == 6
}

/// A chain without an end is a fault of its own, also over links. One of a
/// hundred ends.
pub fn endless_test() -> Nil {
  let spinning = fn(times) {
    simulated(fn(near: steps.Near(Memory(Notes))) {
      [simulation.call("s", near.spin, #("s", times))]
    })
  }
  let assert Error(schedule.Failure(problem: Faulted(LongChain), ..)) =
    simulation.run(spinning(-1), [Submit("s"), Settle])
  let assert Ok(_) = simulation.run(spinning(100), [Submit("s"), Settle])
  let assert Error(schedule.Failure(problem: Faulted(LongChain), ..)) =
    simulation.run(spinning(101), [Submit("s"), Settle])
  let circling =
    simulated(fn(near: steps.Near(Memory(Notes))) {
      [simulation.call("p", near.ping, "p")]
    })
  let assert Error(schedule.Failure(problem: Faulted(LongChain), ..)) =
    simulation.run(circling, [Submit("p"), Settle])
  Nil
}

/// What a turn of `go` queued, by the place among its effects.
fn sent(how: String) {
  let near = steps.near(steps.in_memory())
  let store = runtime.memory(near.definition, [])
  let assert Ok(#(store, Accepted(Nil))) =
    runtime.submit(store, "a", near.go, #("a", how))
  let work =
    list.map(engine.pending(store), engine.work)
    |> list.sort(fn(a, b) { string.compare(a.message.body, b.message.body) })
  #(store, work)
}

/// An order changes neither the IDs of the messages nor what else they are.
pub fn the_same_messages_test() -> Nil {
  let #(_, loose) = sent("loose")
  let #(_, line) = sent("line")
  let ids = fn(all) { list.map(all, fn(work: p.Work) { work.id }) }
  assert ids(loose) == ids(line)
  assert list.all(loose, fn(work) { work.line == None && work.depth == 1 })
  let assert [first, _, _] = line
  assert list.map(line, fn(work) { work.line })
    == [
      Some(p.Line(first.id, 0)),
      Some(p.Line(first.id, 1)),
      Some(p.Line(first.id, 2)),
    ]
}

pub fn a_ticket_for_a_later_one_test() -> Nil {
  let #(store, _) = sent("line")
  let assert Ok([first]) = runtime.ready(store, 10)
  let assert Ok(later) =
    list.find(engine.pending(store), fn(ticket) { ticket != first })
  assert runtime.deliver(store, later) == Error(TooEarly)
  let assert Ok(#(store, _)) = runtime.deliver(store, first)
  let assert Ok([_]) = runtime.ready(store, 10)
  Nil
}

/// A copy of an event and a late reply are one turn further on, too.
pub fn depth_test() -> Nil {
  let selling = shop.shop(shop.orders_memory())
  let listener = shop.listener("billing", shop.heard_memory())
  let store = runtime.memory(selling.definition, shop.none())
  let assert Ok(store) =
    engine.keep_in_memory(
      store,
      shop.heard_by(selling, "billing", listener),
      "b.hear",
    )
  let assert Ok(#(store, Accepted(Nil))) =
    runtime.submit(store, "a", selling.place, Order("a", 1))
  let assert [event] = engine.pending(store)
  assert engine.work(event).depth == 1
  let assert Ok(#(store, _)) = runtime.deliver(store, event)
  let assert [copy] = engine.pending(store)
  assert engine.work(copy).depth == 2
  let receipt =
    p.receipt("input:a", "w:a", p.Envelope("w", ""), 0, p.Yes(""), "null")
  let assert [#("input:b", reply)] =
    p.late(receipt, 0, p.Yes(""), 7, [
      #("input:b", Some(p.Asker("somebody", ""))),
    ])
  assert reply.depth == 8
}
