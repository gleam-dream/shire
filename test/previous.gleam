//// Backward compatibility fixture: the contract of the pinned
//// pre-production baseline, declared with this release's API. The
//// baseline declares the same contract with its own API in
//// `scripts/previous.gleam`, and `scripts/previous_seed.gleam` seeds it;
//// the upgrade qualification opens what the baseline wrote with this
//// definition.

import folio/codec
import folio/context
import folio/data
import folio/mapping
import folio/storage
import folio/workflow
import gleam/option

pub fn definition() {
  let ctx = context.rooted("legacy", codec.text)
  let sums = storage.table(ctx, "totals", codec.text, codec.integer)
  let ep =
    workflow.at(
      ctx,
      "step",
      fn(c: #(String, Int)) { c.0 },
      codec.pair(codec.text, codec.integer),
      codec.integer,
      codec.text,
    )
  let m =
    workflow.define(
      ep,
      mapping.rows(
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
          _ -> [workflow.arm("next", t + 1, ep, #(c.0, c.1 - 1))]
        }
      },
    )
  let assert Ok(p) =
    ctx
    |> context.storage([storage.define(sums)])
    |> context.workflow(m)
    |> context.build
  #(p, ep, sums)
}
