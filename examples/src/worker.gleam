//// Two VMs, FOLIO_ROLE a and b, submit to one database at once, half of it
//// under the same IDs. A third, `verify`, then reads what they left.

import check
import stress

@external(erlang, "check_ffi", "role")
fn role() -> String

pub fn main() -> Nil {
  let pool = check.connect()
  case role() {
    "verify" -> stress.restarted(pool)
    role -> {
      let assert True = role != ""
      stress.worker(pool, role)
    }
  }
}
