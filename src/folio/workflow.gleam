//// A typed address can be shared before the workflow is defined, including
//// in cycles. Declaring an address registers it on the builder it returns;
//// `context.build` rejects an address with no workflow defined for it.

import folio/codec.{type Codec}
import folio/context.{type Builder, type Root}
import folio/internal/engine
import folio/internal/rows

/// Where a command is sent: a workflow's name, how a command finds its
/// instance, and the codecs of its command, answer and refusal.
pub type Address(c, a, r) =
  engine.Endpoint(c, a, r)

/// An address bound to its storage and rules, ready to register.
pub type Workflow =
  engine.Member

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

pub fn at(
  builder: Builder(Root(k)),
  name: String,
  key: fn(c) -> k,
  command: Codec(c),
  answer: Codec(a),
  reason: Codec(r),
) -> #(Builder(Root(k)), Address(c, a, r)) {
  engine.at(builder, name, key, command, answer, reason)
}

pub fn under(
  builder: Builder(Root(k)),
  name: String,
  part: Codec(i),
  key: fn(c) -> #(k, i),
  command: Codec(c),
  answer: Codec(a),
  reason: Codec(r),
) -> #(Builder(Root(k)), Address(c, a, r)) {
  engine.under(builder, name, part, key, command, answer, reason)
}

pub fn apart(
  builder: Builder(root),
  name: String,
  identity: Codec(k),
  key: fn(c) -> k,
  command: Codec(c),
  answer: Codec(a),
  reason: Codec(r),
) -> #(Builder(root), Address(c, a, r)) {
  engine.apart(builder, name, identity, key, command, answer, reason)
}

/// Bind an address to its storage and its pure rules. `decide` sees the
/// state and facts the storage mapping loads, the command and the turn's
/// time; `evolve` folds an accepted or owed change into the state; `react`
/// lists the effects of the evolved state.
pub fn define(
  address: Address(c, a, r),
  storage: rows.Mapping(c, s, f, d),
  decide decide: fn(s, f, c, Int) -> Decision(a, d, r),
  evolve evolve: fn(s, d) -> s,
  react react: fn(s, d, Int) -> List(Effect),
) -> Workflow {
  engine.define(
    address,
    storage,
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

pub fn send(to: Address(c, a, r), command: c) -> Effect {
  engine.send(to, command)
}

pub fn arm(slot: String, due: Int, to: Address(c, a, r), command: c) -> Effect {
  engine.arm(slot, due, to, command)
}

pub fn disarm(slot: String) -> Effect {
  engine.disarm(slot)
}

/// Declares a typed destination outside this context, and registers it.
/// Connect an idempotent receiver at runtime with `runtime.connect`.
pub fn outlet(
  builder: Builder(r),
  name: String,
  command: Codec(c),
) -> #(Builder(r), Outlet(c)) {
  engine.outlet(builder, name, command)
}

/// Record an intent atomically. Only the runtime invokes the receiver.
pub fn publish(outlet: Outlet(c), command: c) -> Effect {
  engine.publish(outlet, command)
}
