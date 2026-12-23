//// A refusal by a broken constraint, in memory. `constraint_check` runs the
//// same scenario on PostgreSQL, and compares the two.

import gleam/list
import gleam/option.{Some}
import gleam/string
import pair
import rooms.{type House, type Rooms, both, use_named}
import shire/error
import shire/link
import shire/port.{type Memory}
import shire/runtime.{Accepted, Refused}
import shire/schedule
import shire/simulation

fn started(
  port: rooms.TakePort(Memory(House)),
) -> #(Rooms(Memory(House)), runtime.Store(Memory(House))) {
  let app = rooms.new(port, rooms.named)
  #(app, runtime.checked(runtime.memory(app.definition, rooms.house())))
}

pub fn a_broken_constraint_is_the_refusal_named_for_it_test() {
  let #(app, s) = started(rooms.recorded(rooms.memory()))
  let s = rooms.scenario(s, app)
  assert rooms.seats(runtime.data(s), "small") == ["a"]
  rooms.replays(s)
}

/// The control: the same turns break the rule where the value keeps none.
pub fn a_value_without_the_constraint_is_broken_test() {
  use_named(both)
  let #(app, s) = started(rooms.unkept())
  let assert Ok(#(s, Accepted(1))) =
    runtime.submit(s, "one", app.take, #("small", "a"))
  let assert Ok(#(s, Accepted(2))) =
    runtime.submit(s, "two", app.take, #("small", "b"))
  assert rooms.seats(runtime.data(s), "small") == ["a", "b"]
}

pub fn a_constraint_that_nobody_names_is_a_fault_test() {
  use_named([#("seat_free", "taken")])
  let #(app, s) = started(rooms.memory())
  let assert Ok(#(s, Accepted(1))) =
    runtime.submit(s, "one", app.take, #("small", "a"))
  assert runtime.submit(s, "two", app.take, #("small", "b"))
    == Error(error.Constraint("room_not_full"))
  // Its ID is unused.
  use_named(both)
  let assert Ok(#(_, Refused("full of 1"))) =
    runtime.submit(s, "two", app.take, #("small", "b"))
}

/// Of two refusals for one constraint the first one counts.
pub fn the_first_refusal_for_a_constraint_counts_test() {
  use_named([#("room_not_full", "first"), #("room_not_full", "second")])
  let #(app, s) = started(rooms.memory())
  let assert Ok(#(s, _)) = runtime.submit(s, "one", app.take, #("small", "a"))
  let assert Ok(#(_, Refused("first of 1"))) =
    runtime.submit(s, "two", app.take, #("small", "b"))
}

pub fn a_delivery_that_ends_so_is_done_test() {
  use_named(both)
  let #(app, s) = started(rooms.memory())
  let assert Ok(#(s, _)) = runtime.submit(s, "one", app.take, #("small", "a"))
  let assert Ok(#(s, _)) = runtime.submit(s, "ask", app.ask, #("small", "b"))
  let assert Ok([ticket]) = runtime.ready(s, 10)
  // The control: a fault leaves the item.
  use_named([])
  assert runtime.deliver(s, ticket) == Error(error.Constraint("room_not_full"))
  use_named(both)
  let assert Ok(#(s, runtime.Recorded("take", Refused("full of 1")))) =
    runtime.deliver(s, ticket)
  assert runtime.ready(s, 10) == Ok([])
}

/// Both links of `pair`, to a room with one place instead of the helper.
fn simulated(port: rooms.TakePort(Memory(House))) {
  let asker = pair.asker()
  let app = rooms.new(port, rooms.named)
  let assert Ok(sim) =
    simulation.new(
      world: rooms.house(),
      contexts: [
        simulation.context(runtime.memory(asker.definition, Nil), fn(w, _) { w }),
        simulation.context(
          runtime.memory(app.definition, rooms.house()),
          fn(_, s) { runtime.data(s) },
        ),
      ],
      links: [
        link.request(
          from: asker.questions,
          to: app.take,
          command: fn(seat) { #("small", seat) },
          reply: asker.told,
          with: fn(seat, outcome) { #(seat, string.inspect(outcome)) },
        ),
        link.forward(from: asker.news, to: app.take, command: fn(seat) {
          #("small", seat)
        }),
      ],
      calls: [
        simulation.call("a", asker.ask, "a"),
        simulation.call("b", asker.ask, "b"),
        simulation.call("c", asker.tell, "c"),
      ],
      always: rooms.broken,
      idle: fn(_) { Ok(Nil) },
      settled: fn(_) { Ok(Nil) },
    )
  sim
}

/// Every order of three seats for one place settles, with one of them taken.
/// The receiver's refusal ends a forward, and a request brings it back.
pub fn over_links_the_refusal_ends_the_delivery_test() {
  use_named(both)
  let sim = simulated(rooms.memory())
  list.each([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12], fn(seed) {
    let assert Ok(run) = simulation.explore(sim, seed, 30)
    let assert [_] = rooms.seats(run.world, "small")
    let commits =
      list.flat_map(run.trace, fn(frame) { frame.commits })
      |> list.filter(fn(commit) { !commit.again })
    let ended = fn(workflow, outcome) {
      list.count(commits, fn(commit) {
        commit.workflow == workflow && commit.outcome == outcome
      })
    }
    assert ended("take", "accepted 1") == 1
    assert ended("take", "refused \"full of 1\"") == 2
    assert ended("told", "accepted Nil") == 2
  })
}

/// The controls: without the constraint the rule breaks, and a constraint that
/// nobody names is a fault, which fails a run.
pub fn a_simulation_finds_what_is_not_kept_test() {
  use_named(both)
  let assert Error(schedule.Failure(schedule.Broken("room_not_full"), ..)) =
    simulation.explore(simulated(rooms.unkept()), 1, 30)
  use_named([])
  let assert Error(schedule.Failure(schedule.Faulted(fault), ..)) =
    simulation.explore(simulated(rooms.memory()), 1, 30)
  assert fault == error.Constraint("room_not_full")
}

/// The receipt says which constraint it was, also if the port is not recorded.
/// A turn that broke none has a receipt as before.
pub fn the_receipt_names_the_constraint_test() {
  let #(app, s) = started(rooms.memory())
  let s = rooms.scenario(s, app)
  let trace = fn(id) {
    let assert Ok(Some(audit)) = runtime.audit(s, id)
    audit.trace
  }
  assert trace("one") == "{\"v\":1,\"revision\":1}"
  assert trace("two") == "{\"v\":1,\"revision\":1,\"broken\":\"room_not_full\"}"
  assert trace("again") == "{\"v\":1,\"revision\":1,\"broken\":\"seat_free\"}"
}

@external(erlang, "shire_test_ffi", "granted_after")
fn granted_after(first: String) -> Int

/// Six lost attempts in a row take a place from a context. A broken constraint
/// is none: it says nothing about how many turns fit beside each other.
pub fn a_broken_constraint_leaves_the_places_test() {
  assert granted_after("broken") == 8
  assert granted_after("contended") == 7
}
