//// Running contexts: a plan of definitions, started on a backend, whose
//// contexts are sent commands and read.

import canton.{type Answer, type Definition}
import canton/backend.{type Backend}
import canton/contract.{type Id, type Name, type Partition}
import canton/internal/rules.{type Rules}
import canton/internal/turn
import canton/storage.{type LoadError}
import gleam/list
import gleam/option.{type Option}

/// The contexts a system will start with.
pub opaque type Plan {
  Plan(names: List(Name))
}

/// A handle on a context added to a plan, to get it once the system starts.
pub opaque type Handle(state, command, refusal) {
  Handle(rules: Rules(state, command, refusal))
}

/// A started system: its contexts on one backend.
pub opaque type System {
  System(backend: Backend, names: List(Name))
}

/// A started context.
pub opaque type Context(state, command, refusal) {
  Context(rules: Rules(state, command, refusal), backend: Backend)
}

/// Why a system did not start.
pub type Problem {
  Cycle(through: List(Name))
  UndeclaredTopic(listener: Name, sender: Name, kind: String)
  UnknownContext(Name)
  NotInstalled(context: Name, expected: Int, found: Option(Int))
}

/// A plan with no context yet.
pub fn system() -> Plan {
  Plan(names: [])
}

/// Add a context to a plan.
pub fn add(
  plan: Plan,
  definition: Definition(state, command, refusal),
) -> #(Plan, Handle(state, command, refusal)) {
  #(
    Plan(names: [canton.definition_name(definition), ..plan.names]),
    Handle(rules: canton.definition_rules(definition)),
  )
}

/// Start a plan's contexts on a backend.
pub fn start(plan: Plan, on backend: Backend) -> Result(System, List(Problem)) {
  Ok(System(backend:, names: list.reverse(plan.names)))
}

/// A started context, by the handle its plan gave.
pub fn get(
  system: System,
  handle: Handle(state, command, refusal),
) -> Context(state, command, refusal) {
  Context(rules: handle.rules, backend: system.backend)
}

/// One command, in a turn of its partition.
pub fn send(
  ctx: Context(state, command, refusal),
  id: Id,
  command: command,
) -> Answer(refusal) {
  turn.run(ctx.backend, ctx.rules, id, command)
}

/// A query: the partition's state as committed, outside any turn.
pub fn read(
  ctx: Context(state, command, refusal),
  partition: Partition,
) -> Result(state, LoadError) {
  turn.read(ctx.backend, ctx.rules, partition)
}
