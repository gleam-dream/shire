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

/// The receiver decides what the bank's own fault means for the sender: a
/// bank that is busy, unsure or being deployed is retried later; anything
/// else is rejected and counted.
fn declined(fault: error.Fault) -> error.Declined {
  case fault {
    error.Busy | error.Uncertain | error.SchemaChanged | error.Storage(_) ->
      error.RetryLater("bank unavailable")
    _ -> error.Rejected("bank refused the delivery")
  }
}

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
  // The bank credits, then the acknowledgement is lost: the receiver asks
  // to be called again.
  let assert Ok(first) =
    runtime.connect(db, credit, fn(id, cmd, _) {
      case runtime.submit(dest, id, bank.credit, cmd) {
        Ok(_) -> Error(error.RetryLater("acknowledgement lost"))
        Error(fault) -> Error(declined(fault))
      }
    })
  let assert Error(error.Unacknowledged(error.RetryLater("acknowledgement lost"))) =
    runtime.deliver(first, w)
  let assert Ok(#(_, runtime.Accepted(11))) =
    runtime.submit(dest, "other", bank.credit, #("user", 1))
  let assert Ok(reopened) = runtime.open(p, pool)
  let assert Ok(next) =
    runtime.connect(reopened, credit, fn(id, cmd, _) {
      case runtime.submit(dest, id, bank.credit, cmd) {
        Ok(#(_, runtime.Accepted(10))) -> Ok(Nil)
        Ok(_) -> Error(error.Rejected("unexpected credit outcome"))
        Error(fault) -> Error(declined(fault))
      }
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
