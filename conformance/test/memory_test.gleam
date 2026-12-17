//// The memory backend proves itself as any backend does: every scenario,
//// on its rig.

import shire_conformance
import shire_conformance/rig
import shire_conformance/scenario.{type Test}

pub fn memory_test_() -> List(Test) {
  shire_conformance.tests(on: rig.memory())
}
