//// Checks that a busy machine can spoil without a mistake in Shire.

import gleam/int
import gleam/io

const most = 10

/// Run `round` until it was in time, at most ten times. Each gets a text of
/// its own for its IDs. It gives what it found, or says in words what came too
/// late, and that is printed.
///
/// Only what depends on the machine may end a round so. What holds on any
/// machine, a round asserts by itself, also when it came too late.
pub fn until_in_time(
  what: String,
  round: fn(String) -> Result(a, String),
) -> a {
  attempt(what, round, 1)
}

fn attempt(what: String, round: fn(String) -> Result(a, String), n: Int) -> a {
  case round(" " <> int.to_string(n)) {
    Ok(found) -> found
    Error(late) -> {
      let said =
        what <> " came too late in round " <> int.to_string(n) <> ": " <> late
      io.println("postgres: " <> said)
      let assert True = n < most as said
      attempt(what, round, n + 1)
    }
  }
}
