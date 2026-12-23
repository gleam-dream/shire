//// Runs one or several contexts in memory, joined by the links that join them
//// on PostgreSQL, under a `shire/schedule`. `explore` makes a schedule from a
//// seed, and shortens it if a rule breaks.

import shire/error.{type Fault}
import shire/internal/engine
import shire/internal/simulator
import shire/link.{type Link}
import shire/port.{type Memory}
import shire/runtime.{type Store}
import shire/schedule.{type Action, type Failure, type Run}
import shire/workflow.{type Address, type Outlet}

/// Contexts whose rules read a `world`.
pub type Simulation(world) =
  simulator.Simulation(world)

pub type Context(world) =
  simulator.Context(world)

pub type Call =
  simulator.Call

/// A context of the simulation, at its store's present state and clock. `see`
/// puts what the rules read of it, such as `runtime.data`, into the
/// application's own view of all contexts. It runs after each commit and each
/// step of the clock.
pub fn context(
  store: Store(Memory(db)),
  see: fn(world, Store(Memory(db))) -> world,
) -> Context(world) {
  simulator.context(store, see)
}

/// A command that a schedule may submit, under its message ID.
pub fn call(id: String, address: Address(c, a, r), command: c) -> Call {
  simulator.call(id, address, command)
}

/// An outlet to a system outside the simulation, which accepts everything. To
/// have it answer, write it as a small context.
pub fn outside(outlet: Outlet(c)) -> Link {
  engine.outside(outlet)
}

/// `world` is the view before any context has filled its part. Every outlet
/// needs one link, and every link and call an address in one of the contexts.
///
/// The stores may have a past. A reply to a context that is not here, or an
/// event's copy for a subscriber without a link here, stays pending, as it does
/// on PostgreSQL. `runtime.ready` of its store shows it.
///
/// Three rules read the world and give their own words when they are broken:
///
/// - `always`, after every commit of any context.
/// - `idle`, when no work is due, so that nothing but time or a new call can
///   change anything. What must happen at once has happened by then, and what
///   only a later deadline would repair has not.
/// - `settled`, when a `Settle` found no work left at any time, except what waits
///   for a context that is not here.
///
/// Check the initial world of a resumed store before running `Settle`.
/// Its first clock advance can precede the first `idle` check.
pub fn new(
  world world: world,
  contexts contexts: List(Context(world)),
  links links: List(Link),
  calls calls: List(Call),
  always always: fn(world) -> Result(Nil, String),
  idle idle: fn(world) -> Result(Nil, String),
  settled settled: fn(world) -> Result(Nil, String),
) -> Result(Simulation(world), Fault) {
  simulator.new(world:, contexts:, links:, calls:, always:, idle:, settled:)
}

/// Run a schedule. The same simulation and schedule always give the same
/// result.
pub fn run(
  simulation: Simulation(world),
  schedule: List(Action),
) -> Result(Run(world), Failure) {
  simulator.run(simulation, schedule)
}

/// Take up to `steps` steps chosen by `seed`, and then settle. A failure comes
/// back with a reduced schedule. If a reply mapping raises, the frame can
/// omit a preceding recipient commit. Use `Cut` to inspect that point.
pub fn explore(
  simulation: Simulation(world),
  seed: Int,
  steps: Int,
) -> Result(Run(world), Failure) {
  simulator.explore(simulation, seed, steps)
}
