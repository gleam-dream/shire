//// A typed address can be shared before the workflow is defined, including
//// in cycles. Only a complete definition can be registered.

import folio
import folio/codec.{type Codec}
import folio/context.{type Builder}
import folio/mapping

pub type Address(c, a, r) =
  folio.Endpoint(c, a, r)

pub type Workflow =
  folio.Member

pub fn at(
  ctx: Builder(folio.Root(k)),
  name: String,
  key: fn(c) -> k,
  command: Codec(c),
  answer: Codec(a),
  reason: Codec(r),
) -> Address(c, a, r) {
  folio.at(context.scope(ctx), name, key, command, answer, reason)
}

pub fn under(
  ctx: Builder(folio.Root(k)),
  name: String,
  part: Codec(i),
  key: fn(c) -> #(k, i),
  command: Codec(c),
  answer: Codec(a),
  reason: Codec(r),
) -> Address(c, a, r) {
  folio.under(context.scope(ctx), name, part, key, command, answer, reason)
}

pub fn apart(
  ctx: Builder(root),
  name: String,
  identity: Codec(k),
  key: fn(c) -> k,
  command: Codec(c),
  answer: Codec(a),
  reason: Codec(r),
) -> Address(c, a, r) {
  folio.apart(context.scope(ctx), name, identity, key, command, answer, reason)
}

pub fn define(
  address: Address(c, a, r),
  storage: mapping.Rows(c, s, f, d),
  decide decide: fn(s, f, c, Int) -> folio.Decision(d, a, r),
  evolve evolve: fn(s, d) -> s,
  react react: fn(s, d, Int) -> List(folio.Effect),
) -> Workflow {
  folio.mapped(address, folio.rule(decide, evolve, react), storage)
}

pub fn send(to: Address(c, a, r), command: c) -> folio.Effect {
  folio.send(to, command)
}

pub fn arm(
  slot: String,
  due: Int,
  to: Address(c, a, r),
  command: c,
) -> folio.Effect {
  folio.arm(slot, due, to, command)
}

pub fn disarm(slot: String) -> folio.Effect {
  folio.disarm(slot)
}

/// Declares a typed destination outside this context. Register the outlet
/// on the context and connect an idempotent receiver at runtime.
pub fn outlet(
  ctx: Builder(r),
  name: String,
  command: Codec(c),
) -> folio.Outlet(c) {
  folio.outlet(context.scope(ctx), name, command)
}

/// Record an intent atomically. Only the runtime invokes the receiver.
pub fn publish(outlet: folio.Outlet(c), command: c) -> folio.Effect {
  folio.publish(outlet, command)
}
