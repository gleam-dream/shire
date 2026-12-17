//// The Postgres backend proves itself as any backend does: every scenario
//// shire's backends must pass, on its rig. Without a test database the
//// run says so once and runs none of them (see `rig.database`).

import rig
import shire_conformance
import shire_conformance/scenario.{type Test}

pub fn postgres_test_() -> List(Test) {
  case rig.database() {
    Ok(_) -> shire_conformance.tests(on: rig.postgres())
    Error(Nil) -> []
  }
}
