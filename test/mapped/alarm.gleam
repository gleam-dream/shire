//// A shared fixture for delivery outcomes: setting an alarm arms a ring ten
//// ticks later, and the ring accepts with a count or refuses a muted key.
//// Used by the memory tests and by `postgres_check`.

import folio/codec
import folio/context
import folio/data
import folio/storage
import folio/workflow.{type Address}
import gleam/option.{type Option}
import gleam/result
import gleam/string

pub const muted = "muted"

pub type Alarm(mode) {
  Alarm(
    definition: context.Definition(mode),
    /// Arm a ring for the key, due ten ticks after the turn.
    set: Address(String, Nil, String),
    /// Count a ring, or refuse it for a key that starts with `quiet`.
    ring: Address(String, Int, String),
    rings: fn(String) -> data.Read(Option(Int)),
  )
}

pub fn new(name: String) -> Result(Alarm(mode), context.Problem) {
  let ctx = context.rooted(name, codec.text)
  let #(ctx, armed) = storage.table(ctx, "armed", codec.text, codec.boolean)
  let #(ctx, rings) = storage.table(ctx, "rings", codec.text, codec.integer)
  let #(ctx, set) =
    workflow.at(
      ctx,
      "set",
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, ring) =
    workflow.at(
      ctx,
      "ring",
      key: fn(k) { k },
      command: codec.text,
      answer: codec.integer,
      refusal: codec.text,
    )
  let arming =
    workflow.define(
      set,
      storage.value(armed, fn(k) { k }, False),
      decide: fn(_, _, k, _) { workflow.Accept(Nil, k) },
      evolve: fn(_, _) { True },
      react: fn(_, k, t) { [workflow.arm(ring, k, slot: "ring", due: t + 10)] },
    )
  let ringing =
    workflow.define(
      ring,
      storage.value(rings, fn(k) { k }, 0),
      decide: fn(n, _, k, _) {
        case string.starts_with(k, "quiet") {
          True -> workflow.Refuse(muted)
          False -> workflow.Accept(n + 1, 1)
        }
      },
      evolve: fn(n, d) { n + d },
      react: fn(_, _, _) { [] },
    )
  let builder =
    ctx
    |> context.workflow(arming)
    |> context.workflow(ringing)
  use definition <- result.map(context.build(builder))
  Alarm(definition, set, ring, data.reader(rings))
}
