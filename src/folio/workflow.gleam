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
import gleam/time/timestamp.{type Timestamp}

/// Where a command is sent: a workflow's name, how a command finds its
/// instance, and the codecs of its command, answer and refusal.
pub type Address(c, a, r) =
  engine.Endpoint(c, a, r)

/// An address bound to its port and rules, ready to register.
pub type Workflow(mode) =
  engine.Member(mode)

/// Work a decision asks for once it commits: a command sent now or at a
/// deadline, a deadline cancelled, or an intent published to an outlet. `by`
/// is the command of the workflow whose `react` returns it.
pub type Effect(by) =
  engine.Effect(by, engine.AnyEffect)

/// What `in_order` takes: a command that is sent, or one that is published.
pub type Message(by) =
  engine.Effect(by, engine.OnlyMessages)

/// A deadline of a workflow whose command is `by`, which sends a `c`.
pub type Deadline(by, c) =
  engine.Deadline(by, c)

/// A typed destination outside the context.
pub type Outlet(c) =
  engine.Outlet(c)

/// What `decide` chose. `Accept` answers now and records a change, `Owe`
/// records a change and answers later, `Refuse` changes nothing.
///
/// **One change names the whole transition.** What happens together stands in one
/// record, so `decide` cannot name half of it, and `save` and `evolve` read the
/// same value:
///
///     Placed(order: String, total: Int, lines: List(Line))
///
/// The order and its total always come together, so they are fields. Only the
/// number of lines is open, so only those are a list. A list of small changes,
/// `[Created(id), Totalled(9)]`, would also allow an order without a total.
///
/// `Settle` is `Accept` for a turn that also ends what its instance owes:
/// `owed` is the answer or the refusal of every command that this instance
/// answered with `Owe` and has not settled. If there is none, the turn ends
/// with `Invalid("settlement of <workflow>")` and changes nothing: the state must say
/// whether the instance owes.
///
/// `Unless` names a constraint of the application's tables, and the refusal to
/// give if the save breaks it:
///
///     Accept(total, line)
///     |> Unless(constraint: "orders_within_limit", refusal: OverLimit)
///
/// The turn then runs once more from the start, on a new snapshot. If the save
/// breaks a named constraint again, it is undone and the refusal is recorded,
/// like one of `Refuse`: nothing is saved, settled or sent. The refusal is made from
/// what `load` returned, so it cannot say what `load` did not read.
///
/// A constraint that no `Unless` names is the fault `Constraint(name)`, and so
/// is a deferred one: PostgreSQL checks it at COMMIT, after the receipt.
pub type Decision(answer, change, refusal) {
  Accept(answer, change)
  Owe(change)
  Settle(owed: Result(answer, refusal), answer: answer, change: change)
  Refuse(refusal)
  Unless(
    decision: Decision(answer, change, refusal),
    constraint: String,
    refusal: refusal,
  )
}

/// The choice, and the refusal for each constraint named, the first one first.
fn chosen(
  decision: Decision(a, d, r),
  unless: List(#(String, r)),
) -> #(engine.Choice(a, d, r), List(#(String, r))) {
  case decision {
    Accept(answer, change) -> #(engine.Chose(answer, change), unless)
    Owe(change) -> #(engine.Deferred(change), unless)
    Settle(owed:, answer:, change:) -> #(
      engine.Discharged(owed, answer, change),
      unless,
    )
    Refuse(refusal) -> #(engine.Declined(refusal), unless)
    Unless(decision, constraint:, refusal:) ->
      chosen(decision, [#(constraint, refusal), ..unless])
  }
}

/// An address whose instance is the context's root: `key` finds the root
/// of a command.
pub fn at(
  builder: Builder(Root(k), mode),
  name: String,
  command command: Codec(c),
  key key: fn(c) -> k,
  answer answer: Codec(a),
  refusal refusal: Codec(r),
) -> #(Builder(Root(k), mode), Address(c, a, r)) {
  engine.at(builder, name, command, key, answer, refusal)
}

/// An address whose instance is a part under a root: `key` finds the root
/// and the part of a command.
pub fn under(
  builder: Builder(Root(k), mode),
  name: String,
  part part: Codec(i),
  command command: Codec(c),
  key key: fn(c) -> #(k, i),
  answer answer: Codec(a),
  refusal refusal: Codec(r),
) -> #(Builder(Root(k), mode), Address(c, a, r)) {
  engine.under(builder, name, part, command, key, answer, refusal)
}

