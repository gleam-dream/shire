import check
import stress

@external(erlang, "check_ffi", "role")
fn role() -> String

pub fn main() -> Nil {
  let assert True = role() != ""
  stress.worker(check.connect(), role())
}
