//// A rule that reads a clock, a random number or anything else that changes
//// gives another result on a retry and on replay. A checked store runs each
//// rule twice in a turn.

import gleam/int
import gleam/list
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import shire/codec
import shire/context
import shire/error
import shire/port
import shire/runtime
import shire/workflow

fn any() -> Int {
  int.random(9_007_199_254_740_991)
}

/// The rule `wild`, or none, gives another result each time.
fn counting(wild: String) {
  let #(ctx, count) =
    workflow.apart(
      context.new("counting"),
      "count",
      identity: codec.integer,
      command: codec.integer,
      key: fn(n) {
        case wild {
          "key" -> any()
          _ -> n
        }
      },
      answer: codec.integer,
      refusal: codec.integer,
    )
  let #(ctx, again) = workflow.deadline(ctx, "again", of: count, to: count)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        count,
        port.memory(load: fn(n: Int, _) { #(n, Nil) }, save: fn(_, s) {
          s.after
        }),
        decide: fn(_, _, n, _) {
          case wild {
            "answer" -> workflow.Accept(any(), n)
            "refusal" -> workflow.Refuse(any())
            _ -> workflow.Accept(0, n)
          }
        },
        evolve: fn(state, n) {
          case wild {
            "evolve" -> any()
            _ -> state + n
          }
        },
        react: fn(_, now) {
          let #(now, n) = case wild {
            "clock" -> #(timestamp.system_time(), 0)
            "effect" -> #(now, any())
            _ -> #(now, 0)
          }
          [workflow.arm(again, n, due: timestamp.add(now, duration.minutes(1)))]
        },
      ),
    )
    |> context.build
  #(runtime.memory(definition, 0), count)
}

pub fn a_rule_that_changes_is_found_test() -> Nil {
  use #(wild, rule) <- list.each([
    #("key", "key"),
    #("answer", "decide"),
    #("refusal", "decide"),
    #("evolve", "evolve"),
    #("clock", "react"),
    #("effect", "react"),
  ])
  let #(store, count) = counting(wild)
  // CONTROL: a store that does not check goes on.
  let assert Ok(_) = runtime.submit(store, "one", count, 1)
  let found = until_found(runtime.checked(store), count, 100)
  assert found
    == Error(error.Port(rule <> " of count gave something else the second time"))
    as string.inspect(#(wild, found))
}

/// A clock can show one time twice.
fn until_found(store, count, tries) {
  case runtime.submit(store, "one", count, 1) {
    Ok(_) if tries > 0 -> until_found(store, count, tries - 1)
    found -> found
  }
}

pub fn a_rule_that_does_not_change_is_not_test() -> Nil {
  let #(store, count) = counting("none")
  let assert Ok(#(_, runtime.Accepted(0))) =
    runtime.submit(runtime.checked(store), "one", count, 1)
  Nil
}
