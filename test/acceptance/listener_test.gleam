//// A listener added to a running flow starts at the beginning of what it
//// hears and catches up, each fact once.

import acceptance/act_test.{clean}
import canton.{Applied}
import flow/app.{Issued}
import support/rig

pub fn a_new_listener_catches_up_test() {
  use rig <- rig.each
  let s = app.new_with(rig, False)
  assert app.set_limit(s, "cu", 100) == Applied(Nil)
  assert app.open(s, "i1", "cu", 35) == Applied(Nil)
  assert app.open(s, "i2", "cu", 25) == Applied(Nil)
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.act(s, "i2") == Issued(2)
  let s = app.with_points(s)
  app.settle(s)
  assert app.points_of(s, "cu") == 5
  assert app.open(s, "i3", "cu", 10) == Applied(Nil)
  app.settle(s)
  assert app.points_of(s, "cu") == 6
  clean(s, ["i1", "i2", "i3"])
}
