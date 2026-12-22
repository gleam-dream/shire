//// Sender and receiver have independent transaction boundaries. The
//// receiver commits even when the sender loses the acknowledgement.

import bank
import check
import folio/codec
import folio/context
import folio/error
import folio/port
import folio/runtime
import folio/workflow
import gleam/dict
import gleam/io
import gleam/result
import handoff/sql
import installed

/// The receiver decides what the bank's own fault means for the sender: a
/// busy or unsure bank is retried later; anything else, including a bank
/// handle that no longer matches its schema, is rejected and counted.
fn declined(fault: error.Fault) -> error.Declined {
  case fault {
    error.Busy | error.Uncertain -> error.RetryLater("bank busy")
    _ -> error.Rejected("bank refused the delivery")
  }
}

pub fn main() {
  let pool = check.connect()
  let assert Ok(receiver) = bank.new(bank.postgres())
  let dest = installed.open(receiver.program, pool)
  let ctx = context.rooted("award_source", codec.text) |> context.revision(1)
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
  let m =
    workflow.define(
      grant,
      port.postgres(
        load: fn(db, recipient) {
          use row <- result.map(port.one(db, sql.given(_, recipient)))
          #(row.given, Nil)
        },
        save: fn(db, s) { port.wrote(db, sql.give(_, s.command), rows: 1) },
      ),
      decide: fn(given, _, _, _) {
        case given {
          True -> workflow.Refuse(Nil)
          False -> workflow.Owe(Nil)
        }
      },
      evolve: fn(_, _) { True },
      react: fn(s, _) { [workflow.publish(credit, #(s.command, 10))] },
    )
  let assert Ok(p) =
    ctx
    |> context.workflow(m)
    |> context.build
  let db = runtime.checked(installed.open(p, pool))
  let assert Ok(#(_, runtime.Owed)) = runtime.submit(db, "a", grant, "user")
  let assert Ok([w]) = runtime.ready(db, 5)
  let assert Error(error.Unbound("pay")) = runtime.deliver(db, w)
  let assert Error(_) = runtime.start(db, 10)
  // The bank credits, then the acknowledgement is lost: the receiver asks
  // to be called again.
  let assert Ok(first) =
    runtime.connect(db, credit, fn(id, cmd, _) {
      case runtime.submit(dest, id, receiver.credit, cmd) {
        Ok(_) -> Error(error.RetryLater("acknowledgement lost"))
        Error(fault) -> Error(declined(fault))
      }
    })
  let assert Error(error.Unacknowledged(error.RetryLater("acknowledgement lost"))) =
    runtime.deliver(first, w)
  let assert Ok(#(_, runtime.Accepted(11))) =
    runtime.submit(dest, "other", receiver.credit, #("user", 1))
  let reopened = installed.open(p, pool)
  let assert Ok(next) =
    runtime.connect(reopened, credit, fn(id, cmd, _) {
      case runtime.submit(dest, id, receiver.credit, cmd) {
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
  let assert [#("user", 11)] = dict.to_list(bank.stored(pool).balances)
  io.println(
    "Typed handoff recovered the receiver receipt without repeating the credit",
  )
}
