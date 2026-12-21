//// The upgrade baseline's contract, in the pinned pre-production commit's
//// API. `scripts/check` copies it into that commit's tree as
//// `test/previous.gleam`, where `scripts/previous_seed.gleam` seeds it.
//// `test/previous.gleam` declares the same contract with this release's
//// API; the qualification opens the seeded data with that declaration.
//// Keep the two declaring the same names, codecs and shapes.

import folio
import folio/codec
import folio/data

pub fn definition() {
  let ctx = folio.rooted("legacy", codec.text)
  let sums = data.table(folio.space(ctx), "totals", codec.text, codec.integer)
  let ep =
    folio.at(
      ctx,
      "step",
      fn(c: #(String, Int)) { c.0 },
      codec.pair(codec.text, codec.integer),
      codec.integer,
      codec.text,
    )
  let m =
    folio.single(
      ep,
      fn(c) { data.get(sums, c.0) },
      0,
      folio.rule(
        fn(n, _, c: #(String, Int), _) {
          case c.1 < 0 {
            True -> folio.Refuse("negative")
            False -> folio.Accept(n + 1, c)
          }
        },
        fn(n, _) { n + 1 },
        fn(_, c, t) {
          case c.1 {
            0 -> []
            _ -> [folio.arm("next", t + 1, ep, #(c.0, c.1 - 1))]
          }
        },
      ),
    )
  let assert Ok(p) = folio.build(ctx, [data.define(sums)], [m])
  #(p, ep, sums)
}
