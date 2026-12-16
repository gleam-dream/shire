//// An effect as the library reads it: pure data, every message already
//// written with its codec, so two equal effects compare equal with `==`.
//// Authors build effects with the functions in `canton`.

import canton/contract.{type Name, type Partition}
import gleam/time/timestamp.{type Timestamp}

/// One effect a decision asks for.
pub type Effect(signal) {
  /// A fact of the topic `kind` of `of`.
  Announce(of: Name, kind: String, body: String)
  /// A command for `partition` of the context `to`.
  Tell(to: Name, partition: Partition, body: String)
  /// The same, with an answer owed back.
  Ask(to: Name, partition: Partition, body: String)
  /// Fire `signal` in this partition at `at`.
  Arm(at: Timestamp, signal: signal)
  /// Stop the timer that fires `signal`.
  Disarm(signal: signal)
  /// Call the outside system `outside` with `body`.
  Call(outside: String, body: String)
  /// Answer the earliest answer owed to a command equal to `body`, a
  /// command of `partition` of the context `of`: the turn's own, or the
  /// turn writes nothing.
  Settle(of: Name, partition: Partition, body: String)
  /// Answer every answer the turn's partition owes.
  SettleAll
}
