//// Test support: what holds of every workflow run, as an invariant.

import canton/contract.{type Partition}
import canton/system.{type Context, type Invariant}
import canton/workflow.{type Run, Waiting}
import gleam/list
import gleam/string
import support/origin.{type Origin}

/// Every run of `partitions` that waits has its deadline armed: the timer
/// of its timeout command.
pub fn deadlines_armed(
  ctx: Context(Run(state, command), command, Nil, refusal, Origin),
  partitions: List(Partition),
) -> Invariant {
  system.invariant(
    named: "a run that waits has its deadline armed",
    over: system.both(
      system.view(of: ctx, partitions:, by: system.read),
      system.view(of: ctx, partitions:, by: system.armed),
    ),
    check: fn(both) {
      let #(runs, armed) = both
      list.zip(runs, armed)
      |> list.filter_map(fn(one) {
        let #(#(partition, run), #(_, armed)) = one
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

/// A run of `partitions` that ended never changes after.
pub fn ends_once(
  before: List(#(Partition, Run(state, command))),
  after: List(#(Partition, Run(state, command))),
) -> List(String) {
  list.zip(before, after)
  |> list.filter_map(fn(one) {
    let #(#(partition, before), #(_, after)) = one
    case before.standing == workflow.Ended && before != after {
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
