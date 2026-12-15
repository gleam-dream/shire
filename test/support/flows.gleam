//// Test support: what holds of every workflow run, as an invariant.

import canton/contract.{type Partition}
import canton/system.{type Context, type Invariant}
import canton/workflow.{type Run, Waiting}
import gleam/list
import gleam/result
import gleam/string
import support/origin.{type Origin}

/// Every run that waits has its deadline armed: the timer of its timeout
/// command.
pub fn deadlines_armed(
  ctx: Context(Run(state, command), command, Nil, refusal, Origin),
) -> Invariant {
  system.invariant(
    named: "a run that waits has its deadline armed",
    over: system.view(of: ctx, by: fn(ctx, partition) {
      use run <- result.try(system.read(ctx, partition))
      use armed <- result.map(system.armed(ctx, partition))
      #(run, armed)
    }),
    check: fn(runs) {
      runs
      |> list.filter_map(fn(one) {
        let #(partition, #(run, armed)) = one
        case run.standing {
          Waiting(timeout:, ..) ->
            case list.any(armed, fn(timer) { timer.command == timeout }) {
              True -> Error(Nil)
              False ->
                Ok(
                  contract.partition_text(partition)
                  <> " waits on "
                  <> string.inspect(timeout)
                  <> " with nothing armed",
                )
            }
          _ -> Error(Nil)
        }
      })
    },
  )
}

/// A run that ended never changes after.
pub fn ends_once(
  before: List(#(Partition, Run(state, command))),
  after: List(#(Partition, Run(state, command))),
) -> List(String) {
  before
  |> list.filter_map(fn(one) {
    let #(partition, before) = one
    let after = list.key_find(after, partition)
    case before.standing == workflow.Ended && after != Ok(before) {
      True ->
        Ok(
          contract.partition_text(partition)
          <> " ended as "
          <> string.inspect(before.state)
          <> " and then became "
          <> string.inspect(after),
        )
      False -> Error(Nil)
    }
  })
}
