//// An effect as the library reads it: pure data, every message already
//// written with its codec, so two equal effects compare equal with `==`.
//// Authors build effects with the functions in `canton`.

import canton/contract.{type Name, type Partition}
import gleam/time/duration.{type Duration}

/// One effect a decision asks for.
pub type Effect(command) {
  /// A fact of the topic `kind` of `of`.
  Announce(of: Name, kind: String, body: String)
  /// A command for `partition` of the context `to`.
  Tell(to: Name, partition: Partition, body: String)
  /// The same, with an answer owed back.
  Ask(to: Name, partition: Partition, body: String)
  /// Fire `command` in this partition after `after`.
  Arm(after: Duration, command: command)
  /// Stop the timer that fires `command`.
  Disarm(command: command)
  /// Call the outside system `outside` with `body`.
  Call(outside: String, body: String)
}
