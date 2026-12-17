//// The memory backend proves itself as any backend does: every scenario,
//// on its rig.

import canton_conformance
import canton_conformance/rig
import canton_conformance/scenario.{type Test}

pub fn memory_test_() -> List(Test) {
  canton_conformance.tests(on: rig.memory())
}
