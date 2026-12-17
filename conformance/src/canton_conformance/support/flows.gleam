//// Test support: what holds of every workflow run, as checks.

import canton/contract.{type Partition}
import canton/system.{type Context, type Invariant}
import canton/workflow.{type Run, Resting}
import canton_conformance/support/reads
import gleam/list
import gleam/result
import gleam/string

/// Every run that rests has nothing armed: moving to rest disarms each
/// deadline the run waited on. Holds of a workflow whose moves arm no
/// timer of their own.
pub fn rests_unarmed(
  ctx: Context(Run(state, signal), command, signal, answer, refusal, origin),
) -> Invariant {
  system.invariant(
    named: "a run that rests has nothing armed",
    over: system.view(of: ctx, by: fn(ctx, partition) {
      use run <- result.try(reads.state(ctx, partition))
      use armed <- result.map(reads.armed(ctx, partition))
      #(run, armed)
    }),
    check: fn(runs) {
      list.filter_map(runs, fn(one) {
        let #(partition, #(run, armed)) = one
        case run.standing, armed {
          Resting, [_, ..] ->
            Ok(
              contract.partition_text(partition)
              <> " rests with "
              <> string.inspect(armed)
              <> " armed",
            )
          _, _ -> Error(Nil)
        }
      })
    },
  )
}

/// A run whose state is `final` never changes after: what the rules of a
/// workflow promise of the states nothing may correct.
pub fn final_once(
  final: fn(state) -> Bool,
) -> fn(
  List(#(Partition, Run(state, signal))),
  List(#(Partition, Run(state, signal))),
) -> List(String) {
  fn(
    before: List(#(Partition, Run(state, signal))),
    after: List(#(Partition, Run(state, signal))),
  ) {
    list.filter_map(before, fn(one) {
      let #(partition, before) = one
      let after = list.key_find(after, partition)
      case final(before.state) && after != Ok(before) {
        True ->
          Ok(
            contract.partition_text(partition)
            <> " was final as "
            <> string.inspect(before.state)
            <> " and then became "
            <> string.inspect(after),
          )
        False -> Error(Nil)
      }
    })
  }
}
