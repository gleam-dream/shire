//// A shared fixture for delivery outcomes: setting an alarm arms a ring ten
//// ticks later, and the ring accepts with a count or refuses a muted key.
//// Used by the memory tests and by `postgres_check`.

import folio
import folio/codec
import folio/context
import folio/data
import folio/storage
import folio/workflow.{type Address}
import gleam/option.{type Option}
import gleam/result
import gleam/string

pub const muted = "muted"

pub type Alarm {
  Alarm(
    definition: context.Definition,
    /// Arm a ring for the key, due ten ticks after the turn.
    set: Address(String, Nil, String),
    /// Count a ring, or refuse it for a key that starts with `quiet`.
    ring: Address(String, Int, String),
    rings: fn(String) -> data.Read(Option(Int)),
  )
}

pub fn new(name: String) -> Result(Alarm, folio.Problem) {
  let ctx = context.rooted(name, codec.text)
  let armed = storage.table(ctx, "armed", codec.text, codec.boolean)
  let rings = storage.table(ctx, "rings", codec.text, codec.integer)
  let set =
    workflow.at(ctx, "set", fn(k) { k }, codec.text, codec.unit, codec.text)
  let ring =
    workflow.at(ctx, "ring", fn(k) { k }, codec.text, codec.integer, codec.text)
  let arming =
    workflow.define(
      set,
      storage.value(armed, fn(k) { k }, False),
      decide: fn(_, _, k, _) { folio.Accept(Nil, k) },
      evolve: fn(_, _) { True },
      react: fn(_, k, t) { [workflow.arm("ring", t + 10, ring, k)] },
    )
  let ringing =
    workflow.define(
      ring,
      storage.value(rings, fn(k) { k }, 0),
      decide: fn(n, _, k, _) {
        case string.starts_with(k, "quiet") {
          True -> folio.Refuse(muted)
          False -> folio.Accept(n + 1, 1)
        }
      },
      evolve: fn(n, d) { n + d },
      react: fn(_, _, _) { [] },
    )
  let builder =
    ctx
    |> context.storage([storage.define(armed), storage.define(rings)])
    |> context.workflow(arming)
    |> context.workflow(ringing)
  use definition <- result.map(context.build(builder))
  Alarm(definition, set, ring, storage.read(rings))
}
