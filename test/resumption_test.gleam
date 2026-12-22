//// A run that is cut, or whose stores go on in another simulation, ends as one
//// that was not: over a link with a request, owed or answered at once, an event
//// with copies, a deadline, messages in a line, and a chain without an end.

import folio/error.{LongChain}
import folio/internal/engine
import folio/port.{type Memory}
import folio/runtime.{type Store}
import folio/schedule.{
  type Action, type Frame, type Run, Cut, Deliver, Failure, Faulted, Frame,
  Settle, Submit,
}
import folio/simulation
import gleam/dict
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import owing.{type Rows, Approve}
import pair
import ported
import shop.{type Book, Order}
import steps

/// One test alone, for `scripts/planted`.
pub fn main() -> Nil {
  case scenario() {
    "every_cut_and_resumption_test" -> every_cut_and_resumption_test()
    "equal_ids_test" -> equal_ids_test()
    "alone_test" -> alone_test()
    "unread_reply_test" -> unread_reply_test()
    "in_line_test" -> in_line_test()
    "chain_test" -> chain_test()
    other -> panic as other
  }
}

@external(erlang, "folio_test_ffi", "scenario")
fn scenario() -> String

type World {
  World(
    desk: Store(Memory(Rows)),
    office: Store(Memory(Rows)),
    shop: Store(Memory(Book)),
    billing: Store(Memory(Book)),
    loyalty: Store(Memory(Book)),
    asker: Store(Memory(Nil)),
    helper: Store(Memory(Nil)),
  )
}

type Part {
  Whole
  /// The office or the shop without the others and their links.
  Office
  Shop
}

/// The stores at the start, and the simulation of any stores after them.
fn world() -> #(World, fn(World, Part) -> simulation.Simulation(World)) {
  let desk = owing.desk(owing.told_memory())
  let office = owing.office(owing.case_memory(), owing.rule)
  let selling = shop.shop(shop.orders_memory())
  let billing = shop.listener("billing", shop.heard_memory())
  let loyalty = shop.listener("loyalty", shop.heard_memory())
  let #(asker, helper) = #(pair.asker(), pair.helper())
  let start =
    World(
      desk: runtime.memory(desk.definition, dict.new()),
      office: runtime.memory(office.definition, dict.new()),
      shop: runtime.memory(selling.definition, dict.new()),
      billing: runtime.memory(billing.definition, dict.new()),
      loyalty: runtime.memory(loyalty.definition, dict.new()),
      asker: runtime.memory(asker.definition, Nil),
      helper: runtime.memory(helper.definition, Nil),
    )
  let build = fn(world: World, part) {
    let cases =
      simulation.context(world.office, fn(w, s) { World(..w, office: s) })
    let orders =
      simulation.context(world.shop, fn(w, s) { World(..w, shop: s) })
    let #(contexts, links, calls) = case part {
      Office -> #([cases], [], [])
      Shop -> #([orders], [], [])
      Whole -> #(
        [
          simulation.context(world.desk, fn(w, s) { World(..w, desk: s) }),
          cases,
          orders,
          simulation.context(world.billing, fn(w, s) { World(..w, billing: s) }),
          simulation.context(world.loyalty, fn(w, s) { World(..w, loyalty: s) }),
          simulation.context(world.asker, fn(w, s) { World(..w, asker: s) }),
          simulation.context(world.helper, fn(w, s) { World(..w, helper: s) }),
        ],
        [
          owing.questions(desk, office),
          shop.heard_by(selling, "billing", billing),
          shop.heard_by(selling, "loyalty", loyalty),
          pair.questions(asker, helper),
          pair.news(asker, helper),
        ],
        [
          simulation.call("ask", desk.ask, #("a", 100)),
          // Nobody answers this one before its deadline.
          simulation.call("wait", desk.ask, #("b", 100)),
          simulation.call("order", selling.place, Order("1", 5)),
          simulation.call("yes", asker.ask, "yes"),
          simulation.call("no", asker.ask, "no"),
          simulation.call("tell", asker.tell, "news"),
          simulation.call("approve", office.cases, Approve("a")),
        ],
      )
    }
    let assert Ok(sim) =
      simulation.new(
        world:,
        contexts:,
        links:,
        calls:,
        always: fn(_) { Ok(Nil) },
        idle: fn(_) { Ok(Nil) },
        settled: fn(_) { Ok(Nil) },
      )
    sim
  }
  #(start, build)
}

