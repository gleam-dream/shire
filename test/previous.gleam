//// Backward compatibility fixture: the contract of the pinned
//// pre-production baseline, declared with this release's API. The
//// baseline declares the same contract with its own API in
//// `scripts/previous.gleam`, and `scripts/previous_seed.gleam` seeds it;
//// the upgrade qualification opens what the baseline wrote with this
//// definition.

import folio/codec
import folio/context
import folio/data
import folio/storage
import folio/workflow
import gleam/option

pub fn definition() {
  let ctx = context.rooted("legacy", codec.text)
  let #(ctx, sums) = storage.table(ctx, "totals", codec.text, codec.integer)
  let #(ctx, ep) =
    workflow.at(
      ctx,
      "step",
      key: fn(c: #(String, Int)) { c.0 },
      command: codec.pair(codec.text, codec.integer),
      answer: codec.integer,
      refusal: codec.text,
    )
  let m =
    workflow.define(
      ep,
      storage.rows(
        load: fn(c: #(String, Int)) { data.get(sums, c.0) },
        project: fn(cell) { #(option.unwrap(data.value(cell), 0), Nil) },
        save: fn(cell, n, _) { [data.put(cell, n)] },
      ),
      decide: fn(n, _, c: #(String, Int), _) {
        case c.1 < 0 {
          True -> workflow.Refuse("negative")
          False -> workflow.Accept(n + 1, c)
        }
      },
      evolve: fn(n, _) { n + 1 },
      react: fn(_, c, t) {
        case c.1 {
          0 -> []
          _ -> [workflow.arm(ep, #(c.0, c.1 - 1), slot: "next", due: t + 1)]
        }
      },
    )
  let assert Ok(p) =
    ctx
    |> context.workflow(m)
    |> context.build
  #(p, ep, sums)
}
