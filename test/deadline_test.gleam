//// Which deadlines a context may declare, and what becomes of an effect that
//// names one which is not its workflow's.

import folio/codec
import folio/context
import folio/error
import folio/port
import folio/runtime
import folio/workflow
import gleam/string

fn address(ctx, name) {
  workflow.apart(
    ctx,
    name,
    identity: codec.text,
    command: codec.text,
    key: fn(k) { k },
    answer: codec.unit,
    refusal: codec.unit,
  )
}

fn doing(address, react) {
  workflow.define(
    address,
    port.none(),
    decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
    evolve: fn(_, _) { Nil },
    react:,
  )
}

/// A context of `order` and `other`, whose deadlines `declare` adds.
fn shop(declare) {
  let #(ctx, order) = address(context.new("shop"), "order")
  let #(ctx, other) = address(ctx, "other")
  let #(ctx, react) = declare(ctx, order, other)
  let built =
    ctx
    |> context.workflow(doing(order, react))
    |> context.workflow(doing(other, react))
    |> context.build
  #(built, order, other)
}

fn declared(name) {
  shop(fn(ctx, order, _) {
    let #(ctx, _) = workflow.deadline(ctx, name, of: order, to: order)
    #(ctx, fn(_, _) { [] })
  }).0
}

pub fn one_name_is_one_deadline_test() -> Nil {
  let both = fn(second) {
    shop(fn(ctx, order, other) {
      let #(ctx, _) = workflow.deadline(ctx, "approval", of: order, to: order)
      let by = second(order, other)
      let #(ctx, _) = workflow.deadline(ctx, "approval", of: by, to: other)
      #(ctx, fn(_, _) { [] })
    }).0
  }
  let assert Error(context.Duplicate("deadline approval of order")) =
    both(fn(order, _) { order })
  let assert Ok(_) = both(fn(_, other) { other })
  Nil
}

pub fn a_deadline_joins_addresses_of_its_context_test() -> Nil {
  let #(_, far) = address(context.new("shop"), "order")
  let declared = fn(of, to) {
    shop(fn(ctx, order, _) {
      let #(ctx, _) =
        workflow.deadline(ctx, "approval", of: of(order), to: to(order))
      #(ctx, fn(_, _) { [] })
    }).0
  }
  let own = fn(order) { order }
  let assert Ok(_) = declared(own, own)
  let foreign = Error(context.ForeignDeclaration("deadline approval of order"))
  assert declared(fn(_) { far }, own) == foreign
  assert declared(own, fn(_) { far }) == foreign
}

pub fn a_deadline_has_a_name_that_can_be_stored_test() -> Nil {
  let assert Ok(_) = declared("2: é")
  let assert Error(context.InvalidName(_)) = declared("")
  let assert Error(context.InvalidName(_)) = declared("a\u{0000}b")
  let assert Error(context.InvalidName(_)) = declared(string.repeat("a", 513))
  Nil
}

/// Both workflows take text, so the compiler cannot tell the deadline of the
/// one from the other's.
pub fn only_its_own_workflow_arms_a_deadline_test() -> Nil {
  let #(built, order, other) =
    shop(fn(ctx, order, _) {
      let #(ctx, approval) =
        workflow.deadline(ctx, "approval", of: order, to: order)
      #(ctx, fn(s: port.Step(String, Nil, Nil), now) {
        case s.command {
          "arm" -> [workflow.arm(approval, "x", due: now)]
          _ -> [workflow.disarm(approval)]
        }
      })
    })
  let assert Ok(definition) = built
  let store = runtime.memory(definition, Nil)
  let assert Ok(_) = runtime.submit(store, "1", order, "arm")
  let assert Ok(_) = runtime.submit(store, "1", order, "disarm")
  let foreign = Error(error.Mismatch("deadline approval of order"))
  assert runtime.submit(store, "1", other, "arm") == foreign
  assert runtime.submit(store, "1", other, "disarm") == foreign
}

/// `declare` keeps the builder it was given, so nothing registered it.
pub fn a_deadline_that_was_not_kept_is_not_armed_test() -> Nil {
  let #(built, order, _) =
    shop(fn(ctx, order, _) {
      let #(_, approval) =
        workflow.deadline(ctx, "approval", of: order, to: order)
      #(ctx, fn(_, _) { [workflow.disarm(approval)] })
    })
  let assert Ok(definition) = built
  let assert Error(error.Mismatch("deadline approval of order")) =
    runtime.submit(runtime.memory(definition, Nil), "1", order, "x")
  Nil
}