/// An address whose instances stand apart from any root: `key` finds the
/// instance of a command.
pub fn apart(
  builder: Builder(root, mode),
  name: String,
  identity identity: Codec(k),
  command command: Codec(c),
  key key: fn(c) -> k,
  answer answer: Codec(a),
  refusal refusal: Codec(r),
) -> #(Builder(root, mode), Address(c, a, r)) {
  engine.apart(builder, name, identity, command, key, answer, refusal)
}

/// Bind an address to its port and its pure rules, which run in this order:
///
/// - `decide(state, facts, command, now)` sees what the port loaded and the
///   turn's time. It must refuse a number that the port cannot store: see
///   `port.wrote`.
/// - `evolve(state, change)` gives the state after an accepted or owed change.
/// - `react(step, now)` lists the effects. The step is what `save` is given:
///   the `command`, the state `before`, the `change` and the state `after`.
///   The change therefore needs no copy of the command's keys.
///
/// They may run several times for one turn, and again in a replay.
pub fn define(
  address: Address(c, a, r),
  port: Port(mode, c, s, f, d),
  decide decide: fn(s, f, c, Timestamp) -> Decision(a, d, r),
  evolve evolve: fn(s, d) -> s,
  react react: fn(Step(c, s, d), Timestamp) -> List(Effect(c)),
) -> Workflow(mode) {
  engine.define(
    address,
    port,
    fn(s, f, c, now) { chosen(decide(s, f, c, now), []) },
    evolve,
    react,
  )
}

/// Send `command` to `to` once the turn commits.
///
/// The messages of a turn arrive in any order, also two for one instance. If one
/// has to come after another, say so with `in_order`. This is an `Effect`, and
/// a `Message` where `in_order` takes it.
pub fn send(to: Address(c, a, r), command: c) -> engine.Effect(by, kind) {
  engine.send(to, command)
}

/// Send these one after the other:
///
///     workflow.in_order([
///       workflow.send(ledger, Opened(id)),
///       workflow.publish(letters, Welcome(id)),
///       workflow.send(ledger, Closed(id)),
///     ])
///
/// Each is delivered only once the one before it is gone from the queue:
/// delivered, which it also is if its receiver refused it, or discarded by an
/// operator. One that is postponed or paused keeps those after it waiting, so
/// one that nobody repairs holds back the rest of its list. It holds back
/// nothing else, no other list and no other message of the turn.
///
/// The order is that of the turns which take them. What a receiver sends on is
/// not part of it, nor is a deadline or an event, which the compiler refuses
/// here.
pub fn in_order(messages: List(Message(by))) -> Effect(by) {
  engine.in_order(messages)
}

/// Declare a deadline of the workflow at `of`, and register it. When it is due,
/// `to` receives the command that it was armed with:
///
///     let #(ctx, approval) =
///       workflow.deadline(ctx, "approval", of: order, to: order)
///
/// Each instance of `of` has one of its own, at most one pending. Another
/// workflow cannot arm or cancel it: the compiler refuses that if the two take
/// different commands, and the turn ends with `Mismatch` if they take the same.
///
/// The name is stored with what is pending, so keep it for as long as one may
/// be. Under a new name nothing cancels or replaces what the old one armed. It
/// is still delivered.
pub fn deadline(
  builder: Builder(root, mode),
  name: String,
  of by: Address(by, a, r),
  to to: Address(c, x, y),
) -> #(Builder(root, mode), Deadline(by, c)) {
  engine.deadline(builder, name, by, to)
}

/// Send `command` at `due`, unless this instance disarms the deadline or arms it
/// again first. The clock counts whole milliseconds, so a finer part of `due` is
/// rounded up: the command never runs in a turn whose `now` is before `due`.
pub fn arm(
  deadline: Deadline(by, c),
  command: c,
  due due: Timestamp,
) -> Effect(by) {
  engine.arm(deadline, command, due)
}

/// Cancel this instance's deadline, if it is pending.
pub fn disarm(deadline: Deadline(by, c)) -> Effect(by) {
  engine.disarm(deadline)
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

/// Queue `command` for the outlet's receiver once the turn commits. Like
/// `send`, it keeps no order unless it stands in `in_order`.
pub fn publish(outlet: Outlet(c), command: c) -> engine.Effect(by, kind) {
  engine.publish(outlet, command)
}
