//// The run of this package's tests: gleeunit's, except that the run
//// begins on the test database before any test starts (`rig.database`),
//// and drops what it made there once every test has run.

import rig

pub fn main() -> Nil {
  let _ = rig.database()
  let passed = run_eunit()
  rig.finish()
  halt(case passed {
    True -> 0
    False -> 1
  })
}

/// Every test module under `test`, run as `gleeunit.main` runs them, and
/// whether all passed.
@external(erlang, "postgres_test_ffi", "run_eunit")
fn run_eunit() -> Bool

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil
