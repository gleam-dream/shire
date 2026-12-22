//// What a fault says to the caller, and what is kept of it as the reason of an
//// item that waits.

import folio/codec
import folio/context
import folio/error
import folio/internal/meter
import folio/port
import folio/runtime
import folio/workflow
import gleam/list
import gleam/string
import gleam/time/timestamp

/// Text that cannot be read back if it is "bad".
fn picky() {
  codec.custom(
    format: "sha256:0b1c",
    encode: fn(text: String) { text },
    decode: fn(text) {
      case text {
        "bad" -> Error(Nil)
        _ -> Ok(text)
      }
    },
  )
}

/// One workflow. Its command says which part of the turn is bad.
fn order() {
  let bad = fn(command, part) {
    case command == part {
      True -> "bad"
      False -> "good"
    }
  }
  let #(ctx, order) =
    workflow.apart(
      context.new("shop"),
      "order",
      identity: picky(),
      command: picky(),
      key: bad(_, "key"),
      answer: picky(),
      refusal: picky(),
    )
  let #(ctx, late) = workflow.deadline(ctx, "late", of: order, to: order)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        order,
        port.memory(
          load: fn(_: Nil, command) {
            #(bad(command, "state"), bad(command, "facts"))
          },
          save: fn(db, _) { db },
        )
          |> port.recorded(state: picky(), facts: picky()),
        decide: fn(_, _, command, _) {
          case command {
            "refusal" -> workflow.Refuse("bad")
            "settlement" -> workflow.Settle(Ok("good"), "good", Nil)
            _ -> workflow.Accept(bad(command, "answer"), Nil)
          }
        },
        evolve: fn(state, _) { state },
        react: fn(step, _) {
          case step.command {
            "effect" -> [workflow.send(order, "bad")]
            "deadline" -> [
              workflow.arm(late, "bad", due: timestamp.unix_epoch),
            ]
            "due" -> [
              workflow.arm(late, "good", due: timestamp.from_unix_seconds(-1)),
            ]
            _ -> []
          }
        },
      ),
    )
    |> context.build
  #(runtime.memory(definition, Nil), order)
}

/// The workflow and the part, in the words of the application.
pub fn an_invalid_value_is_named_test() -> Nil {
  let #(store, order) = order()
  use #(command, named) <- list.each([
    #("bad", "command of order"),
    #("key", "key of order"),
    #("answer", "answer of order"),
    #("refusal", "refusal of order"),
    #("state", "state of order"),
    #("facts", "facts of order"),
    #("effect", "command of order"),
    #("deadline", "command of order"),
    #("due", "due time of deadline late of order"),
    #("settlement", "settlement of order"),
  ])
  let found = runtime.submit(store, "one", order, command)
  assert found == Error(error.Invalid(named)) as string.inspect(found)
}

const person = "Ana 123.456.789-00"

/// What an application can write into a fault, and what the queue keeps of it.
pub fn a_reason_holds_no_data_test() -> Nil {
  use #(fault, reason) <- list.each([
    #(error.Corrupt("port: hold of " <> person), "corrupt port"),
    #(error.Constraint(person), "constraint"),
    #(error.Storage(person), "storage"),
    #(error.Constraint("rooms_capacity"), "constraint rooms_capacity"),
    #(error.Storage("42501"), "storage 42501"),
    #(error.Corrupt("refusal of order"), "corrupt refusal of order"),
    #(error.Invalid("command of order"), "invalid command of order"),
    #(
      error.Mismatch("deadline late of order"),
      "mismatch deadline late of order",
    ),
    #(error.DuplicateDeadline("late"), "duplicate deadline late"),
    #(error.Unbound("mail"), "unbound mail"),
    #(error.Port("wrote 1 rows, expected 2"), "port wrote 1 rows, expected 2"),
    #(error.ReusedId, "reused id"),
    #(error.CallbackFailed, "raised"),
  ])
  assert meter.reason(fault) == reason
}
