//// The Postgres backend proves itself as any backend does: every scenario
//// shire's backends must pass, on its rig, twice: with the state machines
//// of a scenario sharing one schema, and with each in a schema of its
//// own. Without a test database the run says so once and runs none of
//// them (see `rig.database`).

import rig
import shire_conformance
import shire_conformance/scenario.{type Test}

pub fn postgres_shared_schema_test_() -> List(Test) {
  case rig.database() {
    Ok(_) -> shire_conformance.tests(on: rig.postgres())
    Error(Nil) -> []
  }
}

pub fn postgres_schema_apart_test_() -> List(Test) {
  case rig.database() {
    Ok(_) -> shire_conformance.tests(on: rig.postgres_apart())
    Error(Nil) -> []
  }
}
