//// A listener added to a running flow starts at the beginning of what it
//// hears and catches up, each fact once.

import canton.{Applied}
import conformance/acceptance/act_test.{clean}
import conformance/flow/app.{Issued}
import rig

pub fn a_new_listener_catches_up_test() {
  use rig <- rig.each()
  let s = app.new_with(rig, False)
  assert app.set_limit(s, "cu", 100) == Applied(Nil)
  assert app.open(s, "i1", "cu", 35) == canton.Owed
  assert app.open(s, "i2", "cu", 25) == canton.Owed
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.act(s, "i2") == Issued(2)
  let s = app.with_points(s)
  app.settle(s)
  assert app.points_of(s, "cu") == 5
  assert app.open(s, "i3", "cu", 10) == canton.Owed
  app.settle(s)
  assert app.points_of(s, "cu") == 6
  clean(s)
}