fn ran(sim, schedule: List(Action)) -> Run(World) {
  let assert Ok(run) = simulation.run(sim, schedule)
  run
}

/// The commits that were not done before.
fn new(traces: List(List(Frame))) -> Int {
  list.flatten(traces)
  |> list.flat_map(fn(frame) { frame.commits })
  |> list.count(fn(commit) { !commit.again })
}

fn submits(calls: List(String)) -> List(Action) {
  list.map(calls, Submit)
}

/// What a context has pending when a simulation begins, item by item.
fn first_of(context: String) -> List(Action) {
  int.range(0, 8, [], fn(all, n) {
    [Deliver(context <> "." <> int.to_string(n)), ..all]
  })
}

pub fn every_cut_and_resumption_test() -> Nil {
  let #(start, build) = world()
  let calls = ["ask", "wait", "order", "yes", "no", "tell"]
  let schedule =
    list.append(submits(calls), [
      Deliver("ask.0"),
      Deliver("wait.0"),
      Submit("approve"),
      Settle,
    ])
  let sim = build(start, Whole)
  let whole = ran(sim, schedule)
  assert dict.to_list(runtime.data(whole.world.desk))
    == [#("a", ["approved"]), #("b", ["expired"])]
  let steps =
    list.map(whole.trace, fn(frame) { frame.action })
    |> list.filter(fn(action) { action != Settle })
  let all = new([whole.trace])
  let resumed = {
    use n <- list.flat_map(int.range(0, list.length(steps), [], list.prepend))
    let assert #(before, [step, ..after]) = list.split(steps, n)
    let assert Ok(done) = list.find(whole.trace, fn(f) { f.action == step })
    let full = list.length(done.commits)
    use commits <- list.map(int.range(0, 4, [], list.prepend))
    let label = string.inspect(#(step, commits))
    let cut = case step {
      Deliver(item) -> [Cut(item, commits)]
      _ -> []
    }
    let first = ran(sim, list.append(before, cut))
    let assert True = case cut, list.last(first.trace) {
      [_], Ok(frame) if full > 1 ->
        list.length(frame.commits) == int.min(commits, full)
      _, _ -> True
    }
      as label
    // In the same simulation.
    let rest = [step, ..after]
    let same = ran(sim, list.flatten([before, cut, rest]))
    let assert True = same.world == whole.world as label
    let assert True = new([same.trace]) == all as label

    // In another one, whose callers all ask again. An office and a shop that
    // are alone for a while deliver nothing to nobody.
    let office = ran(build(first.world, Office), first_of("office"))
    let shop = ran(build(office.world, Shop), first_of("shop"))
    use between <- list.each([[], [office, shop]])
    let world = case between {
      [] -> first.world
      _ -> shop.world
    }
    let made = list.filter(calls, fn(c) { list.contains(before, Submit(c)) })
    let again = ran(build(world, Whole), submits(made))
    let assert True = new([again.trace]) == 0 as label
    let second =
      ran(
        build(world, Whole),
        list.flatten([
          submits(calls),
          first_of("desk"),
          [Deliver("ask.0"), Deliver("wait.0"), Submit("approve"), Settle],
        ]),
      )
    let assert True = second.world == whole.world as label
    let traces = list.map(between, fn(run: Run(World)) { run.trace })
    let assert True = new([first.trace, second.trace, ..traces]) == all as label
  }
  assert list.length(resumed) > 60
}

/// Two stores took a command under one ID, so their items have one ID too.
/// Each goes over the link of its own context, whichever comes first.
pub fn equal_ids_test() -> Nil {
  let anything = fn(_) { Ok(Nil) }
  let queued = fn(asker: pair.Asker(_), text) {
    let assert Ok(#(store, _)) =
      runtime.submit(
        runtime.memory(asker.definition, Nil),
        "same",
        asker.ask,
        text,
      )
    simulation.context(store, fn(w, _) { w })
  }
  let empty = fn(helper: pair.Helper(_)) {
    simulation.context(runtime.memory(helper.definition, Nil), fn(w, _) { w })
  }
  let #(north, south) = #(pair.asker_in("north"), pair.asker_in("south"))
  let #(of_north, of_south) = #(
    pair.helper_in("of_north"),
    pair.helper_in("of_south"),
  )
  let contexts = [
    queued(north, "yes"),
    queued(south, "no"),
    empty(of_north),
    empty(of_south),
  ]
  let to_north = [
    #("of_north", "accepted 3"),
    #("north", "accepted Nil"),
    #("north", "accepted Nil"),
  ]
  let to_south = [
    #("of_south", "refused \"no\""),
    #("south", "accepted Nil"),
    #("south", "refused Nil"),
  ]
  use contexts <- list.each([contexts, list.reverse(contexts)])
  let assert Ok(sim) =
    simulation.new(
      world: Nil,
      contexts:,
      links: [
        pair.questions(north, of_north),
        pair.questions(south, of_south),
        pair.news(north, of_north),
        pair.news(south, of_south),
      ],
      calls: [],
      always: anything,
      idle: anything,
      settled: anything,
    )
  let #(north, south) = #(
    #(Deliver("north.0"), to_north),
    #(Deliver("south.0"), to_south),
  )
  use steps <- list.each([[north, south], [south, north], [north], [south]])
  let assert Ok(run) = simulation.run(sim, list.map(steps, fn(s) { s.0 }))
  assert list.map(run.trace, fn(frame) {
      list.map(frame.commits, fn(c) { #(c.context, c.outcome) })
    })
    == list.map(steps, fn(s) { s.1 })
}

/// A reply whose asker is not in the simulation, and a copy whose subscriber is
/// not, wait as they do on PostgreSQL. `Settle` has nothing to do with them.
pub fn alone_test() -> Nil {
  let #(start, build) = world()
  let calls = [Submit("ask"), Submit("order")]
  let first =
    ran(
      build(start, Whole),
      list.append(calls, [Deliver("ask.0"), Submit("approve")]),
    )
  let office = ran(build(first.world, Office), [Settle])
  assert office.trace == [Frame(Settle, [])]
  let shop = ran(build(office.world, Shop), [Settle])
  // The event is copied to both, and no copy is delivered.
  assert list.map(shop.trace, fn(frame) { list.length(frame.commits) })
    == [0, 1]
  assert runtime.ready(shop.world.shop, 10) |> result.map(list.length) == Ok(2)
  let whole = ran(build(shop.world, Whole), [Settle])
  assert dict.to_list(runtime.data(whole.world.desk)) == [#("a", ["approved"])]
  assert dict.to_list(runtime.data(whole.world.billing)) == [#("1", 1)]
  assert dict.to_list(runtime.data(whole.world.loyalty)) == [#("1", 1)]
}

/// The link's mapping raises on this answer. A delivery that stops at its first
/// commit has not read it, and the next one does.
pub fn unread_reply_test() -> Nil {
  let #(asker, helper) = #(pair.asker(), pair.helper())
  let anything = fn(_) { Ok(Nil) }
  let assert Ok(sim) =
    simulation.new(
      world: Nil,
      contexts: [
        simulation.context(runtime.memory(asker.definition, Nil), fn(w, _) { w }),
        simulation.context(runtime.memory(helper.definition, Nil), fn(w, _) {
          w
        }),
      ],
      links: [pair.questions(asker, helper), pair.news(asker, helper)],
      calls: [simulation.call("c", asker.ask, "yes unspeakable")],
      always: anything,
      idle: anything,
      settled: anything,
    )
  let before = [Submit("c"), Cut("c.0", 1)]
  let raises = fn(steps) { ported.raises(fn() { simulation.run(sim, steps) }) }
  assert !raises(before)
  let assert Ok(run) = simulation.run(sim, before)
  assert list.map(run.trace, fn(frame) { list.length(frame.commits) }) == [1, 1]
  assert raises(list.append(before, [Cut("c.0", 2)]))
  assert raises(list.append(before, [Settle]))
}

type Notes =
  List(String)

type Both {
  Both(near: Store(Memory(Notes)), far: Store(Memory(Notes)))
}

/// The two contexts of `steps`, and the simulation of any stores after them. In
/// it no step may come before the one before it.
fn stepping(calls) -> #(Both, fn(Both) -> simulation.Simulation(Both)) {
  let near = steps.near(steps.in_memory())
  let far = steps.far(steps.in_memory())
  let #(out, back) = steps.links(near, far)
  let start =
    Both(
      near: runtime.memory(near.definition, []),
      far: runtime.memory(far.definition, []),
    )
  let ordered = fn(world: Both) {
    let notes = noted(world)
    use text <- list.try_each(notes)
    let assert Ok(#(id, step)) = string.split_once(text, " ")
    let assert Ok(n) = int.parse(step)
    case n == 1 || list.contains(notes, id <> " " <> int.to_string(n - 1)) {
      True -> Ok(Nil)
      False -> Error(text <> " came too early")
    }
  }
  let build = fn(world: Both) {
    let assert Ok(sim) =
      simulation.new(
        world:,
        contexts: [
          simulation.context(world.near, fn(w, s) { Both(..w, near: s) }),
          simulation.context(world.far, fn(w, s) { Both(..w, far: s) }),
        ],
        links: list.append(out, back),
        calls: calls(near),
        always: ordered,
        idle: fn(_) { Ok(Nil) },
        settled: fn(_) { Ok(Nil) },
      )
    sim
  }
  #(start, build)
}

fn noted(world: Both) -> Notes {
  list.append(runtime.data(world.near), runtime.data(world.far))
  |> list.sort(string.compare)
}

/// A line that was cut anywhere goes on in its order in another simulation,
/// whatever is tried first there.
pub fn in_line_test() -> Nil {
  use how <- list.each(["line", "across"])
  let #(start, build) =
    stepping(fn(near: steps.Near(_)) {
      [simulation.call("a", near.go, #("a", how))]
    })
  let assert Ok(whole) = simulation.run(build(start), [Submit("a"), Settle])
  assert noted(whole.world) == ["a 1", "a 2", "a 3"]
  let all = new([whole.trace])
  use done <- list.each([0, 1, 2])
  use commits <- list.each([0, 1, 2])
  let line = ["a.0", "a.1", "a.2"]
  let assert #(before, [next, ..later]) = list.split(line, done)
  let assert Ok(first) =
    simulation.run(
      build(start),
      list.flatten([
        [Submit("a")],
        list.map(before, Deliver),
        [Cut(next, commits)],
      ]),
    )
  let label = string.inspect(#(how, done, commits))
  let gone = list.length(engine.pending(first.world.near)) < 3 - done
  // What follows the one that was cut does not go, here or there.
  let assert Ok(same) =
    simulation.run(
      build(start),
      list.flatten([
        [Submit("a")],
        list.map(before, Deliver),
        [Cut(next, commits)],
        list.map(later, Deliver),
      ]),
    )
  let assert True = gone || noted(same.world) == noted(first.world) as label
  use tried <- list.each(list.permutations(["near.0", "near.1", "near.2"]))
  let second =
    simulation.run(
      build(first.world),
      list.append(list.map(tried, Deliver), [Settle]),
    )
  let assert Ok(second) = second as label
  let assert True = noted(second.world) == noted(whole.world) as label
  let assert True = new([first.trace, second.trace]) == all as label
}

/// A chain is as long in a simulation that goes on with it: over a forward, a
/// request that is answered at once or later, and an event.
pub fn chain_test() -> Nil {
  let #(start, build) =
    stepping(fn(near: steps.Near(_)) {
      [
        simulation.call("spin", near.spin, #("s", -1)),
        simulation.call("ping", near.ping, "p"),
        simulation.call("ask", near.ask, "q"),
        simulation.call("late", near.ask, "late q"),
        simulation.call("ring", near.ring, #("r", 0)),
      ]
    })
  use call <- list.each(["spin", "ping", "ask", "late", "ring"])
  let endless = fn(world, schedule) {
    let assert Error(Failure(problem: Faulted(LongChain), trace:, ..)) =
      simulation.run(build(world), schedule)
      as call
    turns(trace)
  }
  let all = endless(start, [Submit(call), Settle])
  // By the name of what is pending, since each simulation names it anew.
  let step = fn(world, action: fn(String) -> Action) {
    list.fold(["near.0", "far.0"], #(world, 0), fn(seen, item) {
      let assert Ok(run) = simulation.run(build(seen.0), [action(item)])
      #(run.world, seen.1 + turns(run.trace))
    })
  }
  let assert Ok(first) = simulation.run(build(start), [Submit(call)])
  let #(world, count) =
    list.fold(list.repeat(Nil, 7), #(first.world, 1), fn(seen, _) {
      let #(world, cut) = step(seen.0, Cut(_, 1))
      let #(world, more) = step(world, Deliver)
      #(world, seen.1 + cut + more)
    })
  let rest = endless(world, [Settle])
  assert #(call, rest + count) == #(call, all)
}

/// The turns of the workflows in a chain that were not done before. Of a
/// delivery that ends it, the record may be missing.
fn turns(trace: List(Frame)) -> Int {
  list.flat_map(trace, fn(frame) { frame.commits })
  |> list.count(fn(commit) {
    !commit.again
    && list.contains(
      ["spin", "ping", "pong", "ask", "answer", "ring", "hear"],
      commit.workflow,
    )
  })
}
