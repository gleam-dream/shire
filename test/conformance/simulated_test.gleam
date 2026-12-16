//// The simulation's chain, on any backend: a tells b, b announces, c
//// hears and tells a back, a bounded number of times. Its run on a rig
//// makes the very choices its run on the memory backend makes.

import canton/backend.{type Backend}
import canton/contract.{type Partition}
import canton/simulation.{type Scenario}
import canton/system.{type Context}
import conformance/support/chain
import conformance/support/joined
import conformance/support/origin.{type Origin}
import conformance/support/reads
import gleam/list
import gleam/string
import gleam/time/duration
import rig.{type Rig}

/// The steps a run of a scenario takes at most.
pub const budget = 4000

const chains = [#("x", 4), #("y", 3), #("z", 5)]

pub fn options() -> system.Options {
  system.Options(
    ..system.defaults(),
    max_attempts: 3,
    pause: duration.seconds(1),
    longest_pause: duration.seconds(30),
    claim: duration.seconds(30),
  )
}

pub fn get(started: system.System(Origin), handle) {
  let assert Ok(ctx) = system.get(started, handle)
  ctx
}

pub fn start(
  plan: system.Plan(Origin),
  backend: Backend,
) -> system.System(Origin) {
  let assert Ok(started) =
    system.start_with(plan, on: backend, options: options())
  started
}

/// The states of every partition of a context.
pub fn states(
  ctx: Context(state, command, signal, answer, refusal, origin),
) -> system.View(List(#(Partition, state))) {
  system.view(of: ctx, by: reads.state)
}

/// The chain, its states kept by the rig's storage.
pub fn chain_on(rig: Rig) -> fn(Backend) -> Scenario(Origin) {
  fn(backend) { chain_scenario(rig, backend) }
}

fn chain_scenario(rig: Rig, backend: Backend) -> Scenario(Origin) {
  let #(plan, a) =
    system.plan(origins: origin.codec())
    |> system.add(chain.a(chain.storage(rig)))
  let #(plan, b) = system.add(plan, chain.b(chain.storage(rig)))
  let #(plan, c) = system.add(plan, chain.c(chain.storage(rig)))
  let started = start(plan, backend)
  let a = get(started, a)
  let b = get(started, b)
  let c = get(started, c)
  let script =
    list.map(chains, fn(one) {
      simulation.send(
        a,
        "begin-" <> one.0,
        origin.a_test(),
        chain.Link(one.0, 1, one.1),
      )
    })
  let all = system.both(states(a), system.both(states(b), states(c)))
  let shape = fn(at_end: Bool) {
    fn(all) {
      let #(a, #(b, c)) = all
      chains
      |> list.filter_map(fn(one) {
        let #(key, bound) = one
        let a = joined.at(a, key, chain.initial())
        let b = joined.at(b, key, chain.initial())
        let c = joined.at(c, key, chain.initial())
        let counting = fn(taken: List(Int)) {
          taken == list.index_map(taken, fn(_, index) { index + 1 })
        }
        let la = list.length(a)
        let lb = list.length(b)
        let lc = list.length(c)
        let ok =
          counting(a)
          && counting(b)
          && counting(c)
          && lb <= la
          && lc <= lb
          && la <= lc + 1
          && la <= bound
          && case at_end {
            True -> la == bound && lc == bound
            False -> True
          }
        case ok {
          True -> Error(Nil)
          False -> Ok(key <> ": " <> string.inspect(#(a, b, c)))
        }
      })
    }
  }
  simulation.scenario(started, script)
  |> simulation.always(system.invariant(
    named: "each link is taken once, in order, after the one before",
    over: all,
    check: shape(False),
  ))
  |> simulation.finally(system.invariant(
    named: "every chain reaches its bound",
    over: all,
    check: shape(True),
  ))
  |> simulation.order_insensitive(all)
}

/// The scenarios are the backend's to keep: the chain, run on the rig on
/// the run's manual clock, makes the very choices it makes on the memory
/// backend and ends as it does, in order and out of it.
pub fn a_scenario_runs_the_same_on_every_backend_test() {
  use rig <- rig.each()
  let on_memory =
    simulation.run(
      chain_on(rig.memory()),
      seed: 7,
      faults: simulation.no_faults(),
      budget:,
    )
  let on_rig =
    simulation.run_on(
      chain_on(rig),
      on: fn(clock) { rig.backend(rig, clock) },
      seed: 7,
      faults: simulation.no_faults(),
      budget:,
    )
  let assert Ok(on_memory) = on_memory
  let assert Ok(on_rig) = on_rig
  assert on_rig.trace == on_memory.trace
  assert on_rig.steps == on_memory.steps
}
