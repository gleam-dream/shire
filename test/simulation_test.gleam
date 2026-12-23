//// `shire/simulation` over one context, whose value is the world, and over the
//// two of `pair` with their links. `link_check` runs those on PostgreSQL.

import gleam/int
import gleam/list
import gleam/time/duration
import gleam/time/timestamp
import pair
import shire/codec
import shire/context
import shire/error
import shire/internal/moment
import shire/port
import shire/runtime
import shire/schedule.{Advance, Deliver, Frame, Settle, Submit}
import shire/simulation
import shire/workflow

/// A counter whose command says how often it runs again, two units apart.
/// Below zero it runs for ever, and ten raises.
fn ticking(calls, always, idle) {
  let ctx = context.new("clock")
  let #(ctx, tick) =
    workflow.apart(
      ctx,
      "tick",
      identity: codec.text,
      command: codec.integer,
      key: fn(_) { "clock" },
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, bell) = workflow.outlet(ctx, "bell", codec.integer)
  let #(ctx, again) = workflow.deadline(ctx, "tick", of: tick, to: tick)
  let assert Ok(program) =
    ctx
    |> context.workflow(
      workflow.define(
        tick,
        port.memory(load: fn(n, _) { #(n, Nil) }, save: fn(_, s) { s.after }),
        decide: fn(n, _, command, _) {
          case command {
            10 -> panic as "ten"
            _ -> workflow.Accept(n + 1, Nil)
          }
        },
        evolve: fn(n, _) { n + 1 },
        react: fn(s, now) {
          case s.command {
            0 -> [workflow.publish(bell, s.after)]
            left -> [
              workflow.arm(
                again,
                left - 1,
                due: timestamp.add(now, duration.milliseconds(2)),
              ),
            ]
          }
        },
      ),
    )
    |> context.build
  let start = fn(links) {
    simulation.new(
      world: 0,
      contexts: [
        simulation.context(runtime.memory(program, 0), fn(_, s) {
          runtime.data(s)
        }),
      ],
      links:,
      calls: calls(tick),
      always:,
      idle:,
      settled: fn(n) {
        case n {
          5 -> Ok(Nil)
          _ -> Error("not five")
        }
      },
    )
  }
  // An outlet left out is refused, not found missing later.
  let assert Error(error.Unbound("bell")) = start([])
  let assert Ok(sim) = start([simulation.outside(bell)])
  sim
}

fn anything(_: Int) -> Result(Nil, String) {
  Ok(Nil)
}

pub fn one_context_test() -> Nil {
  let sim =
    ticking(fn(tick) { [simulation.call("c", tick, 4)] }, anything, anything)
  let assert Ok(run) =
    simulation.run(sim, [
      Submit("c"),
      Submit("c"),
      // Not due yet, so nothing.
      Deliver("c.0"),
      Advance("clock", moment.timestamp(2)),
      Deliver("c.0"),
    ])
  assert run.world == 2
  let assert [_, Frame(_, [again]), Frame(_, []), ..] = run.trace
  assert again.again
  use seed <- list.each(int.range(0, 100, [], fn(all, n) { [n, ..all] }))
  let assert Ok(explored) = simulation.explore(sim, seed, 64)
  assert explored.world == 5
  assert simulation.run(sim, explored.schedule) == Ok(explored)
}

pub fn failures_test() -> Nil {
  let endless =
    ticking(fn(tick) { [simulation.call("c", tick, -1)] }, anything, anything)
  let assert Error(schedule.Failure(problem: schedule.Unsettled, ..)) =
    simulation.run(endless, [Submit("c"), Settle])
  let raising =
    ticking(fn(tick) { [simulation.call("c", tick, 12)] }, anything, anything)
  let assert Error(raised) = simulation.explore(raising, 1, 30)
  assert raised.problem == schedule.Raised
  assert raised.schedule == [Submit("c"), Settle]
  let bounded =
    ticking(
      fn(tick) { [simulation.call("c", tick, 4)] },
      fn(n) {
        case n > 2 {
          True -> Error("more than two")
          False -> Ok(Nil)
        }
      },
      anything,
    )
  let assert Error(broken) = simulation.explore(bounded, 1, 30)
  assert broken.problem == schedule.Broken("more than two")
  assert simulation.run(bounded, broken.schedule) == Error(broken)
}

/// Every tick waits for the clock, so nothing is due after the call itself.
/// `always` cannot say this, because it also holds while work is due.
pub fn idle_test() -> Nil {
  let never = fn(_) { Error("idle") }
  let call = fn(tick) { [simulation.call("c", tick, 4)] }
  let assert Error(waiting) =
    simulation.run(ticking(call, anything, never), [Submit("c")])
  assert waiting.problem == schedule.Broken("idle")
  let assert [Frame(Submit("c"), [_])] = waiting.trace
  // The bell of the last tick is due at once, so that step is not idle.
  let done = fn(tick) { [simulation.call("c", tick, 0)] }
  let assert Ok(_) =
    simulation.run(ticking(done, anything, never), [Submit("c")])
  let assert Error(_) =
    simulation.run(ticking(done, anything, never), [
      Submit("c"),
      Deliver("c.0"),
    ])
  // A rule that raises is a failure like any other.
  let raises = fn(_) { panic as "a rule" }
  let assert Error(raised) =
    simulation.explore(ticking(call, anything, raises), 1, 30)
  assert raised.problem == schedule.Raised
}

/// A context with this many commands for others, all due.
fn crowd(size: Int) {
  let ctx = context.new("crowd")
  let #(ctx, out) = workflow.outlet(ctx, "out", codec.integer)
  let #(ctx, go) =
    workflow.apart(
      ctx,
      "go",
      identity: codec.text,
      command: codec.integer,
      key: fn(_) { "go" },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        go,
        port.none(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, _) {
          int.range(from: 0, to: s.command, with: [], run: fn(all, n) {
            [workflow.publish(out, n), ..all]
          })
        },
      ),
    )
    |> context.build
  let assert Ok(sim) =
    simulation.new(
      world: Nil,
      contexts: [
        simulation.context(runtime.memory(definition, Nil), fn(_, _) { Nil }),
      ],
      links: [simulation.outside(out)],
      calls: [simulation.call("c", go, size)],
      always: fn(_) { Ok(Nil) },
      idle: fn(_) { Ok(Nil) },
      settled: fn(_) { Ok(Nil) },
    )
  sim
}

/// A schedule reaches every pending item, however many there are.
pub fn many_pending_test() -> Nil {
  let assert Ok(run) =
    simulation.run(crowd(1100), [Submit("c"), Deliver("c.1099"), Settle])
  let commits = list.flat_map(run.trace, fn(frame) { frame.commits })
  assert list.length(commits) == 1101
}

fn asking(calls) {
  let #(asker, helper) = #(pair.asker(), pair.helper())
  let start = fn(helpers, links) {
    simulation.new(
      world: Nil,
      contexts: [
        simulation.context(runtime.memory(asker.definition, Nil), fn(_, _) {
          Nil
        }),
        ..list.map(helpers, fn(helper: pair.Helper(_)) {
          simulation.context(runtime.memory(helper.definition, Nil), fn(_, _) {
            Nil
          })
        })
      ],
      links:,
      calls: list.map(calls, fn(call: #(String, String)) {
        case call.0 {
          "tell" -> simulation.call(call.1, asker.tell, call.1)
          _ -> simulation.call(call.1, asker.ask, call.1)
        }
      }),
      always: fn(_) { Ok(Nil) },
      idle: fn(_) { Ok(Nil) },
      settled: fn(_) { Ok(Nil) },
    )
  }
  let links = [pair.questions(asker, helper), pair.news(asker, helper)]
  let assert Error(error.Unbound("news")) =
    start([helper], [pair.questions(asker, helper)])
  let assert Error(error.Mismatch("link")) = start([], links)
  // Two deployments of one context cannot be simulated together, although
  // they can send to one receiver: `link_check` shows what happens then.
  let assert Error(error.Invalid("context")) =
    start([helper, pair.helper()], links)
  let assert Ok(sim) = start([helper], links)
  sim
}

/// What the commits of one delivery recorded, first to last.
fn outcomes(what: String, text: String) -> List(#(String, String)) {
  let assert Ok(run) =
    simulation.run(asking([#(what, text)]), [
      Submit(text),
      Deliver(text <> ".0"),
    ])
  let assert [_, Frame(_, commits)] = run.trace
  list.map(commits, fn(c) { #(c.turn, c.outcome) })
}

pub fn link_outcomes_test() -> Nil {
  // The delivery ends as the other context's turn did.
  let after = fn(text, there, back) {
    let item = text <> ".0"
    let taken = case there {
      "refused" <> _ -> "refused Nil"
      _ -> "accepted Nil"
    }
    assert outcomes("ask", text)
      == [
        #(item, there),
        #(item <> ":reply", back),
        #(item, taken),
      ]
  }
  after("yes", "accepted 3", "accepted Nil")
  after("no", "refused \"no\"", "accepted Nil")
  after("yes unwanted", "accepted 12", "refused \"unwanted\"")
  assert outcomes("tell", "owe")
    == [
      #("owe.0", "owed"),
      #("owe.0", "accepted Nil"),
    ]
}

pub fn link_failures_test() -> Nil {
  let fails = fn(text) {
    let sim = asking([#("ask", text)])
    let assert Error(failure) = simulation.explore(sim, 1, 10)
    assert list.first(failure.schedule) == Ok(Submit(text))
    failure
  }
  assert fails("yes unmappable").problem == schedule.Raised
  assert fails("yes unspeakable").problem == schedule.Raised
  assert fails("raise").problem == schedule.Raised
}

/// A request that is owed is done. The reply comes with the settlement.
pub fn owed_request_test() -> Nil {
  let sim = asking([#("ask", "owe an answer")])
  let assert Ok(run) = simulation.run(sim, [Submit("owe an answer"), Settle])
  let assert Ok(Frame(_, commits)) = list.last(run.trace)
  assert list.map(commits, fn(c) { #(c.context, c.outcome) })
    == [#("helper", "owed"), #("asker", "accepted Nil")]
}

/// A delivery cut after each of its commits ends as one that was not.
pub fn link_cut_test() -> Nil {
  let sim = asking([#("ask", "yes")])
  let assert Ok(run) =
    simulation.run(sim, [
      Submit("yes"),
      schedule.Cut("yes.0", 1),
      schedule.Cut("yes.0", 2),
      Deliver("yes.0"),
      Deliver("yes.0"),
    ])
  assert list.map(run.trace, fn(frame) {
      list.map(frame.commits, fn(c) { c.again })
    })
    == [[False], [False], [True, False], [True, True, False], []]
}

/// Two contexts have outlets of the same names, each linked to a helper of its
/// own, and a call has the name of a delivery.
fn two_pairs(more) {
  let #(north, south) = #(pair.asker_in("north"), pair.asker_in("south"))
  let #(of_north, of_south) = #(
    pair.helper_in("of_north"),
    pair.helper_in("of_south"),
  )
  let context = fn(definition) {
    simulation.context(runtime.memory(definition, Nil), fn(_, _) { Nil })
  }
  simulation.new(
    world: Nil,
    contexts: [
      context(north.definition),
      context(south.definition),
      context(of_north.definition),
      context(of_south.definition),
    ],
    links: list.append(
      [
        pair.news(north, of_north),
        pair.news(south, of_south),
        pair.questions(north, of_north),
        pair.questions(south, of_south),
      ],
      more(south, of_north),
    ),
    calls: [
      simulation.call("send", south.tell, "first"),
      simulation.call("send.0", south.tell, "second"),
    ],
    always: fn(_) { Ok(Nil) },
    idle: fn(_) { Ok(Nil) },
    settled: fn(_) { Ok(Nil) },
  )
}

pub fn same_names_test() -> Nil {
  let assert Ok(sim) = two_pairs(fn(_, _) { [] })
  let assert Ok(run) =
    simulation.run(sim, [Submit("send"), Deliver("send.0"), Submit("send.0")])
  assert list.map(run.trace, fn(frame) {
      list.map(frame.commits, fn(c) { #(c.context, c.turn, c.again) })
    })
    == [
      [#("south", "send", False)],
      [#("of_south", "send.0", False), #("south", "send.0", False)],
      [#("south", "send.0", False)],
    ]
  // Every order ends with both delivered, also after the call that has the
  // name of the first's delivery.
  use seed <- list.each(int.range(0, 50, [], fn(all, n) { [n, ..all] }))
  let assert Ok(run) = simulation.explore(sim, seed, 30)
  let received =
    list.flat_map(run.trace, fn(frame) { frame.commits })
    |> list.filter(fn(c) { c.context == "of_south" && !c.again })
  assert list.length(received) == 2
}

/// An item of one call would have the name of another's: both can be delivered.
pub fn names_of_items_test() -> Nil {
  let ctx = context.new("chain")
  let #(ctx, step) =
    workflow.apart(
      ctx,
      "step",
      identity: codec.text,
      command: codec.integer,
      key: fn(_) { "chain" },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        step,
        port.none(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, _) {
          case s.command {
            0 -> []
            left -> [workflow.send(step, left - 1)]
          }
        },
      ),
    )
    |> context.build
  let assert Ok(sim) =
    simulation.new(
      world: Nil,
      contexts: [
        simulation.context(runtime.memory(definition, Nil), fn(_, _) { Nil }),
      ],
      links: [],
      calls: [simulation.call("c", step, 2), simulation.call("c.0", step, 1)],
      always: fn(_) { Ok(Nil) },
      idle: fn(_) { Ok(Nil) },
      settled: fn(_) { Ok(Nil) },
    )
  let assert Ok(run) =
    simulation.run(sim, [
      Submit("c"),
      Deliver("c.0"),
      Submit("c.0"),
      Deliver("c.0.0"),
      Deliver("c.0.0'"),
    ])
  assert list.map(run.trace, fn(frame) { list.length(frame.commits) })
    == [1, 1, 1, 1, 1]
}

/// An outlet has one receiver, as `runtime.link` has it.
pub fn one_link_test() -> Nil {
  let assert Error(error.Invalid("link")) =
    two_pairs(fn(south, of_north) { [pair.news(south, of_north)] })
  Nil
}

/// Callers lose answers in a context that queues no work, too.
pub fn repeated_calls_test() -> Nil {
  let helper = pair.helper()
  let assert Ok(sim) =
    simulation.new(
      world: Nil,
      contexts: [
        simulation.context(runtime.memory(helper.definition, Nil), fn(_, _) {
          Nil
        }),
      ],
      links: [],
      calls: [
        simulation.call("a", helper.answer, "yes"),
        simulation.call("b", helper.answer, "no"),
      ],
      always: fn(_) { Ok(Nil) },
      idle: fn(_) { Ok(Nil) },
      settled: fn(_) { Ok(Nil) },
    )
  let repeated =
    int.range(from: 0, to: 20, with: [], run: fn(all, seed) {
      let assert Ok(run) = simulation.explore(sim, seed, 20)
      list.append(all, list.flat_map(run.trace, fn(frame) { frame.commits }))
    })
    |> list.filter(fn(commit) { commit.again })
  assert repeated != []
}

/// A world that is the store itself shows its clock, not only its commits.
pub fn world_sees_the_clock_test() -> Nil {
  let store = runtime.memory(pair.helper().definition, Nil)
  let anything = fn(_) { Ok(Nil) }
  let assert Ok(sim) =
    simulation.new(
      world: store,
      contexts: [simulation.context(store, fn(_, store) { store })],
      links: [],
      calls: [],
      always: anything,
      idle: anything,
      settled: anything,
    )
  let assert Ok(run) =
    simulation.run(sim, [Advance("helper", moment.timestamp(7))])
  assert runtime.now(run.world) == Ok(moment.timestamp(7))
}
