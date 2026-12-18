//// An effect as the library reads it: pure data, every message already
//// written with its codec, so two equal effects compare equal with `==`.
//// Authors build effects with the functions in `shire`.

import gleam/time/timestamp.{type Timestamp}
import shire/contract.{type Name, type Partition}

/// One effect a decision asks for.
pub type Effect(timer) {
  /// A fact of the topic `kind` of `of`.
  Announce(of: Name, kind: String, body: String)
  /// A command for `partition` of the state machine `to`.
  Tell(to: Name, partition: Partition, body: String)
  /// The same, with an answer owed back.
  Ask(to: Name, partition: Partition, body: String)
  /// Fire `timer` in this partition at `at`.
  Arm(at: Timestamp, timer: timer)
  /// Stop `timer`.
  Disarm(timer: timer)
  /// Call the outside system `outside` with `body`.
  Call(outside: String, body: String)
  /// Answer the earliest answer owed to a command equal to `body`, a
  /// command of `partition` of the state machine `of`: the turn's own, or the
  /// turn writes nothing.
  Settle(of: Name, partition: Partition, body: String)
  /// Answer every answer the turn's partition owes.
  SettleAll
  /// Leave the partition's timers as a workflow's move says
  /// (`shire/workflow`), read against its timer rows in the turn.
  Stand(standing: Standing(timer))
}

/// Where a workflow's move leaves its partition's timers.
pub type Standing(timer) {
  /// Waiting on these deadlines, one per timer: each instant and its timer.
  WaitsOn(deadlines: List(#(timer, Timestamp)))
  /// Resting: nothing armed.
  Rests
  /// As the timers stand.
  Keeps
}

/// The same effect at another timer type, rebuilt, if it is none of a
/// timer's: one that arms or disarms, or says where a run stands, has no
/// counterpart there.
pub fn retimed(effect: Effect(a)) -> Result(Effect(b), Nil) {
  case effect {
    Announce(of:, kind:, body:) -> Ok(Announce(of:, kind:, body:))
    Tell(to:, partition:, body:) -> Ok(Tell(to:, partition:, body:))
    Ask(to:, partition:, body:) -> Ok(Ask(to:, partition:, body:))
    Call(outside:, body:) -> Ok(Call(outside:, body:))
    Settle(of:, partition:, body:) -> Ok(Settle(of:, partition:, body:))
    SettleAll -> Ok(SettleAll)
    Arm(..) | Disarm(..) | Stand(..) -> Error(Nil)
  }
}
