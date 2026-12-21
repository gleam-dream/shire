//// A workflow is an address, a port and three pure functions. The address
//// says which commands it takes and which instance each is for. The port loads
//// what a decision needs and saves what it changed. `define` binds them.
////
//// Declare every address first and define the workflows after: two workflows
//// can then send to each other. Declaring an address registers it on the
//// builder it returns, and `context.build` rejects an address with no workflow
//// defined for it.

import folio/codec.{type Codec}
import folio/context.{type Builder, type Root}
import folio/internal/engine
import folio/port.{type Port, type Step}

/// Where a command is sent: a workflow's name, how a command finds its
/// instance, and the codecs of its command, answer and refusal.
pub type Address(c, a, r) =
  engine.Endpoint(c, a, r)

/// An address bound to its port and rules, ready to register.
pub type Workflow(mode) =
  engine.Member(mode)

/// Work a decision asks for once it commits: a command sent now or at a
/// deadline, a deadline cancelled, or an intent published to an outlet.
pub type Effect =
  engine.Effect

/// A typed destination outside the context.
pub type Outlet(c) =
  engine.Outlet(c)

/// What `decide` chose. `Accept` answers now and records a change, `Owe`
/// records a change and answers later, `Refuse` changes nothing.
pub type Decision(answer, change, refusal) {
  Accept(answer, change)
  Owe(change)
  Refuse(refusal)
}

/// An address whose instance is the context's root: `key` finds the root
/// of a command.
pub fn at(
  builder: Builder(Root(k), mode),
  name: String,
  key key: fn(c) -> k,
  command command: Codec(c),
  answer answer: Codec(a),
  refusal refusal: Codec(r),
) -> #(Builder(Root(k), mode), Address(c, a, r)) {
  engine.at(builder, name, key, command, answer, refusal)
}

/// An address whose instance is a part under a root: `key` finds the root
/// and the part of a command.
pub fn under(
  builder: Builder(Root(k), mode),
  name: String,
  part part: Codec(i),
  key key: fn(c) -> #(k, i),
  command command: Codec(c),
  answer answer: Codec(a),
  refusal refusal: Codec(r),
) -> #(Builder(Root(k), mode), Address(c, a, r)) {
  engine.under(builder, name, part, key, command, answer, refusal)
}

/// An address whose instances stand apart from any root: `key` finds the
/// instance of a command.
pub fn apart(
  builder: Builder(root, mode),
  name: String,
  identity identity: Codec(k),
  key key: fn(c) -> k,
  command command: Codec(c),
  answer answer: Codec(a),
  refusal refusal: Codec(r),
) -> #(Builder(root, mode), Address(c, a, r)) {
  engine.apart(builder, name, identity, key, command, answer, refusal)
}

/// Bind an address to its port and its pure rules, which run in this order:
///
/// - `decide(state, facts, command, now)` sees what the port loaded and the
///   turn's time. It must refuse a number that the port cannot store: see
///   `port.bigint`.
/// - `evolve(state, change)` gives the state after an accepted or owed change.
/// - `react(step, now)` lists the effects. The step is what `save` is given:
///   the `command`, the state `before`, the `change` and the state `after`.
///   The change therefore needs no copy of the command's keys.
///
/// They may run several times for one turn, and again in a replay.
pub fn define(
  address: Address(c, a, r),
  port: Port(mode, c, s, f, d),
  decide decide: fn(s, f, c, Int) -> Decision(a, d, r),
  evolve evolve: fn(s, d) -> s,
  react react: fn(Step(c, s, d), Int) -> List(Effect),
) -> Workflow(mode) {
  engine.define(
    address,
    port,
    fn(s, f, c, now) {
      case decide(s, f, c, now) {
        Accept(answer, change) -> engine.Chose(answer, change)
        Owe(change) -> engine.Deferred(change)
        Refuse(refusal) -> engine.Declined(refusal)
      }
    },
    evolve,
    react,
  )
}

/// Send `command` to `to` once the turn commits.
pub fn send(to: Address(c, a, r), command: c) -> Effect {
  engine.send(to, command)
}

/// Send `command` to `to` at `due`, unless the slot is disarmed or armed
/// again first. A slot names one pending deadline of this instance.
/// Another instance, or another workflow with the same key, has slots of its
/// own.
pub fn arm(
  to: Address(c, a, r),
  command: c,
  slot slot: String,
  due due: Int,
) -> Effect {
  engine.arm(slot, due, to, command)
}

/// Cancel this instance's pending deadline in `slot`, if there is one.
pub fn disarm(slot: String) -> Effect {
  engine.disarm(slot)
}

/// Declare a destination outside this context, and register it. Connect its
/// receiver to the open store with `runtime.connect`.
pub fn outlet(
  builder: Builder(r, mode),
  name: String,
  command: Codec(c),
) -> #(Builder(r, mode), Outlet(c)) {
  engine.outlet(builder, name, command)
}

/// Queue `command` for the outlet's receiver once the turn commits.
pub fn publish(outlet: Outlet(c), command: c) -> Effect {
  engine.publish(outlet, command)
}
