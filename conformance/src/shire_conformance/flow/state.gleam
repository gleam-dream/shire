//// The reference flow's test state that lives outside any state machine: the
//// switches a test flips and the fakes of the outside, kept in one table
//// any process can read, under keys scoped by the app's tag.

pub fn put(key: #(String, String), value: a) -> Nil {
  ffi_put(key, value)
}

pub fn get(key: #(String, String), default: a) -> a {
  case ffi_get(key) {
    Ok(value) -> value
    Error(Nil) -> default
  }
}

/// Change the value under `key` atomically, and answer the new one.
pub fn update(key: #(String, String), default: a, change: fn(a) -> a) -> a {
  ffi_update(key, default, change)
}

pub fn unique() -> Int {
  ffi_unique()
}

@external(erlang, "shire_conformance_ffi", "put")
fn ffi_put(key: #(String, String), value: a) -> Nil

@external(erlang, "shire_conformance_ffi", "get")
fn ffi_get(key: #(String, String)) -> Result(a, Nil)

@external(erlang, "shire_conformance_ffi", "update")
fn ffi_update(key: #(String, String), default: a, change: fn(a) -> a) -> a

@external(erlang, "shire_conformance_ffi", "unique")
fn ffi_unique() -> Int
