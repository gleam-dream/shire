//// An effect as the library reads it: pure data, every message already
//// written with its codec, so two equal effects compare equal with `==`.
//// Authors build effects with the functions in `canton`.

import canton/contract.{type Name, type Partition}
import gleam/time/duration.{type Duration}

/// One effect a decision asks for.
pub type Effect(command) {
  /// A fact of the topic `kind` (at `version`) of `of`, about `about`.
  Announce(of: Name, kind: String, version: Int, about: Partition, body: String)
  /// A command for `partition` of the context `to`, at inbox `version`.
  Tell(to: Name, version: Int, partition: Partition, body: String)
  /// The same, with an answer owed back.
  Ask(to: Name, version: Int, partition: Partition, body: String)
  /// The answer to the ask the deciding command came from.
  Answer(body: String)
  /// Fire `command` in this partition after `after`, under `key`.
  Arm(key: String, after: Duration, command: command)
  /// Stop the timer under `key`.
  Disarm(key: String)
  /// Call the outside system `outside` with `body`.
  Call(outside: String, body: String)
}
