import folio
import folio/codec
import folio/data

pub fn main() -> Nil {
  let ctx = folio.rooted("warehouse", codec.text)
  let stock = data.table(folio.space(ctx), "stock", codec.text, codec.integer)
  let receive =
    folio.at(
      ctx,
      "receive",
      fn(sku) { sku },
      codec.text,
      codec.integer,
      codec.unit,
    )
  let rule =
    folio.rule(
      decide: fn(n, _, _, _) { folio.Accept(n + 1, 1) },
      evolve: fn(n, delta) { n + delta },
      react: fn(_, _, _) { [] },
    )
  let machine =
    folio.single(receive, data.get(stock, _), initial: 0, rule: rule)
  let assert Ok(program) = folio.build(ctx, [data.define(stock)], [machine])
  let first = folio.memory(program)
  let assert Ok(#(next, folio.Accepted(1))) =
    folio.submit(first, "id", 1, receive, "shoe")
  let assert Ok(#(last, folio.Accepted(1))) =
    folio.submit(next, "id", 2, receive, "shoe")
  let assert Ok([#("shoe", 1)]) = folio.inspect(last, data.all(stock))
  Nil
}
