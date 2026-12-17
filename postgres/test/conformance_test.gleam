//// The Postgres backend proves itself as any backend does: every scenario
//// canton's backends must pass, on its rig. Without a test database the
//// run says so once and runs none of them (see `rig.database`).

import canton_conformance
import canton_conformance/scenario.{type Test}
import rig

pub fn postgres_test_() -> List(Test) {
  case rig.database() {
    Ok(_) -> canton_conformance.tests(on: rig.postgres())
    Error(Nil) -> []
  }
}
