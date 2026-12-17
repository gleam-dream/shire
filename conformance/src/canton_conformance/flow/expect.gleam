//// A case the library cannot pass yet, kept as a test: `pending` runs the
//// case's body and passes while it fails, saying why it is pending; once
//// the body passes, the test fails, so the case is not forgotten.

import canton_conformance/flow/state

pub fn pending(why: String, body: fn() -> a) -> Nil {
  case rescue(body) {
    Error(_) -> Nil
    Ok(_) ->
      panic as {
        "a pending case now passes: un-pend it (it was pending because "
        <> why
        <> ")"
      }
  }
}

/// Whether `body` fails.
pub fn fails(body: fn() -> a) -> Bool {
  case rescue(body) {
    Error(_) -> True
    Ok(_) -> False
  }
}

/// A key no other test uses.
pub fn unique() -> Int {
  state.unique()
}

@external(erlang, "canton_conformance_ffi", "rescue")
fn rescue(body: fn() -> a) -> Result(a, String)
