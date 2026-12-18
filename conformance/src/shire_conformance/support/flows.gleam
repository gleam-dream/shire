//// Test support: what holds of every workflow run, as checks.

import gleam/list
import gleam/result
import gleam/string
import shire/contract.{type Partition}
import shire/storage.{type LoadError}
import shire/system.{type Armed, type Invariant, type StateMachine, type View}

/// A run as a screen sees it, of one moment: its state, and its timers
/// armed, in the order of their keys, which are what it waits on. It
/// rests when nothing is armed.
pub type Seen(state, signal) {
  Seen(state: state, armed: List(Armed(signal)))
}

/// A run as a screen sees it.
pub fn seen(
  state_machine: StateMachine(state, command, signal, answer, refusal, origin),
  partition: Partition,
) -> Result(Seen(state, signal), LoadError) {
  use read <- result.map(system.read(state_machine, partition))
  Seen(read.state, read.armed)
}

/// Every run of a state machine as a screen sees it (`seen`).
pub fn runs(
  state_machine: StateMachine(state, command, signal, answer, refusal, origin),
) -> View(List(#(Partition, Seen(state, signal)))) {
  system.view(of: state_machine, by: seen)
}

/// A run that owes an answer waits: it has a deadline armed, whose firing
/// or an earlier move will rest it and settle what it owes. A run that
/// owes with nothing armed has nothing to settle it.
pub fn owes_only_while_waiting(
  state_machine: StateMachine(state, command, signal, answer, refusal, origin),
) -> Invariant {
  system.invariant(
    named: "a run that owes an answer has a deadline armed",
    over: system.view(of: state_machine, by: fn(state_machine, partition) {
      use read <- result.map(system.read(state_machine, partition))
      #(read.armed, read.owed)
    }),
    check: fn(runs) {
      list.filter_map(runs, fn(one) {
        let #(partition, #(armed, owed)) = one
        case armed, owed {
          [], [_, ..] ->
            Ok(
              contract.partition_text(partition)
              <> " owes "
              <> string.inspect(owed)
              <> " with nothing armed",
            )
          _, _ -> Error(Nil)
        }
      })
    },
  )
}

/// A run whose state is `final` never changes after, nor do its timers:
/// what the rules of a workflow promise of the states nothing may
/// correct. Over the runs as a screen sees them (`runs`).
pub fn final_once(
  final: fn(state) -> Bool,
) -> fn(
  List(#(Partition, Seen(state, signal))),
  List(#(Partition, Seen(state, signal))),
) -> List(String) {
  fn(
    before: List(#(Partition, Seen(state, signal))),
    after: List(#(Partition, Seen(state, signal))),
  ) {
    list.filter_map(before, fn(one) {
      let #(partition, before) = one
      let after = list.key_find(after, partition)
      case final(before.state) && after != Ok(before) {
        True ->
          Ok(
            contract.partition_text(partition)
            <> " was final as "
            <> string.inspect(before)
            <> " and then became "
            <> string.inspect(after),
          )
        False -> Error(Nil)
      }
    })
  }
}
