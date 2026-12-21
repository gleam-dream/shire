//// Sender and receiver have independent transaction boundaries. The
//// receiver commits even when the sender loses the acknowledgement.

import bank
import check
import folio/codec
import folio/context
import folio/data
import folio/error
import folio/runtime
import folio/storage
import folio/workflow
import gleam/io
import gleam/result

pub fn main() {
  let pool = check.connect()
  let bank = bank.bank("credits")
  let assert Ok(_) = runtime.migrate(bank.program, pool)
  let assert Ok(dest) = runtime.open(bank.program, pool)
  let ctx = context.rooted("award_source", codec.text)
  let #(ctx, credit) =
    workflow.outlet(ctx, "pay", codec.pair(codec.text, codec.integer))
  let #(ctx, grant) =
    workflow.at(
      ctx,
      "grant",
      key: fn(s) { s },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, given) = storage.table(ctx, "given", codec.text, codec.boolean)
  let m =
    workflow.define(
      grant,
      storage.value(given, fn(s) { s }, False),
      decide: fn(given, _, id, _) {
        case given {
          True -> workflow.Refuse(Nil)
          False -> workflow.Owe(id)
        }
      },
      evolve: fn(_, _) { True },
      react: fn(_, id, _) { [workflow.publish(credit, #(id, 10))] },
    )
  let assert Ok(p) =
    ctx
    |> context.workflow(m)
    |> context.build
  let assert Ok(_) = runtime.migrate(p, pool)
  let assert Ok(db) = runtime.open(p, pool)
  let assert Ok(#(_, runtime.Owed)) = runtime.submit(db, "a", grant, "user")
  let assert Ok([w]) = runtime.ready(db, 5)
  let assert Error(error.Unbound("pay")) = runtime.deliver(db, w)
  let assert Error(_) = runtime.start(db, 10)
  let assert Ok(first) =
    runtime.connect(db, credit, fn(id, cmd, _) {
      use _ <- result.try(runtime.submit(dest, id, bank.credit, cmd))
      Error(error.Uncertain)
    })
  let assert Error(error.Uncertain) = runtime.deliver(first, w)
  let assert Ok(#(_, runtime.Accepted(11))) =
    runtime.submit(dest, "other", bank.credit, #("user", 1))
  let assert Ok(reopened) = runtime.open(p, pool)
  let assert Ok(next) =
    runtime.connect(reopened, credit, fn(id, cmd, _) {
      use #(_, outcome) <- result.map(runtime.submit(dest, id, bank.credit, cmd))
      let assert runtime.Accepted(10) = outcome
      Nil
    })
  let assert Ok([again]) = runtime.ready(next, 1)
  let assert Ok(_) = runtime.deliver(next, again)
  let assert Ok(_) = runtime.deliver(next, again)
  let assert Ok(runtime.Reproduced) = runtime.replay_delivery(next, again)
  let assert Ok([]) = runtime.ready(next, 1)
  let assert Ok([#("user", 11)]) =
    runtime.inspect(dest, data.all(bank.balances))
  io.println(
    "Typed handoff recovered the receiver receipt without repeating the credit",
  )
}
